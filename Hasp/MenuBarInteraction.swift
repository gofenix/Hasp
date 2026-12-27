import AppKit
import ApplicationServices
import Foundation
import OSLog
private struct MenuPresentationSnapshot {
    var visibility: NativeMenuVisibility, windows: [CGWindowID: CGRect]?, targetFrame: CGRect?, targetTerminated: Bool }
enum SystemMenuPresentation {
    static func windowHosts(owner: String, module: String?) -> Set<String> {
        guard owner == "com.apple.MenuBarAgent", let module else { return [] }
        var hosts: Set<String> = ["com.apple.controlcenter"]
        if module == "WiFi" { hosts.insert("com.apple.wifi.WiFiAgent") }
        return hosts }
}
// Electron tray items and menus can belong to different processes in the same app bundle.
private final class MenuPresentationProbe: @unchecked Sendable {
    let target: MenuBarTarget, applications: [pid_t: AXUIElement]
    private let windowHosts: Set<String>
    init(target: MenuBarTarget) {
        self.target = target
        windowHosts = SystemMenuPresentation.windowHosts(owner: target.bundleIdentifier, module: target.systemModule)
        // MenuBarAgent owns the button, but its AX tree includes unrelated items from every app.
        // Track the presenting windows instead of registering observers or walking that tree.
        guard windowHosts.isEmpty else { applications = [:]; return }
        let owner = NSRunningApplication(processIdentifier: target.pid).flatMap(MenuBarCensus.ownerApplicationURL)
        let related: [NSRunningApplication] = owner.map { url in
            let path = url.path, prefix = path + "/"
            return NSWorkspace.shared.runningApplications.filter {
                guard let candidate = $0.bundleURL?.path else { return false }
                return candidate == path || candidate.hasPrefix(prefix)
            }
        } ?? []
        applications = Dictionary(uniqueKeysWithValues: Set(related.map(\.processIdentifier)).union([target.pid]).map { pid in
            let root = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(root, 0.1); return (pid, root) })
    }
    func windows() -> [CGWindowID: CGRect]? {
        guard let list = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] else { return nil }
        // WiFiAgent may launch after the initial press.
        var pids = Set(applications.keys); pids.insert(target.pid)
        if !windowHosts.isEmpty {
            for host in windowHosts {
                pids.formUnion(NSRunningApplication.runningApplications(withBundleIdentifier: host).map(\.processIdentifier))
            }
        }
        return list.reduce(into: [:]) { result, info in
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pids.contains(pid),
                  let number = info[kCGWindowNumber as String] as? NSNumber, let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds), rect.height > 35 else { return }
            result[number.uint32Value] = rect }
    }
    func scan(baseline: Set<CGWindowID>) -> MenuPresentationSnapshot {
        let popups = windows()?.filter { !baseline.contains($0.key) }; var visibility: NativeMenuVisibility = popups.map { $0.isEmpty ? .absent : .visible } ?? .unknown
        for application in applications.values where visibility != .visible {
            var budget = 32
            switch hasMenu(application, depth: 0, budget: &budget) {
            case true?: visibility = .visible
            case nil: visibility = .unknown
            case false?: break } }
        return MenuPresentationSnapshot(visibility: visibility, windows: popups, targetFrame: MenuBarCensus.axRect(target.element),
            targetTerminated: NSRunningApplication(processIdentifier: target.pid)?.isTerminated != false) }
    private static let menuKeys = AXKeys([kAXRoleAttribute, kAXChildrenAttribute])
    private func hasMenu(_ element: AXUIElement, depth: Int, budget: inout Int) -> Bool? {
        guard depth < 3, budget > 0 else { return nil }; budget -= 1
        guard let values = Self.menuKeys.read(element), let role = values[0] as? String else { return nil }
        if role == kAXMenuBarRole { return false }; if role == kAXMenuRole { return true }
        if let error = AXKeys.error(values[1]) { return error == .attributeUnsupported ? false : nil }
        guard let children = values[1] as? [AXUIElement] else { return nil }
        var unknown = false
        for child in children {
            guard budget > 0 else { return nil }
            switch hasMenu(child, depth: depth + 1, budget: &budget) {
            case true?: return true
            case nil: unknown = true
            case false?: break } }
        return unknown ? nil : false } }

