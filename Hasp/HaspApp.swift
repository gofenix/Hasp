import AppKit
import Foundation
import SwiftUI
import QuartzCore

private final class HaspGlassPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class MenuBarController: NSObject {
    private static let compatibility = MenuBarCompatibility.policy(majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
    private static let modern = compatibility != .legacy26; private static var iconName: String { modern ? "hasp.entry.v27" : "hasp.icon" }
    private static var dividerName: String { modern ? "hasp.fold-boundary.v27" : "hasp.divider" }
    private let statusItem: NSStatusItem; private let divider: NSStatusItem; private let panel = HaspGlassPanel(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    private let glass = NSGlassEffectView()
    private var panelTransition = 0
    private var panelOpening = false, panelClosing = false
    private let panelDismissMonitor = PanelDismissMonitor(); private let model: AppModel
    private static let isOpenPanelLaunch = CommandLine.arguments.contains("--open-panel")
    private static let isDiagnoseMenuLayout = CommandLine.arguments.contains("--diagnose-menu-layout")
    private var presentationObservation: StateObservation? // Armed only while the panel is on screen.
    private var stateObservations: [StateObservation] = []; private var screenObserver: (any NSObjectProtocol)?
    private var preparationQueued = false; private var layoutTask: Task<Void, Never>?; private var layoutGeneration = 0
    init(model: AppModel) { self.model = model
        // Keep the entry at normal width so the floating panel can anchor correctly across displays.
        if !Self.modern { Self.pin(Self.iconName, position: 0) }
        statusItem = NSStatusBar.system.statusItem(withLength: MenuBarFoldLayout.entryWidth); statusItem.autosaveName = Self.iconName
        // On macOS 27, register fresh identities in creation order so the menu-bar agent places them.
        if !Self.modern { Self.pin(Self.dividerName, position: 1) }
        divider = NSStatusBar.system.statusItem(withLength: MenuBarFoldLayout.restingDividerWidth)
        divider.autosaveName = Self.dividerName; divider.button?.image = NSImage(size: NSSize(width: 1, height: 1))
        divider.button?.toolTip = "折叠边界：按住 ⌘ 将要折叠的应用图标移到此标记左侧"; divider.button?.setAccessibilityLabel("折叠边界")
        // Register at a positive width first; a zero-width birth loses the saved position on Tahoe. Then remove the unfolded placeholder.
        if Self.modern { divider.isVisible = false } else { MenuBarFoldLayout.apply(false, to: divider, name: Self.dividerName) }
        super.init(); let button = statusItem.button; updateStatusItemImage(keepAwakeActive: model.keepAwakeState.active)
        button?.target = self; button?.action = #selector(handleStatusItemClick)
        button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        model.hotKeys.onAction = { [weak self] action in guard let self else { return }
            switch action {
            case .togglePanel: togglePanel()
            case .toggleFold: toggleMenuBarFoldFromShortcut()
            case .toggleAppearance: self.model.selectAppearance(self.model.isDark ? .light : .dark)
            case .toggleKeepAwake: self.model.toggleKeepAwake() } }
        model.applyMenuBarLayout = { [weak self] collapsed, completion in guard let self else { return completion("状态栏控制器不可用，请重新打开 Hasp。") }
            setSpacer(collapsed, completion: completion) }
        model.dismissPanel = { [weak self] completion in
            guard let self else { return completion() }
            closePanel(afterDismiss: completion)
        }
        model.presentPanel = { [weak self] in self?.showPanelWhenReady() }
        configurePanel()
        updateAppearance(dark: model.isDark)
        stateObservations = [
            StateObservation(read: { [weak model] in _ = model?.isDark }, didChange: { [weak self] in
                guard let self else { return }
                updateAppearance(dark: self.model.isDark) }),
            StateObservation(read: { [weak model] in _ = model?.keepAwakeState.active }, didChange: { [weak self] in
                guard let self else { return }
                updateStatusItemImage(keepAwakeActive: self.model.keepAwakeState.active) })]
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated {
                    guard Self.compatibility == .legacy26, let self, self.model.menuBarFolded, !self.model.menuBarRevealed else { return }
                    self.model.setMenuBarFolded(true) } } }
    isolated deinit { stateObservations.forEach { $0.stop() }; presentationObservation?.stop()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) } }
    func setSpacer(_ collapsed: Bool, completion: @escaping @MainActor @Sendable (MenuBarLayoutFailure?) -> Void) {
        layoutGeneration += 1; let generation = layoutGeneration; layoutTask?.cancel()
        if Self.compatibility == .native27 { return ModernMenuBarFold.shared.apply(collapsed, icons: model.menuBarIcons,
                pinnedKeys: model.menuState.pinnedKeys, completion: completion) }
        guard collapsed, Self.compatibility != .unavailable else { expandLayout(showBoundary: false)
            return completion(collapsed ? MenuBarLayoutFailure(Self.compatibility.failureMessage) : nil) }
        layoutTask = Task { [weak self] in await Task.yield() // leave the click handler before native layout
            guard let self, !Task.isCancelled else { return }
            var targets = self.model.menuBarIcons.filter { !$0.id.hasPrefix("system.") }.compactMap(\.target)
            if targets.isEmpty { targets = await Task.detached { MenuBarCensus.thirdPartyIcons().compactMap(\.target) }.value }
            guard !Task.isCancelled, generation == self.layoutGeneration else { return }
            MenuBarFoldLayout.apply(true, to: self.divider, name: Self.dividerName)
            // isVisible is registration state, not proof that neighbours moved. Allow native layout to settle, then inspect real AX positions.
            var confirmed = false
            for _ in 0..<8 { try? await Task.sleep(for: .milliseconds(100))
                guard !Task.isCancelled, generation == self.layoutGeneration else { return }
                let frames = await self.foreignFrames(targets: targets)
                guard !Task.isCancelled, generation == self.layoutGeneration else { return }
                if let frames, self.foldIsEffective(frames: frames) { confirmed = true; break } }
            if !confirmed { self.expandLayout(showBoundary: Self.modern) }
            if Self.isDiagnoseMenuLayout { self.reportLayout() }
            completion(confirmed ? nil : MenuBarLayoutFailure(Self.compatibility.failureMessage)) } }
    private func expandLayout(showBoundary: Bool) {
        if Self.modern { divider.length = MenuBarFoldLayout.restingDividerWidth
            divider.button?.image = showBoundary ? NSImage(systemSymbolName: "line.3.horizontal.decrease", accessibilityDescription: "折叠边界") : nil
            divider.isVisible = showBoundary } else { MenuBarFoldLayout.apply(false, to: divider, name: Self.dividerName) } }
    private func foreignFrames(targets: [MenuBarTarget]) async -> [CGRect]? { let top = NSScreen.screens.first?.frame.maxY ?? 0
        let frames = await Task.detached { MenuBarCensus.visibleItemFrames(targets: targets) }.value
        return frames?.map { CGRect(x: $0.minX, y: top - $0.maxY, width: $0.width, height: $0.height) } }
    private func foldIsEffective(frames: [CGRect]) -> Bool { guard MenuBarCensus.isTrusted, let entry = statusItem.button?.window?.frame,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: entry.midX, y: entry.midY)) }), divider.isVisible else { return false }
        // AX can report hidden or overflow items. Check ordinary icon rectangles in the entry’s display strip.
        return !frames.contains { frame in frame.intersects(screen.frame) && frame.width < screen.frame.width / 2 && abs(frame.midY - entry.midY) < 16 } }
    private static func pin(_ name: String, position: Double) { UserDefaults.standard.set(position, forKey: "NSStatusItem Preferred Position \(name)") }
    private func configurePanel() {
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isMovable = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient]

        let host = NSHostingView(rootView: PanelView(onHeightChange: { [weak self] _ in self?.preparePanelSoon() }).environment(model))
        host.sizingOptions = [.intrinsicContentSize]
        host.translatesAutoresizingMaskIntoConstraints = false
        glass.cornerRadius = 22
        glass.wantsLayer = true
        glass.layer?.cornerRadius = glass.cornerRadius
        glass.layer?.cornerCurve = .continuous
        glass.layer?.masksToBounds = true
        glass.style = .regular
        glass.contentView = host
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            host.topAnchor.constraint(equalTo: glass.topAnchor),
            host.bottomAnchor.constraint(equalTo: glass.bottomAnchor)
        ])
        panel.contentView = glass
    }
    private func fittingPanelHeight() -> CGFloat {
        guard let host = glass.contentView else { return 0 }
        host.layoutSubtreeIfNeeded()
        return min(ceil(host.fittingSize.height), model.settingsState.panelMaxHeight)
    }
    private func preparePanelSoon() {
        guard panel.isVisible, !preparationQueued else { return }
        preparationQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            preparationQueued = false
            guard panel.isVisible, !panelOpening, !panelClosing else { return }
            let start = DispatchTime.now().uptimeNanoseconds
            let height = fittingPanelHeight()
            if height > 0, height != panel.frame.height {
                var frame = panel.frame
                frame.origin.y = frame.maxY - height
                frame.size.height = height
                panel.setFrame(frame, display: true)
            }
            SwitchTrace.duration("panel-prepare", since: start)
        }
    }
    func reportLayout() {
        func frame(_ item: NSStatusItem) -> [Double] { guard let rect = item.button?.window?.frame else { return [] }
            return [rect.minX, rect.minY, rect.width, rect.height] }
        let report: [String: Any] = ["itemFrame": frame(statusItem), "itemLength": statusItem.length, "buttonBounds": NSStringFromRect(statusItem.button?.bounds ?? .zero),
                                   "dividerFrame": frame(divider), "dividerLength": divider.length, "dividerVisible": divider.isVisible,
                                   "systemVersion": ProcessInfo.processInfo.operatingSystemVersionString,
                                   "compatibilityPolicy": Self.compatibility.rawValue, "segmentedLayout": false, "parts": [] as [[String: Any]],
                                   "dividerPosition": UserDefaults.standard.object(forKey: "NSStatusItem Preferred Position \(Self.dividerName)") ?? NSNull(),
                                   "savedPosition": UserDefaults.standard.object(forKey: "NSStatusItem Preferred Position \(Self.iconName)") ?? NSNull()]
        let data = try! JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
        print(String(data: data, encoding: .utf8)!); fflush(stdout) }
    func showPanelWhenReady(attempt: Int = 0) { if (statusItem.button?.window?.frame.height ?? 0) >= 1 { return showPanel() }
        guard attempt < 225 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in self?.showPanelWhenReady(attempt: attempt + 1) } }
    private func showPanel() {
        if panelClosing { finishClosingPanel() }
        guard !panel.isVisible, let entry = statusItem.button?.window,
              let screen = entry.screen ?? NSScreen.main else { return }
        let visibleFrame = screen.visibleFrame
        let top = entry.frame.minY - 6
        model.settingsState.panelMaxHeight = max(1, min(720, top - visibleFrame.minY - 8))
        updateAppearance(dark: model.isDark)
        let start = DispatchTime.now().uptimeNanoseconds
        model.panelDidShow()
        let height = fittingPanelHeight(), width = PanelLayout.width
        let x = max(visibleFrame.minX + 8, min(entry.frame.midX - width / 2, visibleFrame.maxX - 8 - width))
        let frame = NSRect(x: x, y: top - height, width: width, height: height)
        // --open-panel is often launched in the background; AppKit may never run the fade-in, leaving alpha at 0.
        let animated = !Self.isOpenPanelLaunch
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panelOpening = animated
        panel.alphaValue = animated ? 0 : 1
        panel.setFrame(frame.offsetBy(dx: 0, dy: animated ? 4 : 0), display: true)
        panel.orderFrontRegardless()
        panel.invalidateShadow()
        panel.makeKey()
        // Keep --open-panel up for automation: resign/activate dismiss would close it immediately when launched in the background.
        if !Self.isOpenPanelLaunch { startPanelDismissMonitor() }
        presentationObservation?.stop()
        presentationObservation = StateObservation(read: { [weak model] in model?.trackPanelPresentation() },
                                                   didChange: { [weak self] in self?.preparePanelSoon() })
        // Height changes reported before the panel was visible were ignored. The animated path rechecks on completion.
        if !animated { preparePanelSoon() }
        if animated {
            let transition = panelTransition
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrame(frame, display: true)
            } completionHandler: { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.panelTransition == transition else { return }
                    self.panelOpening = false
                    self.preparePanelSoon()
                }
            }
        }
        SwitchTrace.duration("panel-show", since: start)
    }
    private func updateAppearance(dark: Bool) { PanelAppearance.apply(dark: dark, to: panel) }
    private func updateStatusItemImage(keepAwakeActive: Bool) { statusItem.button?.image = HaspGlyph.menuBarImage(activeBadge: keepAwakeActive)
        statusItem.button?.toolTip = keepAwakeActive ? "Hasp · 防休眠中" : "Hasp" }
    @objc private func handleStatusItemClick() { guard statusItem.button != nil else { return }
        let event = NSApp.currentEvent; let isSecondary = event?.type == .rightMouseUp || (event?.type == .leftMouseUp && event?.modifierFlags.contains(.control) == true)
        guard isSecondary else { return togglePanel() }
        closePanel(); toggleMenuBarFoldFromShortcut() }
    private func toggleMenuBarFoldFromShortcut() { guard !model.menuState.layoutPending else { return }
        let next = model.menuState.recoveryPending ? false : !model.menuBarFolded; model.setMenuBarFolded(next) }
    private func handlePanelKeyDown(_ event: NSEvent) -> PanelKeyHandling {
        guard event.window === panel else { return .passThrough }
        let textView = panel.firstResponder as? NSTextView
        if textView?.hasMarkedText() == true { return .passThrough }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags.intersection([.command, .shift, .control, .option]) == .command, event.charactersIgnoringModifiers == "," {
            model.openSettings()
            return .consume
        }
        guard model.menuBarFolded, !model.menuBarIcons.isEmpty else { return .defaultDismiss }
        if flags.contains(.command), event.keyCode == 3 { model.menuState.searchActive = true; return .consume }
        let searching = model.menuState.searchActive || !model.menuState.searchQuery.isEmpty
        if event.keyCode == 53, searching { model.clearMenuBarSearch(); return .consume }
        if searching {
            switch event.keyCode {
            case 125, 126: model.moveMenuBarSearchSelection(event.keyCode == 125 ? 1 : -1); return .consume
            case 36, 76: if let selected = model.selectedSearchMenuBarIcon { model.openMenuBarItem(selected); return .consume }
            default: break
            }
        }
        // AppKit encodes arrows as private-use characters. Leave them to the focused control.
        if (123...126).contains(event.keyCode) { return .passThrough }
        if textView == nil, flags.isDisjoint(with: [.command, .control, .option]),
           model.editMenuBarSearchWithoutFieldEditor(characters: event.characters, backspace: event.keyCode == 51) { return .consume }
        return .defaultDismiss }
    private func togglePanel() {
        if panel.isVisible && !panelClosing { closePanel() } else { showPanel() }
    }
    private func closePanel(afterDismiss: (() -> Void)? = nil) {
        guard panel.isVisible else { afterDismiss?(); return }
        if afterDismiss != nil || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            finishClosingPanel()
            afterDismiss?()
            return
        }
        guard !panelClosing else { return }
        panelClosing = true
        panelTransition += 1
        let transition = panelTransition
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.10
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.panelTransition == transition else { return }
                self.finishClosingPanel()
            }
        }
    }
    private func finishClosingPanel() {
        panelTransition += 1
        panel.orderOut(nil)
        panelDismissMonitor.stop()
        presentationObservation?.stop(); presentationObservation = nil
        (panelOpening, panelClosing) = (false, false)
        model.panelDidClose()
    }
    private func startPanelDismissMonitor() { panelDismissMonitor.start(isPanelWindow: { [weak self] window in
            guard let panel = self?.panel else { return false }
            var candidate = window
            while let current = candidate {
                if current === panel { return true }
                candidate = current.parent }
            return false }, containsPanelPoint: { [weak self] point in self?.panel.frame.contains(point) ?? false
        }, containsEntryPoint: { [weak self] point in self?.entryContains(point) ?? false },
        containsMenuPoint: { [weak self] point in let panel = self?.panel
            return NSApp.windows.contains { window in window !== panel && window.isVisible && window.level >= .popUpMenu && window.frame.contains(point) }
        }, handleKey: { [weak self] event in self?.handlePanelKeyDown(event) ?? .passThrough }, close: { [weak self] in self?.closePanel() }) }
    private func entryContains(_ point: CGPoint) -> Bool { if statusItem.button?.window?.frame.contains(point) == true { return true }
        // Check Hasp’s own view tree for entry windows mirrored on other displays.
        func hasEntry(_ view: NSView) -> Bool {
            if let button = view as? NSStatusBarButton, button.toolTip?.hasPrefix("Hasp") == true { return true }
            return view.subviews.contains(where: hasEntry) }
        return NSApp.windows.contains { window in
            window !== panel && window.level == .statusBar && window.isVisible && window.frame.contains(point)
                && window.contentView.map(hasEntry) == true } }
}

