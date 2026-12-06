import AppKit
struct PanelDismissNotice: Sendable {
    let menuID: ObjectIdentifier?, processID: pid_t?
    init(_ note: Notification) {
        menuID = (note.object as? NSMenu).map(ObjectIdentifier.init)
        processID = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
    } }
@MainActor struct PanelDismissEventSource {
    enum Center { case application, workspace }
    var globalMouse: (@escaping (NSEvent) -> Void) -> (() -> Void)
    var localInput: (@escaping (NSEvent) -> NSEvent?) -> (() -> Void)
    var notification: (Notification.Name, Center, @escaping @MainActor @Sendable (PanelDismissNotice) -> Void) -> (() -> Void)
    static var live: Self {
        let mouse: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        return Self(globalMouse: { handler in
            cleanup(NSEvent.addGlobalMonitorForEvents(matching: mouse) { e in MainActor.assumeIsolated { handler(e) } })
        }, localInput: { handler in
            cleanup(NSEvent.addLocalMonitorForEvents(matching: mouse.union(.keyDown)) { event in
                var result: NSEvent?
                MainActor.assumeIsolated { result = handler(event) }; return result })
        }, notification: { name, scope, handler in
            let center = scope == .workspace ? NSWorkspace.shared.notificationCenter : NotificationCenter.default
            let token = center.addObserver(forName: name, object: nil, queue: .main) { note in
                let notice = PanelDismissNotice(note)
                MainActor.assumeIsolated { handler(notice) } }
            return { center.removeObserver(token) } }) }
    private static func cleanup(_ token: Any?) -> () -> Void { { if let token { NSEvent.removeMonitor(token) } } } }
enum PanelKeyHandling { case passThrough, consume, defaultDismiss }
@MainActor final class PanelDismissMonitor {
    private let source: PanelDismissEventSource, mouseLocation: () -> CGPoint
    private var cleanups: [() -> Void] = [], session = 0, menus = Set<ObjectIdentifier>()
    init(source: PanelDismissEventSource? = nil, mouseLocation: @escaping () -> CGPoint = { NSEvent.mouseLocation }) {
        self.source = source ?? .live; self.mouseLocation = mouseLocation
    }
    func start(isPanelWindow: @escaping (NSWindow?) -> Bool, containsPanelPoint: @escaping (CGPoint) -> Bool,
               containsEntryPoint: @escaping (CGPoint) -> Bool, containsMenuPoint: @escaping (CGPoint) -> Bool = { _ in false },
               handleKey: ((NSEvent) -> PanelKeyHandling)? = nil, close: @escaping () -> Void) {
        stop()
        let active = session; var requestedClose = false
        let dismiss = { [weak self] in
            guard self?.session == active, !requestedClose else { return }
            requestedClose = true; close() }
        let input: (NSEvent?) -> NSEvent? = { [weak self] event in
            guard let self, self.session == active, event == nil || self.menus.isEmpty else { return event }
            if let event, event.type == .keyDown {
                let handling = handleKey?(event) ?? .defaultDismiss
                if handling == .defaultDismiss && event.keyCode == 53 { dismiss(); return nil }
                return handling == .consume ? nil : event }
            let point = self.mouseLocation()
            if let event {
                if !isPanelWindow(event.window), !containsPanelPoint(point), !containsEntryPoint(point) { dismiss() }
            } else if (self.menus.isEmpty || !containsMenuPoint(point)), !containsEntryPoint(point),
                      !containsPanelPoint(point) { dismiss() }
            return event }
        cleanups.append(source.globalMouse { _ in _ = input(nil) }); cleanups.append(source.localInput(input))
        for (name, center): (Notification.Name, PanelDismissEventSource.Center) in [
            (NSMenu.didBeginTrackingNotification, .application), (NSMenu.didEndTrackingNotification, .application),
            (NSWorkspace.didActivateApplicationNotification, .workspace), (NSApplication.didResignActiveNotification, .application),
            (NSWorkspace.activeSpaceDidChangeNotification, .workspace), (NSWorkspace.willSleepNotification, .workspace),
            (NSWorkspace.sessionDidResignActiveNotification, .workspace)
        ] { cleanups.append(source.notification(name, center) { [weak self] note in
            guard let self, self.session == active else { return }
            switch name {
            case NSMenu.didBeginTrackingNotification: if let id = note.menuID { self.menus.insert(id) }
            case NSMenu.didEndTrackingNotification: if let id = note.menuID { self.menus.remove(id) }
            case NSWorkspace.didActivateApplicationNotification: if let pid = note.processID, pid != getpid() { dismiss() }
            default: dismiss()
            } }) } }
    func stop() {
        let previous = cleanups; session += 1; cleanups.removeAll()
        previous.forEach { $0() }; menus.removeAll() }
    isolated deinit { cleanups.forEach { $0() } } }