@MainActor final class MenuBarInteraction {
    private let probe: MenuPresentationProbe, onFinish: (String?) -> Void
    private var observers: [AXObserver] = [], timer: Timer?, monitors: [Any] = []
    private var state = NativeMenuSessionState(), baselineWindows = Set<CGWindowID>(), lastSnapshot: MenuPresentationSnapshot?
    private var probePending = false, didObservePopupWindow = false, outsideInteraction = false, active = false
    private let logger = Logger(subsystem: "app.hasp.menu", category: "NativeMenu")
    init(target: MenuBarTarget, onFinish: @escaping (String?) -> Void) {
        probe = MenuPresentationProbe(target: target); self.onFinish = onFinish }
    func start() {
        active = true; let probe = self.probe
        Task.detached { [weak self] in
            guard let self else { return }
            let context = Unmanaged.passUnretained(self).toOpaque(), baseline = Set((probe.windows() ?? [:]).keys)
            let observers = Self.makeObservers(probe: probe, context: context)
            await self.prepared(observers: observers, baseline: baseline) } }
    private func prepared(observers: sending [AXObserver], baseline: Set<CGWindowID>) {
        guard active else { return }
        self.observers = observers; baselineWindows = baseline
        for observer in observers { CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        installMonitors()
        let timer = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in Task { @MainActor in self?.requestProbe() } }
        self.timer = timer; RunLoop.main.add(timer, forMode: .common)
        logger.info("Native handoff ready; family PIDs: \(self.probe.applications.count), observers: \(observers.count)")
        Task.detached { [weak self, target = probe.target] in await self?.pressCompleted(target.press()) } }
    private func pressCompleted(_ result: AXError) {
        guard active else { return }; logger.info("Native press returned \(result.rawValue)")
        // AX timeouts leave presentation unknown.
        switch result {
        case .actionUnsupported, .invalidUIElement, .apiDisabled, .illegalArgument: finish("这个项目暂时无法打开原菜单，可用折叠开关展开后直接点击原图标。")
        default: requestProbe() } }
    func cancel() {
        active = false; timer?.invalidate(); timer = nil
        for monitor in monitors { NSEvent.removeMonitor(monitor) }; monitors.removeAll()
        for observer in observers { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observers.removeAll() }
    private func finish(_ message: String? = nil) {
        guard active else { return }
        logger.info("Native handoff finished; observed presentation: \(self.state.didPresent), outside interaction: \(self.outsideInteraction)")
        cancel(); onFinish(message) }
    nonisolated private static func makeObservers(probe: MenuPresentationProbe, context: UnsafeMutableRawPointer) -> [AXObserver] {
        let callback: AXObserverCallback = { _, element, notification, context in
            guard let context else { return }
            let session = Unmanaged<MenuBarInteraction>.fromOpaque(context).takeUnretainedValue()
            let name = notification as String, identifier = UInt64(CFHash(element))
            MainActor.assumeIsolated {
                guard session.active else { return }
                if name == kAXMenuOpenedNotification { session.state.menuOpened(id: identifier) }
                if name == kAXMenuClosedNotification { session.state.menuClosed(id: identifier) }
                session.requestProbe() } }
        let notifications = [kAXMenuOpenedNotification, kAXMenuClosedNotification, kAXWindowCreatedNotification, kAXUIElementDestroyedNotification]
        return probe.applications.compactMap { pid, root in
            var observer: AXObserver?
            guard AXObserverCreate(pid, callback, &observer) == .success, let observer else { return nil }
            for name in notifications { AXObserverAddNotification(observer, root, name as CFString, context) }
            return observer } }
    private func installMonitors() {
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .keyDown]
        let handler: @Sendable (NSEvent) -> Void = { [weak self] event in
            let keyCode = event.type == .keyDown ? event.keyCode : nil
            Task { @MainActor in self?.observe(keyCode: keyCode) } }
        monitors = [NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handler),
                    NSEvent.addLocalMonitorForEvents(matching: mask) { event in handler(event); return event }].compactMap { $0 } }
    private func observe(keyCode: UInt16?) {
        guard active else { return }
        if let keyCode { guard keyCode == 53 else { return } } else {
            guard let snapshot = lastSnapshot else { return }
            let mouse = NSEvent.mouseLocation
            let point = CGPoint(x: mouse.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - mouse.y)
            guard snapshot.windows?.values.contains(where: { $0.contains(point) }) != true,
                  snapshot.targetFrame?.contains(point) != true else { return } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in self?.outsideInteraction = true; self?.requestProbe() } }
    private func requestProbe() {
        guard active, !probePending else { return }
        probePending = true; let probe = self.probe, baseline = baselineWindows
        Task.detached { [weak self] in let snapshot = probe.scan(baseline: baseline); await self?.apply(snapshot) } }
    private func apply(_ snapshot: MenuPresentationSnapshot) {
        probePending = false; guard active else { return }
        lastSnapshot = snapshot
        if snapshot.windows?.isEmpty == false { didObservePopupWindow = true }
        guard !snapshot.targetTerminated else { return finish() }
        let popupDisappeared = snapshot.windows?.isEmpty == true && (state.didReceiveClose || didObservePopupWindow)
        let visibility = snapshot.visibility == .unknown && popupDisappeared ? .absent : snapshot.visibility
        if state.shouldFinish(visibility: visibility, outsideInteraction: outsideInteraction) { finish() } }
}
enum NativeMenuVisibility { case visible, absent, unknown }
struct NativeMenuSessionState {
    private var menus = Set<UInt64>(), emptySamples = 0, nextToken: UInt64 = 0
    var menuDepth: Int { menus.count }
    private(set) var didPresent = false, didReceiveClose = false
    mutating func menuOpened() { nextToken += 1; menuOpened(id: nextToken) }
    mutating func menuOpened(id: UInt64) { menus.insert(id); didPresent = true; didReceiveClose = false; emptySamples = 0 }
    mutating func menuClosed() { if let id = menus.first { menuClosed(id: id) } }
    mutating func menuClosed(id: UInt64) { menus.remove(id); didPresent = true; didReceiveClose = true }
    mutating func shouldFinish(presentationVisible: Bool, outsideInteraction: Bool = false) -> Bool {
        shouldFinish(visibility: presentationVisible ? .visible : .absent, outsideInteraction: outsideInteraction) }
    mutating func shouldFinish(visibility: NativeMenuVisibility, outsideInteraction: Bool = false) -> Bool {
        switch visibility {
        case .visible: didPresent = true; emptySamples = 0; return false
        case .unknown: emptySamples = 0; return outsideInteraction && menuDepth == 0
        case .absent:
            if outsideInteraction { return true }
            guard menus.isEmpty, didPresent else { return false }
            // Allow time for a replacement submenu.
            emptySamples += 1; return emptySamples >= 3 } }
}