@MainActor enum SettingsWindow {
    private static var window: NSWindow?
    static func show(model: AppModel) {
        if window == nil { let host = NSHostingController(rootView: SettingsView().environment(model))
            let window = NSWindow(contentViewController: host); window.title = "Hasp"
            window.identifier = NSUserInterfaceItemIdentifier("hasp.settings"); window.styleMask = [.titled, .closable, .resizable, .fullSizeContentView]
            window.titlebarAppearsTransparent = true; window.toolbarStyle = .unified
            window.isOpaque = false; window.backgroundColor = .clear
            window.isReleasedWhenClosed = false; window.setContentSize(NSSize(width: 560, height: 540))
            window.contentMinSize = NSSize(width: 520, height: 460); self.window = window }
        NSApp.activate(); window?.center(); window?.makeKeyAndOrderFront(nil) }
}
@MainActor private var onlyHaspInstance: Bool { NSRunningApplication.runningApplications(withBundleIdentifier: "app.hasp.menu")
        .allSatisfy { $0.processIdentifier == ProcessInfo.processInfo.processIdentifier }
}
private enum Probe {
    static let quitRegularApp = "Quit the regular Hasp instance before this explicit probe."
    static func poll(attempts: Int, interval: TimeInterval, waitFirst: Bool = false, until ready: () -> Bool) -> Bool {
        for _ in 0..<attempts {
            if waitFirst { Thread.sleep(forTimeInterval: interval) }
            if ready() { return true }
            if !waitFirst { Thread.sleep(forTimeInterval: interval) } }
        return false }
}
/// Explicit live verification of the same controller/model path as the switch.
/// Never called during startup, status reads, or ordinary panel presentation.
@MainActor private enum FoldPipelineProbe {
    static func run() async -> [String: Any] { guard onlyHaspInstance else { return ["refused": Probe.quitRegularApp] }
        let storage = NativeMenuBarVisibilityStorage(); let system = SystemMenuVisibility()
        guard (try? storage.journal().isEmpty) == true, (try? system.journal().isEmpty) == true,
              let initialData = try? storage.read(), let initial = try? MenuBarVisibilityRecords(data: initialData) else {
            return ["refused": "Native configuration is unreadable or recovery is pending."] }
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let systemSettingsBefore = try? system.snapshot(); let inputBefore = MenuBarCensus.currentInputIdentifier()
        var transitionPending = false; var services = MenuBarServices.live; let liveTransition = services.transition
        services.transition = { folded, completion in transitionPending = true; liveTransition(folded) { transitionPending = false; completion() } }
        services.transitionWithPinned = nil
        let suite = "app.hasp.probe.\(UUID().uuidString)"; let probeDefaults = UserDefaults(suiteName: suite)!
        defer { probeDefaults.removePersistentDomain(forName: suite) }
        let model = AppModel(store: SettingsStore(defaults: probeDefaults), menuServices: services)
        let controller = MenuBarController(model: model); let icons = await services.snapshot(); model.menuBarIcons = icons
        let strips = MenuBarCensus.screenStrips(); let systemBefore = Set(MenuBarPrefs.shownSystemIcons().map(\.id))
        let renderedBefore = await Task.detached { MenuBarCensus.nativeRenderedMenu(strips: strips, inspectSystemExtras: true) }.value
        guard let initialOwners = renderedBefore?.owners else { return ["refused": "Cannot read the initial menu bar."] }
        let owners = initialOwners.union(icons.compactMap(\.target?.bundleIdentifier)).filter(SystemMenuVisibility.isFoldTarget)
        func settle() async -> Bool { let deadline = Date().addingTimeInterval(30)
            while model.menuState.layoutPending || transitionPending || model.menuBarScanPending {
                if Date() > deadline { return false }
                try? await Task.sleep(for: .milliseconds(20)) }
            return true }
        var report: [String: Any] = ["scope": "Explicit real production fold ON/OFF pipeline, no panel or input events", "targetCount": owners.count, "displayCount": strips.count]
        func transition(to folded: Bool, label: String, switchKey: String) async -> Bool {
            _ = ModernMenuBarFold.shared.takeTimings()
            let start = DispatchTime.now()
            model.setMenuBarFolded(folded); let completed = await settle(); report["\(label)Completed"] = completed
            report["\(label)Ms"] = milliseconds(since: start); report[switchKey] = model.menuBarFolded == folded
            let metrics = ModernMenuBarFold.shared.takeTimings()
            if !metrics.phases.isEmpty { report["\(label)NativePhasesMs"] = metrics.phases }
            if !folded {
                report["restoreVisibilityReads"] = metrics.visibilityReads
                report["restoreUnreadableSamples"] = metrics.unreadable
            }
            if let error = model.menuBarMessage { report["\(label)Failure"] = error }
            return completed }
        let folded = await transition(to: true, label: "fold", switchKey: "foldSwitchOn")
        let renderedFolded = await Task.detached { MenuBarCensus.nativeRenderedMenu(strips: strips, inspectSystemExtras: true) }.value
        let visibleFolded = renderedFolded?.owners
        report["targetOwners"] = owners.sorted()
        report["remainingTargetOwners"] = visibleFolded.map { owners.intersection($0).sorted() } as Any? ?? "unknown"
        report["allTargetIconsHidden"] = visibleFolded.map { owners.isDisjoint(with: $0) } as Any? ?? "unknown"
        let activeSystemExtras: Set<String> = ["com.apple.menuextra.now-playing", "com.apple.menuextra.display"]
        if let renderedBefore, let renderedFolded { report["activeSystemExtrasBefore"] = renderedBefore.systemExtraIDs.intersection(activeSystemExtras).sorted()
            report["activeSystemExtrasStillVisible"] = renderedFolded.systemExtraIDs.intersection(activeSystemExtras).sorted() }
        if folded, model.menuBarFolded, let attempt = storage.lastAttempt(),
           let targetOwners = attempt["targetOwners"] as? [String], let skippedOwners = attempt["skippedOwners"] as? [String] {
            report["eligibleTargetOwners"] = targetOwners; report["skippedOwners"] = skippedOwners
            report["allEligibleTargetIconsHidden"] = visibleFolded.map { $0.isDisjoint(with: targetOwners) } as Any? ?? "unknown"
            if let visibleBefore = renderedBefore?.owners, let visibleFolded { let skipped = Set(skippedOwners)
                report["skippedIconVisibilityUnchanged"] = visibleBefore.intersection(skipped) == visibleFolded.intersection(skipped) } }
        if folded, model.menuBarFolded, CommandLine.arguments.contains("--hold-fold-for-inspection") {
            try? await Task.sleep(for: .seconds(4)) }
        _ = await transition(to: false, label: "restore", switchKey: "foldSwitchOff")
        let restored = try? MenuBarVisibilityRecords(data: storage.read()); report["allOriginalFlagsRestored"] = restored?.states == initial.states
        func locations(_ records: MenuBarVisibilityRecords) -> [String: [String]] {
            var result = [String: [String]]()
            for row in records.diagnosticRows {
                if let owner = row["owner"] as? String, let items = row["itemOwners"] as? [String] { result[owner] = items } }
            return result }
        let restoredLocations = restored.map(locations)
        report["allOriginalLocationsRestored"] = locations(initial).allSatisfy { restoredLocations?[$0.key] == $0.value }
        report["systemModulesRestored"] = Set(MenuBarPrefs.shownSystemIcons().map(\.id)) == systemBefore
        report["inputAndSearchPreferencesRestored"] = (try? system.snapshot()) == systemSettingsBefore
        report["currentInputSourceUnchanged"] = inputBefore != nil && MenuBarCensus.currentInputIdentifier() == inputBefore
        report["pendingSystemRestoreCount"] = (try? system.journal().count) ?? -1
        report["pendingRestoreCount"] = (try? storage.journal().count) ?? -1; var missing: Set<String>?
        for _ in 0..<30 { let visible = await Task.detached { MenuBarCensus.nativeRenderedOwners(strips: strips) }.value
            missing = visible.map { owners.subtracting($0) }
            if missing?.isEmpty == true { break }
            try? await Task.sleep(for: .milliseconds(100)) }
        report["missingAfterRestore"] = missing?.sorted() as Any? ?? "unknown"
        report["allTargetIconsVisibleAgain"] = missing?.isEmpty == true
        // Outside restoreMs and the original visibility retry loop. Catch items
        // that briefly returned and disappeared when Control Center refreshed.
        let recheckStart = DispatchTime.now()
        try? await Task.sleep(for: .milliseconds(1500))
        let delayed = await Task.detached { MenuBarCensus.nativeRenderedOwners(strips: strips) }.value
        report["restoreRecheckElapsedMs"] = milliseconds(since: recheckStart)
        let delayedMissing = delayed.map { owners.subtracting($0) }
        report["missingAfterRestoreDelay"] = delayedMissing?.sorted() as Any? ?? "unknown"
        report["allTargetIconsStillVisible"] = delayedMissing?.isEmpty == true
        if let missing, let delayedMissing {
            report["disappearedAfterRestore"] = delayedMissing.subtracting(missing).sorted()
        }
        report["panelOpened"] = NSApp.windows.contains { $0.isVisible && $0.canBecomeKey }
        report["foregroundStayedSame"] = NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground; withExtendedLifetime(controller) {}
        return report }
}

