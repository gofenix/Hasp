import AppKit
import ApplicationServices
import Carbon
import CoreWLAN
import Foundation
import IOKit.ps
import Synchronization
struct MenuBarIcon: Identifiable, Equatable, Sendable {
    var id: String, name: String, status: String? = nil, image: NSImage? = nil
    var symbol: String = "menubar.rectangle", target: MenuBarTarget? = nil
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id && lhs.name == rhs.name && lhs.status == rhs.status }
}
// Immutable AX handles shared with workers.
final class MenuBarTarget: @unchecked Sendable {
    let pid: pid_t, element: AXUIElement, application: AXUIElement, bundleIdentifier: String
    let systemModule: String?
    init(app: NSRunningApplication, element: AXUIElement, systemModule: String? = nil) {
        self.systemModule = systemModule
        pid = app.processIdentifier; self.element = element
        application = AXUIElementCreateApplication(pid); bundleIdentifier = app.bundleIdentifier ?? ""
        AXUIElementSetMessagingTimeout(application, 0.3) }
    var canPress: Bool {
        AXUIElementSetMessagingTimeout(element, 0.3); var actions: CFArray?
        AXUIElementCopyActionNames(element, &actions)
        return (actions as? [String] ?? []).contains(kAXPressAction) }
    func press() -> AXError {
        AXUIElementSetMessagingTimeout(element, 0.3)
        return AXUIElementPerformAction(element, kAXPressAction as CFString) }
}
// Immutable attribute lists are shared by concurrent AX workers.
struct AXKeys: @unchecked Sendable {
    private let keys: CFArray
    init(_ names: [String]) { keys = names as CFArray }
    func read(_ element: AXUIElement) -> [AnyObject]? {
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, keys, [], &raw) == .success,
              let values = raw as? [AnyObject], values.count == CFArrayGetCount(keys) else { return nil }
        return values
    }
    static func value(_ raw: AnyObject) -> AXValue? {
        CFGetTypeID(raw) == AXValueGetTypeID() ? unsafeDowncast(raw, to: AXValue.self) : nil
    }
    static func error(_ raw: AnyObject) -> AXError? {
        guard let value = value(raw), AXValueGetType(value) == .axError else { return nil }
        var error = AXError.failure
        return AXValueGetValue(value, .axError, &error) ? error : .failure
    }
}
enum MenuBarCensus {
    static func nativeItemsHidden(owners: Set<String>, strips: [CGRect]) -> Bool? { nativeRenderedOwners(strips: strips)?.isDisjoint(with: owners) }
    static func nativeRenderedOwners(strips: [CGRect]) -> Set<String>? { nativeRenderedMenu(strips: strips)?.owners }
    struct NativeRenderedMenu: Sendable {
        var owners: Set<String> = [], systemExtraIDs: Set<String> = [], renderedPIDs: Set<pid_t> = [] }
    // The native host describes rendered items. Per-app AXExtrasMenuBar nodes can be stale on macOS 27.
    static func nativeRenderedMenu(strips: [CGRect], inspectSystemExtras: Bool = false,
                                   onSystemItem: ((NSRunningApplication, AXUIElement, String) -> Void)? = nil) -> NativeRenderedMenu? {
        guard isTrusted, !strips.isEmpty,
              let agent = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent").first else { return nil }
        let application = AXUIElementCreateApplication(agent.processIdentifier); AXUIElementSetMessagingTimeout(application, 0.1)
        guard let windows = attribute(application, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        var covered = Set<Int>(), selected = [AXUIElement]()
        for window in windows {
            guard let bounds = axRect(window) else { return nil }
            guard bounds.height <= 80, !bounds.isEmpty, strips.contains(where: { $0.intersects(bounds) }) else { continue }
            covered.formUnion(strips.indices.filter { strips[$0].intersects(bounds) })
            selected.append(window)
        }
        let roots = selected.map(Handle.init), agentPID = agent.processIdentifier
        let walks = parallelMap(roots.count) { index in
            walk(roots[index].element, agentPID: agentPID, strips: strips, inspect: inspectSystemExtras)
        }
        var result = NativeRenderedMenu()
        // Resolve each PID once and deliver callbacks serially, in window order.
        for walk in walks {
            result.renderedPIDs.formUnion(walk.menu.renderedPIDs)
            result.systemExtraIDs.formUnion(walk.menu.systemExtraIDs)
            for (handle, id) in walk.items { onSystemItem?(agent, handle.element, id) }
        }
        guard walks.allSatisfy(\.valid), covered.count == strips.count else { return nil }
        for pid in result.renderedPIDs {
            if let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier { result.owners.insert(bundle) }
        }
        return result.owners.isEmpty ? nil : result
    }
    private static func parallelMap<T: Sendable>(_ count: Int, _ body: @Sendable (Int) -> T) -> [T] {
        guard count > 1 else { return count == 0 ? [] : [body(0)] }
        let results = Mutex(Array<T?>(repeating: nil, count: count))
        DispatchQueue.concurrentPerform(iterations: count) { index in
            let value = body(index)
            results.withLock { $0[index] = value }
        }
        return results.withLock { $0.map { $0! } }
    }
    private static let basicKeys = AXKeys(["AXHidden", "AXFrame", kAXRoleAttribute, kAXChildrenAttribute])
    private static let systemKeys = AXKeys(["AXHidden", "AXFrame", kAXRoleAttribute, kAXChildrenAttribute, kAXIdentifierAttribute])
    private static let geometryKeys = AXKeys(["AXHidden", kAXPositionAttribute, kAXSizeAttribute])
    // Each window handle is consumed by one worker. Buttons are used only after all walks join.
    private struct Handle: @unchecked Sendable { let element: AXUIElement }
    private struct Walk: Sendable {
        var menu = NativeRenderedMenu(), items: [(Handle, String)] = [], valid = false
    }
    private static func walk(_ root: AXUIElement, agentPID: pid_t, strips: [CGRect], inspect: Bool) -> Walk {
        var result = Walk(), budget = 512
        let keys = inspect ? systemKeys : basicKeys
        func intersectsStrip(_ bounds: CGRect) -> Bool { !bounds.isEmpty && strips.contains { $0.intersects(bounds) } }
        func visit(_ element: AXUIElement, depth: Int, slot: CGRect?) -> Bool {
            guard depth <= 5, budget > 0 else { return false }; budget -= 1
            var pid: pid_t = 0
            guard AXUIElementGetPid(element, &pid) == .success else { return false }
            if pid != agentPID {
                // Inactive-display application roots inherit the host slot's geometry.
                guard let bounds = slot ?? axRect(element) else { return false }
                if intersectsStrip(bounds) { result.menu.renderedPIDs.insert(pid) }
                return true
            }
            guard let values = keys.read(element) else { return false }
            if values[0] as? Bool == true { return true }
            var rect = CGRect.zero
            let frame = AXKeys.value(values[1]).flatMap { AXValueGetValue($0, .cgRect, &rect) ? rect : nil }
            let bounds = frame ?? slot
            if let role = values[2] as? String, role == kAXButtonRole || role == kAXMenuBarItemRole || role == kAXMenuButtonRole {
                if inspect, role == kAXMenuBarItemRole, let bounds, intersectsStrip(bounds),
                   let id = values[4] as? String, id.hasPrefix("com.apple.menuextra.") {
                    result.menu.systemExtraIDs.insert(id)
                    if let frame, intersectsStrip(frame) { result.items.append((Handle(element: element), id)) }
                }
                return true
            }
            if let error = AXKeys.error(values[3]) { return error == .attributeUnsupported || error == .noValue }
            guard let children = values[3] as? [AXUIElement] else { return false }
            return children.allSatisfy { visit($0, depth: depth + 1, slot: bounds) }
        }
        result.valid = visit(root, depth: 0, slot: nil)
        return result
    }
    static func visibleItemFrames(targets: [MenuBarTarget]) -> [CGRect]? {
        guard isTrusted else { return nil }
        let frames: [CGRect?] = parallelMap(targets.count) { index in
            let item = targets[index].element
            AXUIElementSetMessagingTimeout(item, 0.05)
            guard let values = geometryKeys.read(item) else { return nil }
            if values[0] as? Bool == true { return .zero }
            var origin = CGPoint.zero, size = CGSize.zero
            guard let position = AXKeys.value(values[1]), let dimensions = AXKeys.value(values[2]),
                  AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(dimensions, .cgSize, &size) else { return nil }
            return CGRect(origin: origin, size: size)
        }
        guard !frames.contains(nil) else { return nil }
        return frames.compactMap { $0 }.filter { $0.size.width > 0 && $0.size.height > 0 }
    }
    static func axRect(_ element: AXUIElement) -> CGRect? {
        guard let frame = axValue(element, "AXFrame") else { return nil }; var rect = CGRect.zero
        return AXValueGetValue(frame, .cgRect, &rect) ? rect : nil }
    private static func axValue(_ element: AXUIElement, _ key: String) -> AXValue? {
        guard let raw = attribute(element, key), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        return unsafeDowncast(raw, to: AXValue.self) }
    @MainActor static func screenStrips() -> [CGRect] {
        let screens = NSScreen.screens, top = screens.first?.frame.maxY ?? 0
        return screens.map { CGRect(x: $0.frame.minX, y: top - $0.frame.maxY, width: $0.frame.width, height: 40) } }
    private static let iconCache = Mutex<[String: NSImage]>([:])
    private static let excluded: Set = ["com.apple.controlcenter", "app.hasp.menu", "com.apple.MenuBarAgent"]
    private static let helpers: Set<String> = ["com.apple.loginwindow", "com.apple.coreservices.uiagent",
        "com.apple.accessibility.universalAccessAuthWarn", "com.apple.backgroundtaskmanagement.agent"]
    private struct Launch: Hashable {
        let pid: pid_t, date: Date
        init?(_ app: NSRunningApplication) {
            guard let launch = app.launchDate else { return nil }
            pid = app.processIdentifier; date = launch
        }
    }
    private static let negatives = Mutex<[Launch: ContinuousClock.Instant]>([:])
    static func thirdPartyIcons(renderedPIDs: Set<pid_t>? = nil, recoverColdConnection: Bool = true) -> [MenuBarIcon] {
        guard isTrusted else { return [] }
        let apps = renderedPIDs.map { $0.sorted().compactMap(NSRunningApplication.init(processIdentifier:)) }
            ?? NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }
        let unscoped = renderedPIDs == nil, now = ContinuousClock.now
        let candidates = apps.filter { app in
            guard let bundle = app.bundleIdentifier, !excluded.contains(bundle) else { return false }
            guard unscoped else { return true }
            guard !helpers.contains(bundle), !bundle.hasPrefix("com.apple.WebKit.") else { return false }
            guard !recoverColdConnection, let launch = Launch(app) else { return true }
            return negatives.withLock { ($0[launch] ?? now) <= now }
        }
        let inputName = candidates.contains { $0.bundleIdentifier == "com.apple.TextInputMenuAgent" } ? currentInputName() : nil
        let groups = Mutex(Array(repeating: [MenuBarIcon](), count: candidates.count)), timeouts = Mutex<[Int]>([])
        func scan(_ indices: [Int], timeout: Float, recordTimeout: Bool) {
            DispatchQueue.concurrentPerform(iterations: indices.count) { offset in
                let index = indices[offset], app = candidates[index], items = statusItems(app, timeout: timeout)
                if items.error == .cannotComplete && recordTimeout { timeouts.withLock { $0.append(index) } }
                if unscoped, let launch = Launch(app) {
                    negatives.withLock { cache in
                        if !items.elements.isEmpty { cache[launch] = nil }
                        else if items.error == .success || items.error == .noValue || items.error == .attributeUnsupported || (!recordTimeout && items.error == .cannotComplete) {
                            if cache.count >= 512 { cache.removeAll(keepingCapacity: true) }
                            cache[launch] = now + .seconds(10)
                        }
                    }
                }
                guard !items.elements.isEmpty else { return }
                let icons = icons(for: app, items: items.elements, inputName: inputName, timeout: timeout)
                groups.withLock { $0[index] = icons } } }
        scan(Array(candidates.indices), timeout: 0.025, recordTimeout: recoverColdConnection)
        if recoverColdConnection { scan(timeouts.withLock { $0.sorted() }, timeout: 0.15, recordTimeout: false) }
        return groups.withLock { $0.flatMap { $0 } }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private static func icons(for app: NSRunningApplication, items: [AXUIElement], inputName: String?, timeout: Float) -> [MenuBarIcon] {
        guard !items.isEmpty, let bundle = app.bundleIdentifier else { return [] }
        let name = friendlyName(for: app, inputName: inputName).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return [] }
        let image = ownerApplicationURL(app).map { url in
            if let cached = iconCache.withLock({ $0[url.path] }) { return cached }
            let icon = NSWorkspace.shared.icon(forFile: url.path); iconCache.withLock { $0[url.path] = icon }; return icon
        } ?? app.icon
        return items.enumerated().map { index, element in
            MenuBarIcon(id: iconID(bundle: bundle, pid: app.processIdentifier, index: index), name: name,
                        status: statusText(element, name: name, timeout: timeout), image: image,
                        target: MenuBarTarget(app: app, element: element)) } }
    static func iconID(bundle: String, pid: pid_t, index: Int) -> String { "\(bundle).pid.\(pid).status.\(index)" }
    static func ownerApplicationURL(_ app: NSRunningApplication) -> URL? {
        guard var url = app.bundleURL else { return nil }; var owner = url
        while url.path != "/" { if url.pathExtension == "app" { owner = url }; url.deleteLastPathComponent() }
        return owner }
    static var isTrusted: Bool { AXIsProcessTrusted() }
    @MainActor static func promptForAccess() {
        NSApp.setActivationPolicy(.regular); NSApp.activate()
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary) }
    private static func statusItems(_ app: NSRunningApplication, timeout: Float) -> (elements: [AXUIElement], error: AXError) {
        let application = AXUIElementCreateApplication(app.processIdentifier); AXUIElementSetMessagingTimeout(application, timeout)
        let (value, error) = readAttribute(application, "AXExtrasMenuBar")
        guard error == .success, let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return ([], error) }
        let bar = unsafeDowncast(value, to: AXUIElement.self); AXUIElementSetMessagingTimeout(bar, timeout)
        let (children, childError) = readAttribute(bar, kAXChildrenAttribute)
        return (children as? [AXUIElement] ?? [], childError) }
    private static func readAttribute(_ element: AXUIElement, _ key: String) -> (CFTypeRef?, AXError) {
        var value: CFTypeRef?; let error = AXUIElementCopyAttributeValue(element, key as CFString, &value)
        return (value, error) }
    static func attribute(_ element: AXUIElement, _ key: String) -> CFTypeRef? {
        let (value, error) = readAttribute(element, key); return error == .success ? value : nil }
    private static func strings(_ item: AXUIElement, _ keys: [String]) -> [String?] {
        var values: CFArray?; let error = AXUIElementCopyMultipleAttributeValues(item, keys as CFArray, [], &values)
        if error == .cannotComplete { return [] }
        guard error == .success, let values = values as? [Any], values.count == keys.count else { return keys.map { attribute(item, $0) as? String } }
        return values.map { $0 as? String } }
    private static func statusText(_ element: AXUIElement, name: String, timeout: Float) -> String? {
        AXUIElementSetMessagingTimeout(element, timeout); var values: [String] = []
        for value in strings(element, [kAXValueAttribute, kAXTitleAttribute, kAXHelpAttribute, kAXDescriptionAttribute]).compactMap({ $0 }) {
            let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && text != name && !values.contains(text) { values.append(text) } }
        return values.isEmpty ? nil : values.joined(separator: " · ") }
    private static let systemMatches: [(key: String, ids: [String], labels: [String])] = [
        ("WiFi", ["wifi", "wi-fi", "airport"], ["Wi-Fi", "WiFi"]), ("Battery", ["battery"], ["电池", "Battery"]),
        ("Sound", ["sound", "volume"], ["声音", "音量", "Sound", "Volume"]),
        ("FocusModes", ["focus", "donotdisturb", "dnd"], ["专注", "勿扰", "Focus", "Do Not Disturb"])]
    static func hostedModule(identifier: String) -> String? {
        switch identifier {
        case "com.apple.menuextra.wifi": "WiFi"
        case "com.apple.menuextra.battery": "Battery"
        case "com.apple.menuextra.sound": "Sound"
        case "com.apple.menuextra.focusmode": "FocusModes"
        default: nil } }
    static func activeDisplayStrips() -> [CGRect] {
        // CG display bounds and AX frames both use a top-left origin, including on secondary displays.
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return [] }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(UInt32(displays.count), &displays, &count) == .success else { return [] }
        return displays.prefix(Int(count)).map { id in
            let bounds = CGDisplayBounds(id)
            return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: 40) }
    }
    static func hostSnapshot() -> (menu: NativeRenderedMenu?, targets: [String: MenuBarTarget]) {
        guard #available(macOS 27, *), isTrusted else { return (nil, [:]) }
        var targets: [String: MenuBarTarget] = [:]
        // A single visible item suffices for handoff even when another display's census is incomplete.
        let menu = nativeRenderedMenu(strips: activeDisplayStrips(), inspectSystemExtras: true) { agent, element, id in
            guard let key = hostedModule(identifier: id), targets[key] == nil else { return }
            let target = MenuBarTarget(app: agent, element: element, systemModule: key)
            if target.canPress { targets[key] = target } }
        return (menu, targets)
    }
    static func systemTargets(hosted: [String: MenuBarTarget]? = nil, needed: Set<String>? = nil) -> [String: MenuBarTarget] {
        guard isTrusted, needed?.isEmpty != true else { return [:] }
        let hosted = hosted ?? hostSnapshot().targets
        let missing = systemMatches.filter { hosted[$0.key] == nil && (needed?.contains($0.key) ?? true) }
        guard !missing.isEmpty else { return hosted }
        let apps = ["com.apple.controlcenter", "com.apple.systemuiserver"].flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0) }
        let groups = Mutex(Array(repeating: [String: MenuBarTarget](), count: apps.count))
        DispatchQueue.concurrentPerform(iterations: apps.count) { index in
            let app = apps[index]; var matches: [String: MenuBarTarget] = [:]
            for item in statusItems(app, timeout: 0.03).elements {
                if matches.count == missing.count { break }
                AXUIElementSetMessagingTimeout(item, 0.03)
                let values = strings(item, [kAXIdentifierAttribute, kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute])
                let identifier = values.first.flatMap { $0 }?.lowercased() ?? "", labels = values.dropFirst().compactMap { $0 }.joined(separator: " ")
                for rule in missing where matches[rule.key] == nil {
                    if rule.ids.contains(where: { identifier.contains($0) }) || rule.labels.contains(where: { labels.localizedCaseInsensitiveContains($0) }) {
                        matches[rule.key] = MenuBarTarget(app: app, element: item, systemModule: rule.key) } } }
            groups.withLock { $0[index] = matches } }
        return groups.withLock { $0.reduce(into: hosted) { $0.merge($1) { first, _ in first } } } }
    static func systemTarget(_ key: String) -> MenuBarTarget? { systemTargets(needed: [key])[key] }
    static func refreshSystemIcon(_ icon: MenuBarIcon, target: MenuBarTarget?) -> MenuBarIcon {
        var result = icon; result.target = target
        if let target { result.status = statusText(target.element, name: icon.name, timeout: 0.03) }
        return result }
    static func target(for icon: MenuBarIcon) -> MenuBarTarget? {
        if icon.id.hasPrefix("system.") { return systemTarget(String(icon.id.dropFirst("system.".count))) }
        if let target = icon.target, NSRunningApplication(processIdentifier: target.pid)?.isTerminated == false, target.canPress { return target }
        guard let pid = icon.target?.pid, let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        return icons(for: app, items: statusItems(app, timeout: 0.15).elements, inputName: currentInputName(), timeout: 0.15)
            .first { $0.id == icon.id }?.target }
    private static func friendlyName(for app: NSRunningApplication, inputName: String?) -> String {
        let bundle = app.bundleIdentifier ?? ""
        if bundle == "com.apple.campo" { return "聚焦搜索" }
        if bundle == "com.apple.TextInputMenuAgent" { return inputName ?? "输入法" }
        if bundle.contains("lark"), let main = NSRunningApplication.runningApplications(withBundleIdentifier: "com.electron.lark").first?.localizedName,
           !main.isEmpty { return main }
        let name = app.localizedName ?? bundle; return name.hasSuffix(" Helper") ? String(name.dropLast(" Helper".count)) : name }
    static func currentInputIdentifier() -> String? { inputSourceProperty(localizedName: false) }
    private static func currentInputName() -> String? { inputSourceProperty(localizedName: true) }
    // HIToolbox input-source queries require the main thread.
    private static func inputSourceProperty(localizedName: Bool) -> String? {
        guard Thread.isMainThread else { return DispatchQueue.main.sync { inputSourceProperty(localizedName: localizedName) } }
        let key = localizedName ? kTISPropertyLocalizedName : kTISPropertyInputSourceID
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(), let raw = TISGetInputSourceProperty(source, key) else { return nil }
        let value = Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
        return localizedName && value.isEmpty ? nil : value }
}
private final class WiFiStatusCache: NSObject, CWEventDelegate, @unchecked Sendable {
    private static let shared = WiFiStatusCache()
    static func current() -> String? {
        if Thread.isMainThread {
            DispatchQueue.global(qos: .userInitiated).async { _ = shared.status() }
            return nil
        }
        return shared.status()
    }
    private let client = CWWiFiClient.shared()
    // Delegate callbacks never wait for CoreWLAN reads, even if delivered during an XPC call.
    private let generation = Atomic<UInt64>(0)
    private let state = Mutex<(interface: CWInterface?, text: String?, expiry: ContinuousClock.Instant, generation: UInt64)>((nil, nil, .now, 0))
    private override init() {
        super.init()
        client.delegate = self
        try? client.startMonitoringEvent(with: .powerDidChange)
        try? client.startMonitoringEvent(with: .ssidDidChange)
    }
    func powerStateDidChangeForWiFiInterface(withName name: String) { invalidate() }
    func ssidDidChangeForWiFiInterface(withName name: String) { invalidate() }
    private func invalidate() { _ = generation.wrappingAdd(1, ordering: .relaxed) }
    private func status() -> String? {
        state.withLock { cache in
            let observed = generation.load(ordering: .relaxed)
            if cache.generation == observed, cache.expiry > .now { return cache.text }
            cache.generation = observed
            if cache.interface == nil { cache.interface = client.interface() }
            cache.text = cache.interface.map { $0.powerOn() ? ($0.ssid() ?? "Wi-Fi 已开启") : "Wi-Fi 已关闭" }
            cache.expiry = .now + .seconds(5)
            return cache.text
        }
    }
}
enum MenuBarPrefs {
    private static let preferences = PreferenceStore(domain: "com.apple.controlcenter"), backupKey = "hasp.menuBarFoldBackup"
    private static let queue = DispatchQueue(label: "app.hasp.menubar"), requests = Mutex(0)
    private static let defaultVisible: Set<String> = ["WiFi", "Battery", "Sound", "FocusModes"], activeDefaults: Set<String> = ["NowPlaying", "Display"]
    private static let candidates = ["WiFi", "Battery", "Sound", "FocusModes", "Bluetooth", "AirDrop", "ScreenMirroring", "Display", "NowPlaying"]
    private static var preservesActiveDefaults: Bool { ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 }
    struct Backup: Codable {
        var restore: [String: Int], bentoVisible: Bool, unsetOnRestore: Set<String>? = nil
        func hideModules(using store: PreferenceStore) {
            let keys = Set(restore.keys).union(unsetOnRestore ?? [])
            store.apply(Dictionary(uniqueKeysWithValues: keys.map { ($0, 8) })) }
        func restoreModules(using store: PreferenceStore) { store.apply(restore, removing: (unsetOnRestore ?? []).sorted()) } }
    // Enqueue directly to keep rapid switch changes ordered. Capture placeholders without AX reads.
    static func transition(hidden: Bool, excluding: Set<String> = [], captureSystemIcons: Bool = false, completion: @escaping @MainActor @Sendable ([MenuBarIcon]) -> Void) {
        let request = requests.withLock { $0 += 1; return $0 }
        queue.async {
            guard requests.withLock({ request == $0 }) else { return }
            let icons = captureSystemIcons ? systemIconPlaceholders() : []
            if hidden { hideOnQueue(excluding: excluding) } else { showOnQueue() }
            DispatchQueue.main.async { completion(icons) } } }
    static func restoreIfNeeded() { show() }
    static func hide(excluding: Set<String> = []) { queue.sync { hideOnQueue(excluding: excluding) } }
    private static func hideOnQueue(excluding: Set<String>) { if let backup = try? prepareHideOnQueue(excluding: excluding) { applyHidden(backup) } }
    static func prepareHide(excluding: Set<String> = []) throws -> Backup { try queue.sync { try prepareHideOnQueue(excluding: excluding) } }
    private static func prepareHideOnQueue(excluding: Set<String>) throws -> Backup {
        if let backup = load() { return backup }
        preferences.refresh()
        let backup = capture(preservingActiveDefaults: preservesActiveDefaults, excluding: excluding) { preferences.integer($0) }
        try save(backup); return backup }
    static func commitHide(_ backup: Backup) { queue.sync { applyHidden(backup) } }
    static func show() { queue.sync { showOnQueue() } }
    private static func showOnQueue() {
        guard let backup = load() else { return }
        backup.restoreModules(using: preferences); setBento(visible: true, for: backup)
        UserDefaults.standard.removeObject(forKey: backupKey) }
    static func restore(module: String) {
        queue.sync {
            guard var backup = load() else { return }
            if let original = backup.restore.removeValue(forKey: module) { preferences.apply([module: original]) }
            else if backup.unsetOnRestore?.remove(module) != nil { preferences.apply([:], removing: [module]) }
            else { return }
            if backup.unsetOnRestore?.isEmpty == true { backup.unsetOnRestore = nil }
            try? save(backup) } }
    static func hide(module: String) {
        queue.sync {
            guard candidates.contains(module) else { return }
            preferences.refresh(); let current = preferences.integer(module)
            guard current != 8 else { return }
            var backup = load() ?? Backup(restore: [:], bentoVisible: false)
            record(module, current: current, preservingActiveDefaults: preservesActiveDefaults, in: &backup)
            try? save(backup); preferences.apply([module: 8]) } }
    static func capture(preservingActiveDefaults: Bool, excluding: Set<String> = [], value: (String) -> Int?) -> Backup {
        var backup = Backup(restore: [:], bentoVisible: true)
        for module in candidates where !excluding.contains(module) {
            let current = value(module)
            if current != 8 { record(module, current: current, preservingActiveDefaults: preservingActiveDefaults, in: &backup) } }
        return backup }
    private static func record(_ module: String, current: Int?, preservingActiveDefaults: Bool, in backup: inout Backup) {
        if let current { backup.restore[module] = current }
        else if defaultVisible.contains(module) { backup.restore[module] = 18 }
        // Active modules without a preference need their temporary override removed on restore.
        else if preservingActiveDefaults && activeDefaults.contains(module) { backup.unsetOnRestore = (backup.unsetOnRestore ?? []).union([module]) } }
    private static func applyHidden(_ backup: Backup) { backup.hideModules(using: preferences); setBento(visible: false, for: backup) }
    private static func setBento(visible: Bool, for backup: Backup) { if backup.bentoVisible { preferences.apply(["NSStatusItem Visible BentoBox": visible], currentHost: false) } }
    static func shownSystemIcons() -> [MenuBarIcon] { shownSystemIcons(precomputedTargets: nil) }
    static func shownSystemIcons(precomputedTargets: [String: MenuBarTarget]?) -> [MenuBarIcon] {
        let icons = queue.sync { systemIconPlaceholders() }
        let targets = MenuBarCensus.systemTargets(hosted: precomputedTargets, needed: Set(icons.map(systemKey)))
        return icons.map { refreshSystemIcon($0, target: targets[systemKey($0)]) } }
    private static func systemIconPlaceholders() -> [MenuBarIcon] {
        preferences.refresh(); return systemIconPlaceholders(backup: load()) { preferences.integer($0) } }
    static func systemIconPlaceholders(backup: Backup?, value: (String) -> Int?) -> [MenuBarIcon] {
        [("FocusModes", "专注模式"), ("WiFi", "Wi-Fi"), ("Battery", "电池"), ("Sound", "声音")].compactMap { key, name in
            if let backup { guard backup.restore[key] != nil else { return nil } }
            else if value(key) == 8 { return nil }
            return MenuBarIcon(id: "system.\(key)", name: name) } }
    private static func systemKey(_ icon: MenuBarIcon) -> String { String(icon.id.dropFirst("system.".count)) }
    static func refreshSystemIcon(_ icon: MenuBarIcon) -> MenuBarIcon { refreshSystemIcon(icon, target: MenuBarCensus.systemTarget(systemKey(icon))) }
    private static func refreshSystemIcon(_ icon: MenuBarIcon, target: MenuBarTarget?) -> MenuBarIcon {
        var result = icon
        result.target = target
        switch icon.id {
        case "system.WiFi": result.symbol = "wifi"; result.status = WiFiStatusCache.current()
        case "system.Battery": result.symbol = "battery.100percent"; result.status = batteryStatus()
        case "system.Sound": result.symbol = "speaker.wave.2"; result.status = AudioOutputService.volumeDescription()
        case "system.FocusModes": result.symbol = "moon"; result.status = nil
        default: result.status = nil
        }
        if result.status == nil { result.status = MenuBarCensus.refreshSystemIcon(icon, target: target).status }
        result.target = result.target ?? icon.target; return result }
    private static func batteryStatus() -> String? {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = description[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            let percent = max(0, min(100, current * 100 / maximum))
            return "\(percent)%" + (description[kIOPSIsChargingKey] as? Bool == true ? " · 充电中" : "") }
        return nil }
    private static func load() -> Backup? { UserDefaults.standard.data(forKey: backupKey).flatMap { try? JSONDecoder().decode(Backup.self, from: $0) } }
    private static func save(_ backup: Backup) throws { UserDefaults.standard.set(try JSONEncoder().encode(backup), forKey: backupKey) }
}
enum MenuBarPinKey {
    static func stableKey(for icon: MenuBarIcon) -> String {
        if icon.id.hasPrefix("system.") { return icon.id }
        if let bundle = icon.target?.bundleIdentifier, !bundle.isEmpty { return "owner.\(bundle)" }
        if let range = icon.id.range(of: ".pid.") { return "owner.\(icon.id[..<range.lowerBound])" }
        return "id.\(icon.id)" }
    private static func suffix(_ key: String, after prefix: String) -> String? {
        guard key.hasPrefix(prefix) else { return nil }
        let suffix = key.dropFirst(prefix.count); return suffix.isEmpty ? nil : String(suffix) }
    static func ownerBundle(from key: String) -> String? { suffix(key, after: "owner.") }
    static func systemModule(from key: String) -> String? { suffix(key, after: "system.") }
    static func thirdPartyOwners(in keys: Set<String>) -> Set<String> { Set(keys.compactMap(ownerBundle(from:)).filter(MenuBarVisibilityTransaction.mayHide)) }
    static func systemVisibilityOwners(in keys: Set<String>) -> Set<String> {
        let owners = Set(keys.compactMap(ownerBundle(from:)))
        return Set(SystemMenuVisibility.Item.allCases.filter { !$0.owners.isDisjoint(with: owners) }.flatMap(\.owners)) }
    static func unpinnedSystemOwners(_ items: Set<SystemMenuVisibility.Item>, pinnedKeys: Set<String>) -> Set<String> {
        let pinnedSystemOwners = systemVisibilityOwners(in: pinnedKeys)
        return Set(items.filter { $0.owners.isDisjoint(with: pinnedSystemOwners) }.flatMap(\.owners)) }
    static func systemModules(in keys: Set<String>) -> Set<String> { Set(keys.compactMap(systemModule(from:))) }
}
enum MenuBarSearch {
    static func ordered(_ icons: [MenuBarIcon], pinnedKeys: Set<String>, recentKeys: [String]) -> [MenuBarIcon] {
        let ranks = Dictionary(recentKeys.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
        return icons.compactMap { icon -> (icon: MenuBarIcon, rank: Int)? in
            let key = MenuBarPinKey.stableKey(for: icon)
            return pinnedKeys.contains(key) ? nil : (icon, ranks[key] ?? .max)
        }.sorted { $0.rank < $1.rank }.map(\.icon)
    }
    static func filter(_ icons: [MenuBarIcon], query: String) -> [MenuBarIcon] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return icons }
        let locale = Locale.current
        func matches(_ value: String?) -> Bool {
            value?.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive], locale: locale) != nil
        }
        return icons.filter { icon in
            matches(icon.name) || matches(icon.status) || matches(icon.target?.bundleIdentifier)
                || matches(MenuBarPinKey.stableKey(for: icon))
        }
    }
}
enum MenuBarCompatibility: String {
    case legacy26, native27, unavailable
    static func policy(majorVersion: Int) -> Self { switch majorVersion { case 26: .legacy26; case 27: .native27; default: .unavailable } }
    var failureMessage: String {
        switch self {
        case .legacy26: "系统没有完成折叠，已恢复展开。状态栏排列未生效，请重新打开 Hasp 后重试。"
        case .native27: "系统没有完成折叠，已尝试恢复。请在权限页检查菜单栏配置访问和辅助功能权限。"
        case .unavailable: "当前 macOS 版本的状态栏折叠尚未适配，已保持展开。外观、声音和蓝牙功能仍可使用。" } }
}
@MainActor protocol MenuBarFoldItem: AnyObject { var length: CGFloat { get set }; var isVisible: Bool { get set } }
extension NSStatusItem: MenuBarFoldItem {}
@MainActor final class MenuBarLayoutRequests {
    private var desired: Bool?, queued = false
    private let apply: (Bool) -> Void
    init(apply: @escaping (Bool) -> Void) { self.apply = apply }
    func submit(_ folded: Bool) {
        desired = folded; guard !queued else { return }; queued = true
        Task { [self] in await Task.yield()
            while let value = desired { desired = nil; apply(value) }
            queued = false } }
}
enum MenuBarFoldLayout {
    static let entryWidth: CGFloat = 24, restingDividerWidth: CGFloat = 24, foldedWidth: CGFloat = 10_000
    @MainActor static func apply<Item: MenuBarFoldItem>(_ folded: Bool, to divider: Item, name: String = "hasp.divider", defaults: UserDefaults = .standard) {
        let positionKey = "NSStatusItem Preferred Position \(name)"
        if folded {
            if divider.length != foldedWidth { divider.length = foldedWidth }
            if !divider.isVisible { divider.isVisible = true }
        } else if divider.isVisible {
            // AppKit clears the preferred position when removing the divider.
            let position = defaults.object(forKey: positionKey) ?? 1
            divider.isVisible = false; defaults.set(position, forKey: positionKey) } }
}
// On macOS 27, bound each part by the narrowest usable strip and cover the widest display.
struct MenuBarFoldGeometry {
    struct Display { var width: CGFloat, trailingWidth: CGFloat? = nil }
    static let maximumParts = 16
    static func parts(for displays: [Display]) -> [CGFloat]? {
        guard !displays.isEmpty, displays.allSatisfy({ $0.width.isFinite && $0.width > 0 &&
            ($0.trailingWidth.map { $0.isFinite && $0 > 0 } ?? true) }) else { return nil }
        let narrowest = displays.map { min($0.width, $0.trailingWidth ?? $0.width) }.min()!, unit = floor(narrowest / 2) - 64
        guard unit >= 32 else { return nil }
        let required = ceil((displays.map(\.width).max()! + 64) / unit)
        guard required.isFinite, required <= CGFloat(maximumParts) else { return nil }
        return Array(repeating: unit, count: Int(required)) }
    static func placementIssue(entry: CGRect?, divider: CGRect?, display: CGRect, visibleItems: [CGRect]) -> String? {
        guard let entry, let divider, !entry.isEmpty, !divider.isEmpty, !display.isEmpty,
              display.contains(CGPoint(x: entry.midX, y: entry.midY)), abs(entry.midY - divider.midY) < 12 else { return "状态栏位置尚未就绪，请稍后重试。" }
        guard divider.maxX <= entry.minX + 2, entry.minX - divider.maxX <= 32 else { return "折叠边界与 Hasp 的位置不相邻，请恢复两者相邻的顺序后重试。" }
        if visibleItems.contains(where: { !$0.isEmpty && display.contains(CGPoint(x: $0.midX, y: $0.midY)) &&
            abs($0.midY - divider.midY) < 16 && $0.maxX > divider.minX + 2
        }) { return "首次配置：请按住 ⌘，将要收起的应用图标拖到「折叠边界」左侧，保持边界与 Hasp 的顺序，然后重试。" }
        return nil }
}
// Persist every recovery record before committing, and submit all changes before waiting on readback.
enum MenuBarFoldBatch {
    struct Step { var stage: () throws -> Void, commit: () throws -> Void, verify: () throws -> Void }
    static func run(_ steps: [Step], confirm: () throws -> Void) throws {
        for step in steps { try step.stage() }
        for step in steps { try step.commit() }
        for step in steps { try step.verify() }
        try confirm() }
}
@MainActor struct MenuBarServices {
    var snapshot: () async -> [MenuBarIcon], transition: (Bool, @escaping () -> Void) -> Void
    var extend: ([MenuBarIcon], @escaping @MainActor @Sendable (Bool, Set<String>) -> Void) -> Void = { _, done in done(true, []) }
    var extendWithPinned: (([MenuBarIcon], Set<String>, @escaping @MainActor @Sendable (Bool, Set<String>) -> Void) -> Void)? = nil
    var transitionWithPinned: ((Bool, Set<String>, @escaping () -> Void) -> Void)? = nil
    var updatePin: ((String, Bool, Set<String>, @escaping @MainActor @Sendable (Bool) -> Void) -> Void)? = nil
    var isTrusted: () -> Bool, requestAccess: () -> Void
    var waitsForLayout = false, refreshesAfterTransition = true
    nonisolated static func census(recoverColdConnection: Bool = true) async -> (apps: [MenuBarIcon], system: [MenuBarIcon], appMs: Double) {
        let host = MenuBarCensus.hostSnapshot()
        async let apps = timedThirdPartyScan(renderedPIDs: host.menu?.renderedPIDs, recoverColdConnection: recoverColdConnection)
        async let system = MenuBarPrefs.shownSystemIcons(precomputedTargets: host.targets)
        let (icons, ms) = await apps; return (icons, await system, ms) }
    private nonisolated static func timedThirdPartyScan(renderedPIDs: Set<pid_t>?, recoverColdConnection: Bool) async -> ([MenuBarIcon], Double) {
        let start = DispatchTime.now().uptimeNanoseconds, icons = MenuBarCensus.thirdPartyIcons(renderedPIDs: renderedPIDs, recoverColdConnection: recoverColdConnection)
        return (icons, Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000) }
    static var live: Self {
        let isV27 = ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27
        let transition: (Bool, Set<String>, @escaping () -> Void) -> Void = { hidden, pinnedKeys, completion in
            guard !isV27 else { return completion() }
            MenuBarPrefs.transition(hidden: hidden, excluding: MenuBarPinKey.systemModules(in: pinnedKeys)) { _ in completion() } }
        let extend: ([MenuBarIcon], Set<String>, @escaping @MainActor @Sendable (Bool, Set<String>) -> Void) -> Void = { icons, pinnedKeys, completion in
            guard isV27 else { return completion(true, []) }
            ModernMenuBarFold.shared.extend(icons: icons, pinnedKeys: pinnedKeys, completion: completion) }
        return Self(snapshot: {
            let (live, system, _) = await census()
            let apps = isV27 ? await Task.detached { ModernMenuBarFold.shared.completeIcons(live) }.value : live
            return apps + system
        }, transition: { transition($0, [], $1) }, extend: { extend($0, [], $1) }, extendWithPinned: extend, transitionWithPinned: transition,
        updatePin: { key, pinned, pinnedKeys, completion in
            if isV27 { return ModernMenuBarFold.shared.updatePin(key: key, pinned: pinned, pinnedKeys: pinnedKeys, completion: completion) }
            if let module = MenuBarPinKey.systemModule(from: key) {
                if pinned { MenuBarPrefs.restore(module: module) }
                else if !MenuBarPinKey.systemModules(in: pinnedKeys).contains(module) { MenuBarPrefs.hide(module: module) } }
            completion(true)
        }, isTrusted: { MenuBarCensus.isTrusted }, requestAccess: { MenuBarCensus.promptForAccess() },
        waitsForLayout: isV27, refreshesAfterTransition: !isV27) }
}
struct PreferenceStore {
    let domain: String
    private func host(_ current: Bool) -> CFString { current ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost }
    func refresh(currentHost: Bool = true) { CFPreferencesSynchronize(domain as CFString, kCFPreferencesCurrentUser, host(currentHost)) }
    func integer(_ key: String, currentHost: Bool = true) -> Int? {
        (CFPreferencesCopyValue(key as CFString, domain as CFString, kCFPreferencesCurrentUser, host(currentHost)) as? NSNumber)?.intValue }
    func apply(_ values: [String: Any], removing keys: [String] = [], currentHost: Bool = true) {
        CFPreferencesSetMultiple(values as CFDictionary, keys as CFArray, domain as CFString, kCFPreferencesCurrentUser, host(currentHost))
        refresh(currentHost: currentHost) }
}