@main @MainActor enum HaspMain {
    static func main() { let app = NSApplication.shared
        app.setActivationPolicy(.accessory); let arguments = Set(CommandLine.arguments)
        if arguments.contains("--diagnose-lock-screen") {
            printJSON(["available": NativeScreenLock.shared.available, "backend": "login.framework/SACLockScreenImmediate",
                       "lockInvoked": false, "systemVersion": ProcessInfo.processInfo.operatingSystemVersionString])
            return
        }
        // Preserve precedence when a caller supplies multiple diagnostic flags.
        let commands: [(String, @MainActor () async -> Data)] = [
            ("--probe-system-menu-icons", probeSystemIcons),
            ("--probe-fold-pipeline", { let report = await FoldPipelineProbe.run(); return DiagnosticJSON.encode { report } }),
            ("--probe-native-fold-transport", { let transport: NativeMenuBarVisibilityStorage.Transport =
                    arguments.contains("--direct-preferences") ? .direct : arguments.contains("--refresh-preferences-suite") ? .suiteRefresh : .container
                return await SwitchDiagnostics.probeNativeFoldTransport(transport: transport) }),
            ("--diagnose-permissions", permissionsReport),
            ("--diagnose-fold-compatibility", SwitchDiagnostics.foldCompatibilityReport),
            ("--diagnose-audio-inventory", SwitchDiagnostics.audioInventoryReport),
            ("--diagnose-switch-performance", SwitchDiagnostics.readOnlyReport),
            ("--diagnose-menu-bar", menuBarReport)
        ]
        if let (_, operation) = commands.first(where: { arguments.contains($0.0) }) {
            Task { print(String(decoding: await operation(), as: UTF8.self)); exit(0) }
            app.run(); return
        }
        let delegate = AppDelegate(); app.delegate = delegate; app.run()
    }
    private static func printJSON(_ report: [String: Any]) { print(String(decoding: DiagnosticJSON.encode { report }, as: UTF8.self)) }
    private static func permissionsReport() async -> Data { let statuses = await NativePermissionBackend().check()
        let report = HaspPermission.allCases.map { PermissionSnapshot(permission: $0, status: statuses[$0] ?? .unknown) }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(report)) ?? Data("[]".utf8) }
    private nonisolated static func menuBarReport() async -> Data { let start = DispatchTime.now()
        let (coldApps, coldSystem, censusMs) = await MenuBarServices.census(recoverColdConnection: true)
        let warmStart = DispatchTime.now(); let coldCensusMs = milliseconds(since: start, until: warmStart)
        let (warmApps, warmSystem, warmAppMs) = await MenuBarServices.census(recoverColdConnection: false); let warmCensusMs = milliseconds(since: warmStart)
        func itemReport(_ item: MenuBarIcon) -> [String: Any] { var data: [String: Any] = ["id": item.id, "name": item.name, "supportsNativePress": item.target?.canPress ?? false]
            if let status = item.status { data["status"] = status }
            return data }
        let report: [String: Any] = ["bundleIdentifier": Bundle.main.bundleIdentifier ?? "",
            "accessibilityTrusted": MenuBarCensus.isTrusted, "icons": (warmApps.isEmpty ? coldApps : warmApps).map(itemReport),
            "coldThirdPartyIconCount": coldApps.count, "warmThirdPartyIconCount": warmApps.count, "censusMs": censusMs,
            "warmThirdPartyCensusMs": warmAppMs, "coldCensusMs": coldCensusMs, "warmCensusMs": warmCensusMs,
            "systemIcons": (warmSystem.isEmpty ? coldSystem : warmSystem).map(itemReport)]; return DiagnosticJSON.encode { report } }
    private static func probeSystemIcons() async -> Data { guard onlyHaspInstance else { exit(2) }
        let strips = MenuBarCensus.screenStrips(); let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let encodedReport = await Task.detached { DiagnosticJSON.encode { let system = SystemMenuVisibility(); var report: [String: Any] = [:]
            do {
                guard try system.journal().isEmpty else { return ["refused": "Pending system icon recovery."] }
                let before = try system.snapshot(); let owners = Set(SystemMenuVisibility.Item.allCases.map(\.owner))
                try system.fold(owners: owners)
                _ = Probe.poll(attempts: 40, interval: 0.1, waitFirst: true) {
                    guard let visible = MenuBarCensus.nativeRenderedOwners(strips: strips) else { return false }
                    report["remainingOwners"] = owners.intersection(visible).sorted(); return owners.isDisjoint(with: visible) }
                try system.restore(); report["preferencesRestored"] = try system.snapshot() == before
                if Probe.poll(attempts: 40, interval: 0.1, waitFirst: true, until: {
                    MenuBarCensus.nativeRenderedOwners(strips: strips).map { owners.isSubset(of: $0) } ?? false }) { report["visibleAgain"] = true }
            } catch { report["failure"] = error.localizedDescription; try? system.restore() }
            return report } }.value; var output = DiagnosticJSON.decode(encodedReport)
        output["foregroundStayedSame"] = NSWorkspace.shared.frontmostApplication?.processIdentifier == foreground; return DiagnosticJSON.encode { output } }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var controller: MenuBarController?; private let model = AppModel()
    func applicationDidFinishLaunching(_ notification: Notification) { controller = MenuBarController(model: model)
        if MenuBarCompatibility.policy(majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) == .native27 {
            ModernMenuBarFold.shared.apply(false, icons: []) { [weak self] error in guard let self else { return }
                self.model.start()
                if let error { self.model.menuBarFolded = error.stillFolded; self.model.menuState.recoveryPending = error.stillFolded
                    self.model.menuBarMessageOpensPermissions = error.opensPermissions; self.model.menuBarMessage = error.message
                } else { self.model.restoreSavedFoldOnLaunch() } }
        } else { model.start(); model.restoreSavedFoldOnLaunch() }
        if CommandLine.arguments.contains("--diagnose-menu-layout") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.controller?.reportLayout() } }
        if CommandLine.arguments.contains("--open-panel") { controller?.showPanelWhenReady() } }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply { model.stopKeepAwake(); model.hotKeys.unregisterAll()
        AudioOutputService.stopWatching { [weak self] in
            guard let self, ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 else {
                sender.reply(toApplicationShouldTerminate: true); return }
            self.model.restoreMenuBarFold(); ModernMenuBarFold.shared.apply(false, icons: []) { _ in sender.reply(toApplicationShouldTerminate: true) } }
        return .terminateLater }
    func applicationWillTerminate(_ notification: Notification) { model.stopKeepAwake(); model.hotKeys.unregisterAll()
        if ProcessInfo.processInfo.operatingSystemVersion.majorVersion != 27 { model.restoreMenuBarFold() } }
}

// MARK: - SwitchDiagnostics
enum SwitchDiagnostics {
    /// Explicit live probe of one icon. Refuses writes while a regular Hasp instance is running.
    @MainActor static func probeNativeFoldTransport(transport: NativeMenuBarVisibilityStorage.Transport = .container) async -> Data {
        guard onlyHaspInstance else { return DiagnosticJSON.encode { ["refused": Probe.quitRegularApp] } }
        let strips = MenuBarCensus.screenStrips()
        return await Task.detached { DiagnosticJSON.encode { let owner = "com.yetone.magpie"
            let storage = NativeMenuBarVisibilityStorage(transport: transport); let transaction = MenuBarVisibilityTransaction(storage: storage)
            var report: [String: Any] = ["scope": "Explicit real hide/restore probe of the Magpie status icon only", "transport": String(describing: transport)]
            do {
                guard try storage.journal().isEmpty else { return ["refused": "Pending recovery exists; no probe was started."] }
                let original = try MenuBarVisibilityRecords(data: storage.read()).states; var initialVisible: Set<String>?
                _ = Probe.poll(attempts: 30, interval: 0.1) { initialVisible = MenuBarCensus.nativeRenderedOwners(strips: strips)
                    return initialVisible?.contains(owner) == true }
                guard original[owner] == true, initialVisible?.contains(owner) == true else {
                    return ["refused": "Magpie must be initially allowed and visible; no probe was started.",
                            "initialAllowed": original[owner] as Any? ?? "missing", "nativeHostReadable": initialVisible != nil,
                            "initialVisible": initialVisible?.contains(owner) ?? false, "recordCount": original.count] }
                // Use the normal durable transaction and its failure rollback. There is no synthetic input, app activation or menu action.
                do { try transaction.fold(owners: [owner]) { Probe.poll(attempts: 30, interval: 0.2, waitFirst: true) {
                            MenuBarCensus.nativeItemsHidden(owners: [owner], strips: strips) == true } }
                    report["hideConfirmed"] = true } catch { report["hideConfirmed"] = false; report["failure"] = error.localizedDescription }
                try transaction.restore(); let after = try MenuBarVisibilityRecords(data: storage.read()).states
                report["allOriginalFlagsRestored"] = after == original; report["pendingRestoreCount"] = try storage.journal().count
                report["magpieVisibleAgain"] = Probe.poll(attempts: 10, interval: 0.12) { MenuBarCensus.nativeRenderedOwners(strips: strips)?.contains(owner) == true }
            } catch { report["failure"] = error.localizedDescription
                // Normal startup can recover the durable journal if access was revoked mid-probe; never discard it to report a false success.
                do { try transaction.restore(); report["recoveryCompleted"] = true } catch { report["recoveryFailure"] = error.localizedDescription } }
            return report } }.value }
    @MainActor static func foldCompatibilityReport() async -> Data {
        let policy = MenuBarCompatibility.policy(majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        let displays = NSScreen.screens.map { MenuBarFoldGeometry.Display(width: $0.frame.width, trailingWidth: $0.auxiliaryTopRightArea?.width) }
        let strips = MenuBarCensus.screenStrips()
        let (targets, frames, rendered) = await Task.detached { let host = MenuBarCensus.nativeRenderedMenu(strips: strips)
            let targets = MenuBarCensus.thirdPartyIcons(renderedPIDs: policy == .native27 ? host?.renderedPIDs : nil).compactMap(\.target)
            return (targets, MenuBarCensus.visibleItemFrames(targets: targets), host?.owners) }.value; let owners = Set(targets.map(\.bundleIdentifier))
        let nativeData = policy == .native27 ? await Task.detached { DiagnosticJSON.encode { ModernMenuBarFold.inspectConfiguration(itemOwners: owners) } }.value : Data("{}".utf8)
        let native = DiagnosticJSON.decode(nativeData)
        return DiagnosticJSON.encode { ["scope": "Read-only geometry and AX check; no status items registered, no fold or window changes",
            "systemVersion": ProcessInfo.processInfo.operatingSystemVersionString, "compatibilityPolicy": policy.rawValue, "usesSegmentedLayout": false,
            "nativeVisibility": native, "nativeHostReadable": rendered != nil, "nativeHostOwnerCount": rendered?.count ?? 0,
            "nativeHostOwners": (rendered ?? []).sorted(), "candidateOwners": Set(targets.map(\.bundleIdentifier)).sorted(),
            "displayWidths": displays.map(\.width), "plannedParts": [], "accessibilityTrusted": MenuBarCensus.isTrusted, "targetCount": targets.count,
            "geometryReadComplete": frames != nil, "rectangleCount": frames?.count ?? 0, "foldInteractionVerified": false] } }
    private static func diagnosticHardwareSnapshot() async -> (HardwareSnapshot, firstReadMs: Double, catalogWaitMs: Double, warmReadMs: Double) {
        let reader = HardwareReader(bluetooth: BluetoothService())
        let start = DispatchTime.now(); let initial = await reader.read(includeBattery: true)
        let firstReadMs = milliseconds(since: start); let catalogStart = DispatchTime.now()
        if initial.needsBluetoothCatalog { await SystemBluetoothCatalog.finishRefresh() }
        let warmStart = DispatchTime.now(); let snapshot = await reader.read(includeBattery: true)
        return (snapshot, firstReadMs, initial.needsBluetoothCatalog ? milliseconds(since: catalogStart, until: warmStart) : 0, milliseconds(since: warmStart)) }
    static func audioInventoryReport() async -> Data { let (snapshot, firstReadMs, catalogWaitMs, warmReadMs) = await diagnosticHardwareSnapshot()
        return DiagnosticJSON.encode { ["scope": "Read-only app-owned audio inventory; no connection or output changes",
            "outputs": AudioOutputInventory.items(snapshot).map { item in ["name": item.name, "paired": item.bluetoothAddress != nil,
                 "connected": item.connected, "current": item.isCurrent, "audioEndpointReady": item.audioUID != nil, "subtitle": item.subtitle] as [String: Any]
            }, "pairedDeviceCount": snapshot.devices.count, "hardwareFirstReadMs": firstReadMs,
            "warmSnapshotMs": warmReadMs, "bluetoothCatalogWaitMs": catalogWaitMs] } }
    static func readOnlyReport() async -> Data { let targetReady = await AppearanceService.ensureTargetRunning()
        let start = DispatchTime.now(); let (snapshot, firstReadMs, catalogWaitMs, warmReadMs) = await diagnosticHardwareSnapshot()
        let elapsed = milliseconds(since: start); let appearanceStart = DispatchTime.now()
        let appearance = await Task.detached { AppearanceService.readDarkWithoutPrompt() }.value; let appearanceMs = milliseconds(since: appearanceStart)
        let localStart = DispatchTime.now(); let localAppearance = AppearanceService.isDark()
        let localMs = milliseconds(since: localStart); let permission = await Task.detached { AppearanceService.permissionStatus() }.value
        var report: [String: Any] = ["scope": "Read-only app-owned diagnostic; no theme, audio or device changes",
            "outputCount": snapshot.outputs.count, "inputCount": snapshot.devices.filter { $0.kind != .headphone }.count,
            "batteryCount": snapshot.batteries.count, "snapshotAndCatalogMs": elapsed, "hardwareFirstReadMs": firstReadMs,
            "warmSnapshotMs": warmReadMs, "bluetoothCatalogWaitMs": catalogWaitMs, "appleEventsReadAllowed": appearance != nil,
            "appleEventsReadMs": appearanceMs, "localAppearanceReadMs": localMs, "appearanceSourcesAgree": appearance == localAppearance,
            "appleEventsPermissionStatus": permission, "systemEventsReady": targetReady]
        if let appearance { report["darkModeReadViaAppleEvents"] = appearance }
        return DiagnosticJSON.encode { report } }
}
func milliseconds(since start: DispatchTime, until end: DispatchTime = .now()) -> Double { Double(end.uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000
}
