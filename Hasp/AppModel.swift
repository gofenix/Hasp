import AppKit
import Observation
import ApplicationServices
import CoreAudio
import CoreBluetooth
import CoreLocation
import Foundation
import ServiceManagement

enum BluetoothGate { case pending, asking, denied, ready }
enum OutputKind: Equatable {
    case mac, wired, bluetooth, other
    var label: String { presentation.label }
    var symbolName: String { presentation.symbol }
    fileprivate var presentation: (label: String, symbol: String, rank: Int) { switch self {
        case .mac: ("这台 Mac", "laptopcomputer", 0)
        case .wired: ("有线", "headphones", 1)
        case .bluetooth: ("蓝牙", "headphones", 2)
        case .other: ("", "speaker.wave.2", 3) } }
    static func classify(name: String, transport: UInt32) -> OutputKind {
        if transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE {
            return .bluetooth }
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        if folded.contains("headphone") || folded.contains("headset") || folded.contains("耳机") || folded.contains("earpod") {
            return .wired }
        return transport == kAudioDeviceTransportTypeBuiltIn ? .mac : .other }
}
enum AudioRowOperation: Equatable { case connecting, waitingForOutput, switching, disconnecting }
enum AudioRowFailure: Equatable { case connection, routing, disconnection }
enum AppearanceChoice: String, CaseIterable { case light = "浅色", dark = "深色", automatic = "自动" }
private struct AudioSelection: Equatable, Sendable { var id: String, uid: String }
struct OutputItem: Identifiable, Equatable {
    var id: String, name: String, kind: OutputKind, isCurrent: Bool, pending: Bool, battery: String? = nil
    var failed = false, pendingSelection: Bool? = nil, bluetoothAddress: String? = nil, audioUID: String? = nil
    var connected = true, operation: AudioRowOperation? = nil, failure: AudioRowFailure? = nil, wasOfflineAtRequest = false
    var isInPairedGroup: Bool { bluetoothAddress != nil && (!connected || (pending && wasOfflineAtRequest)) }
    var switchOn: Bool { pendingSelection ?? isCurrent }
    var symbolName: String { kind.symbolName }
    var subtitle: String {
        switch (operation, failure) {
        case (.connecting, _): return "连接中…"
        case (.waitingForOutput, _): return "已连接，正在准备声音…"
        case (.switching, _): return "正在切换"
        case (.disconnecting, _): return "正在断开"
        case (nil, .connection): return "连接失败，请唤醒耳机后重试"
        case (nil, .routing): return connected ? "已连接，声音切换失败，请重试" : "声音切换失败，请重试"
        case (nil, .disconnection): return "未能断开，请重试"
        case (nil, nil): break }
        if pending || failed { return pending ? "正在切换" : "切换失败，请重试" }
        let charge = battery.map { " · \($0)" } ?? ""
        if bluetoothAddress != nil { return (isCurrent ? "正在使用" : connected ? "已连接" : "未连接") + (connected ? charge : "") }
        let label = kind.label; if isCurrent { return (label.isEmpty ? "输出" : "输出 · \(label)") + charge }
        return label.isEmpty ? battery ?? "" : label + charge }
    var actionTitle: String { if isCurrent { return "当前输出" }
        if bluetoothAddress != nil && !connected { return "连接" }; if failure != nil || failed { return "重试" }
        return "使用" }
    var kindRank: Int { kind.presentation.rank }
}
struct DeviceItem: Identifiable, Equatable {
    var id: String { address }
    var address: String, name: String, kind: DeviceKind, connected: Bool, pending: Bool, failed: Bool
    var battery: String? = nil, pendingConnection: Bool? = nil
    var switchOn: Bool { pendingConnection ?? connected }
    var symbolName: String { kind.symbolName }
    var subtitle: String { if pending { return pendingConnection == false ? "正在断开" : "正在连接" }
        if failed { return connected ? "未能断开，请重试" : "未能连接，请重试" }; if let battery, !battery.isEmpty { return battery }
        return connected ? "已连接" : "" }
}

@MainActor @Observable final class AppModel {
    let appearanceState = AppearanceState(), audioState = AudioState(), deviceState = DeviceState()
    let menuState = MenuBarState(), settingsState = SettingsState()
    let screenLockState = ScreenLockState(), keepAwakeState = KeepAwakeState()
    @ObservationIgnored let keepAwake: KeepAwakeController
    @ObservationIgnored let hotKeys: GlobalHotKeyCenter
    @ObservationIgnored var screenLockAction: () throws -> Void = { try NativeScreenLock.shared.lock() }
    @ObservationIgnored var isSessionLocked: () -> Bool = {
        ((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true }
    let permissions = PermissionCenter()
    var isDark: Bool { get { appearanceState.isDark } set { assign(appearanceState, \.isDark, newValue) } }
    var scheduleMode: ScheduleMode { get { appearanceState.scheduleMode } set { assign(appearanceState, \.scheduleMode, newValue) } }
    var customStart: Int { get { appearanceState.customStart } set { assign(appearanceState, \.customStart, newValue) } }
    var customEnd: Int { get { appearanceState.customEnd } set { assign(appearanceState, \.customEnd, newValue) } }
    var launchAtLogin: Bool { get { settingsState.launchAtLogin } set { assign(settingsState, \.launchAtLogin, newValue) } }
    var outputs: [OutputItem] { get { audioState.outputs } set { assign(audioState, \.outputs, newValue) } }
    var inputs: [DeviceItem] { get { deviceState.inputs } set { assign(deviceState, \.inputs, newValue) } }
    var permissionMessage: String? { get { appearanceState.permissionMessage } set { assign(appearanceState, \.permissionMessage, newValue) } }
    var scheduleMenuVisible: Bool { get { appearanceState.scheduleMenuVisible } set { assign(appearanceState, \.scheduleMenuVisible, newValue) } }
    var menuBarFolded: Bool { get { menuState.folded } set { assign(menuState, \.folded, newValue) } }
    var menuBarIcons: [MenuBarIcon] { get { menuState.icons } set { assign(menuState, \.icons, newValue) } }
    var menuBarRevealed: Bool { get { menuState.revealed } set { assign(menuState, \.revealed, newValue) } }
    var menuBarNeedsAccess: Bool { get { menuState.needsAccess } set { assign(menuState, \.needsAccess, newValue) } }
    var menuBarMessage: String? { get { menuState.message }
        set { guard menuState.message != newValue else { return }
            menuState.message = newValue; if newValue == nil { menuState.messageOpensPermissions = false } } }
    private func assign<Object: AnyObject, Value: Equatable>(
        _ object: Object, _ key: ReferenceWritableKeyPath<Object, Value>, _ value: Value
    ) {
        if object[keyPath: key] != value { object[keyPath: key] = value } }
    var menuBarMessageOpensPermissions: Bool { get { menuState.messageOpensPermissions } set { assign(menuState, \.messageOpensPermissions, newValue) } }
    var menuBarOpening: Bool { get { menuState.opening } set { assign(menuState, \.opening, newValue) } }
    var bluetoothGate: BluetoothGate { get { deviceState.bluetoothGate } set { assign(deviceState, \.bluetoothGate, newValue) } }
    private struct MenuBarWork { var deferred = false, reconcileTask: Task<Void, Never>?, reconcilePending = false
        var pendingOwners = Set<String>(), retryWaveOwners = Set<String>(), retries = 0, observing = false
        var scanning = false, scannedAt = Date.distantPast, transitioning = false
        var items: [String: MenuBarIcon] = [:], revision = 0, foldRevision = 0, layoutRevision = 0
        // Work that arrived while a layout, handoff or scan was running. Completions resume it, so nothing polls.
        var refreshPending = false, reconcileBlocked = false, scanRevision = 0
        // Non-nil while a launch restore waits for the startup scan.
        var launchRestoreDeadline: Task<Void, Never>?, launchRestoreSawEvent = false
        var session: MenuBarInteraction? }
    @ObservationIgnored private var fold = MenuBarWork()
    private struct HardwareWork {
        var task: Task<Void, Never>?, dirty = false, wantsBattery = false, revision = 0, bluetoothStarted = false
        var bluetoothStarting = false, pairedNames: [(address: String, name: String, folded: String)] = []
        var batteries: [String: String] = [:] }
    @ObservationIgnored private var hardware = HardwareWork()
    private struct AudioWork {
        var requested: String?, disconnects: [String: Task<Void, Never>] = [:], rowRevisions: [String: Int] = [:]
        var revision = 0, headphoneTask: Task<Void, Never>?, deviceRevision = 0; var endpointWait: Task<Void, any Error>?
        var connections: [String: (id: UUID, connected: Bool, task: Task<Bool, Never>)] = [:]
        var volume: VolumeCommand?, volumeRevision = 0, inputRevision = 0, inputPending = false
        var volumeTask: Task<Void, Never>?, volumeDirty = false
        var lockStart: ContinuousClock.Instant?, lockAttempts = 0, lockFailures = 0; var lockCooldown: Task<Void, Never>? }
    @ObservationIgnored private var audio = AudioWork()
    let store: SettingsStore; let bluetooth = BluetoothService(), ble = BLEBatteryMonitor()
    private let locationFetcher: any SolarLocationFetching, loginItem: any LoginItemManaging
    @ObservationIgnored private var solarLocationPending = false
    @ObservationIgnored private var scheduleTimer: Timer?
    @ObservationIgnored private var scheduleRetries = 0
    private struct Memo<Value> { var revision: UInt64, value: Value }
    @ObservationIgnored private var orderedIcons: Memo<[MenuBarIcon]>?
    @ObservationIgnored private var filteredIcons: Memo<[MenuBarIcon]>?
    @ObservationIgnored private var pinnedEntries: Memo<[PinnedMenuBarEntry]>?
    @ObservationIgnored private var batteryRefreshTimer: Timer?
    @ObservationIgnored private var panelVisible = false
    private let services: SwitchServices, menuServices: MenuBarServices
    @ObservationIgnored private var deviceCommands: [String: LatestRequest<Bool>] = [:]
    @ObservationIgnored private var appearanceCommands: LatestRequest<AppearanceIntent>!
    @ObservationIgnored private var audioCommands: LatestRequest<AudioSelection>!
    @ObservationIgnored private var volumeCommands: LatestRequest<VolumeCommand>!
    @ObservationIgnored private var inputCommands: LatestRequest<InputSelection>!
    private struct InputSelection: Equatable, Sendable { var uid: String, automatic: Bool }
    init(services: SwitchServices? = nil, store: SettingsStore = SettingsStore(), menuServices: MenuBarServices = .live,
         locationFetcher: any SolarLocationFetching = LocationFetcher(), loginItem: any LoginItemManaging = NativeLoginItemManager(),
         keepAwakeBackend: (any KeepAwakeBackend)? = nil, hotKeyBackend: (any HotKeyBackend)? = nil) {
        (self.store, self.services) = (store, services ?? SwitchServices.live(bluetooth: bluetooth))
        (self.menuServices, self.locationFetcher, self.loginItem) = (menuServices, locationFetcher, loginItem)
        self.keepAwake = KeepAwakeController(backend: keepAwakeBackend, state: keepAwakeState)
        (self.hotKeys, audioState.recentHeadphoneID) = (GlobalHotKeyCenter(backend: hotKeyBackend), store.recentHeadphoneID)
        (audioState.lockedInputUID, audioState.lockedInputName) = (store.lockedInputUID, store.lockedInputName)
        (menuState.pinnedKeys, menuState.pinnedLabels) = (store.pinnedMenuBarKeys, store.pinnedMenuBarLabels)
        (menuState.recentKeys, settingsState.rememberMenuBarFold) = (store.recentMenuBarKeys, store.rememberMenuBarFold)
        (settingsState.showAllAudioOutputs, settingsState.hotKeys) = (store.showAllAudioOutputs, store.hotKeys)
        appearanceCommands = LatestRequest( operation: { [services = self.services] intent in
                await SwitchTrace.operation("appearance") { await services.appearance(intent) } },
            completion: { [weak self] intent, ok in self?.appearanceCompleted(intent, ok: ok) })
        audioCommands = LatestRequest( operation: { [weak self] selection in
                guard let self, self.audio.requested == selection.id else { return false }
                return await SwitchTrace.operation("audio") { await self.services.audio(selection.uid) } },
            completion: { [weak self] selection, ok in self?.audioCompleted(selection, ok: ok) })
        volumeCommands = LatestRequest( operation: { [services = self.services] command in
                await SwitchTrace.operation("volume") { await services.applyVolume(command) } }, completion: { [weak self] _, _ in
                guard let self else { return }; audio.volume = nil
                requestHardwareRefresh(includeBattery: false) })
        inputCommands = LatestRequest( operation: { [weak self, services = self.services] selection in
                guard !selection.automatic || self?.audioState.lockedInputUID == selection.uid else { return false }
                return await SwitchTrace.operation("audio-input") { await services.selectInput(selection.uid) } },
            completion: { [weak self] selection, ok in guard let self else { return }
                audio.inputPending = false; if selection.automatic, audioState.lockedInputUID == selection.uid {
                    audio.lockFailures = ok ? 0 : audio.lockFailures + 1 }
                self.requestHardwareRefresh(includeBattery: false) }) }
    @ObservationIgnored var setMenuBarSpacer: ((Bool) -> Void)?
    @ObservationIgnored var applyMenuBarLayout: ((Bool, @escaping @MainActor @Sendable (MenuBarLayoutFailure?) -> Void) -> Void)?
    @ObservationIgnored var dismissPanel: ((@escaping () -> Void) -> Void)?
    @ObservationIgnored var presentPanel: (() -> Void)?
    var appearanceSwitchOn: Bool { appearanceState.requested ?? (scheduleMode != .off || isDark) }
    var appearanceChoice: AppearanceChoice {
        scheduleMode != .off ? .automatic : (appearanceState.requested ?? isDark) ? .dark : .light }
    func selectAppearance(_ choice: AppearanceChoice) {
        if choice == .automatic { selectSchedule(store.automaticSchedule); return }
        let previous = scheduleMode; if previous != .off { store.automaticSchedule = previous }
        (scheduleMode, store.scheduleMode) = (.off, .off); armScheduleTimer()
        requestAppearance(choice == .dark, rollback: previous) }
    var appearanceSubtitle: String { if appearanceState.requested != nil { return "正在切换" }
        if let permissionMessage { return permissionMessage }; switch scheduleMode {
        case .off: return isDark ? "深色" : "浅色"
        case .solar: return "日出到日落"
        case .fixed: return "18:00–06:00"
        case .custom: return Solar.formatRange(start: customStart, end: customEnd) } }
    func trackPanelPresentation() {
        _ = (isDark, scheduleMode, customStart, customEnd, permissionMessage, appearanceState.requested)
        _ = (outputs, audioState.recentHeadphoneID, audioState.volume, audioState.audioInputs, audioState.lockedInputUID,
             inputs, bluetoothGate)
        _ = (menuBarFolded, menuBarIcons, menuBarRevealed, menuBarNeedsAccess, menuBarMessage,
             menuBarMessageOpensPermissions, menuBarOpening, menuState.refreshing, menuState.layoutPending, menuState.recoveryPending,
             menuState.pinnedKeys, menuState.recentKeys, menuState.searchActive, menuState.searchQuery, menuState.searchSelection)
        _ = (screenLockState.pending, screenLockState.message)
        _ = (keepAwakeState.active, keepAwakeState.remainingMinutes, keepAwakeState.message)
    }
    func start() { MenuBarPrefs.restoreIfNeeded()
        refreshMenuBarItems(); (scheduleMode, customStart, customEnd) = (store.scheduleMode, store.customStart, store.customEnd)
        (launchAtLogin, isDark) = (store.launchAtLogin, AppearanceService.isDark()); switch CBCentralManager.authorization {
        case .allowedAlways: bluetoothGate = .ready
        case .denied, .restricted: bluetoothGate = .denied
        default: bluetoothGate = .pending }
        if launchAtLogin { applyLaunchAtLogin(true) }; hotKeys.apply(settingsState.hotKeys)
        bluetooth.onDevicesChanged = { [weak self] in Task { @MainActor [weak self] in
                guard let self else { return }; services.invalidateBluetoothCache()
                guard hardware.bluetoothStarted else { return }
                requestHardwareRefresh(includeBattery: panelVisible) } }
        if CBCentralManager.authorization == .allowedAlways { bluetooth.start()
            hardware.bluetoothStarted = true }
        refreshSchedule()
        requestHardwareRefresh(includeBattery: false); ble.onUpdate = { [weak self] in Task { @MainActor in
                self?.applyKnownBatteries() } }
        AudioOutputService.startWatching(onDevicesChanged: { [weak self] in self?.audio.deviceRevision += 1
            self?.audio.endpointWait?.cancel()
        }, { [weak self] in self?.requestHardwareRefresh(includeBattery: false)
        }, onVolumeChanged: { [weak self] in self?.requestVolumeRefresh() })
        observe(DistributedNotificationCenter.default(), Notification.Name("AppleInterfaceThemeChangedNotification")) {
            $0.isDark = AppearanceService.isDark() }
        let workspace = NSWorkspace.shared.notificationCenter
        observe(NotificationCenter.default, .NSSystemClockDidChange, .NSSystemTimeZoneDidChange) {
            NSTimeZone.resetSystemTimeZone(); $0.refreshSchedule() }
        observe(workspace, NSWorkspace.didWakeNotification) { $0.refreshSchedule()
            $0.keepAwake.refreshRemaining()
            $0.scheduleMenuBarReconcile(newLifecycleEvent: true) }
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification) { $0.handleSessionUnlocked() }
        observe(DistributedNotificationCenter.default(), Notification.Name("com.apple.screenIsUnlocked")) {
            $0.handleSessionUnlocked() }
        observeMenuBarEnvironment() }
    private func observe(_ center: NotificationCenter, _ names: Notification.Name...,
                         action: @escaping @MainActor @Sendable (AppModel) -> Void) {
        for name in names { center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in if let self { action(self) } } } } }
    func observeMenuBarEnvironment() { guard !fold.observing else { return }
        fold.observing = true; observe(NSWorkspace.shared.notificationCenter,
                NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification) {
            $0.scheduleMenuBarReconcile(newLifecycleEvent: true) } }
    /// Returns whether a reconcile scan is now scheduled.
    @discardableResult
    private func scheduleMenuBarReconcile(newLifecycleEvent: Bool = false) -> Bool {
        if fold.launchRestoreDeadline != nil { fold.launchRestoreSawEvent = fold.launchRestoreSawEvent || newLifecycleEvent
            return false }
        guard menuBarFolded, !menuState.recoveryPending else { return false }
        if newLifecycleEvent { (fold.retries, fold.retryWaveOwners) = (0, fold.pendingOwners) }
        guard fold.retries < 3 else { return false }; fold.reconcilePending = true
        guard fold.reconcileTask == nil else { return true }; fold.reconcileTask = Task { [weak self] in
            while let self, self.fold.reconcilePending, self.menuBarFolded, self.fold.retries < 3 {
                self.fold.reconcilePending = false; let delay = self.fold.retries == 0 ? 150 : 500
                try? await Task.sleep(for: .milliseconds(delay)); guard !Task.isCancelled, self.menuBarFolded else { break }
                // Keep the retry for resumeDeferredMenuBarWork instead of spending it on a scan that cannot start.
                guard self.canScanMenuBar else { self.fold.reconcileBlocked = true; break }
                self.fold.retries += 1; await self.reconcileMenuBarFold() }
            guard !Task.isCancelled else { return }; self?.fold.reconcilePending = false
            self?.fold.reconcileTask = nil }
        return true }
    private func cancelMenuBarReconcile() { fold.reconcileTask?.cancel()
        (fold.reconcilePending, fold.pendingOwners, fold.retryWaveOwners, fold.retries) = (false, [], [], 0)
        (fold.reconcileTask, fold.reconcileBlocked) = (nil, false) }
    private func reconcileMenuBarFold() async { let revision = beginMenuBarScan(); fold.reconcileBlocked = false
        let icons = await menuServices.snapshot(); applyMenuBarSnapshot(icons, revision: revision, retryPending: true) }
    /// Called whenever a layout, transition or scan ends. A reconcile scan also satisfies a pending refresh.
    private func resumeDeferredMenuBarWork() { guard canScanMenuBar else { return }
        if fold.reconcileBlocked { fold.reconcileBlocked = false; if scheduleMenuBarReconcile() { return } }
        if fold.refreshPending { refreshMenuBarItems() } }
    func panelDidShow() { if menuBarOpening || menuBarRevealed { setMenuBarFolded(menuBarFolded) }
        keepAwake.refreshRemaining(); preparePanelPresentation(); services.invalidateBluetoothCache()
        refreshMenuBarItems(force: false); requestHardwareRefresh(includeBattery: true)
        if CBCentralManager.authorization == .allowedAlways { ble.refresh(force: true) }
        beginBluetoothIfNeeded(); armBatteryRefreshTimer() }
    func preparePanelPresentation() {
        (outputs, inputs, panelVisible) = (outputs.sorted(by: sortOutputs), inputs.sorted(by: sortDevices), true) }
    func openBluetoothSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Bluetooth")
            ?? URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth")!
        NSWorkspace.shared.open(url) }
    private func beginBluetoothIfNeeded() { switch CBCentralManager.authorization {
        case .denied, .restricted: bluetoothGate = .denied
        case .allowedAlways:
            bluetoothGate = .ready
            if hardware.bluetoothStarted { requestHardwareRefresh(includeBattery: true) } else { loadBluetooth() }
        default: bluetoothGate = .pending } }
    private func loadBluetooth() { guard !hardware.bluetoothStarting else { return }
        hardware.bluetoothStarting = true; let bluetooth = self.bluetooth
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in _ = bluetooth.pairedDevices()
            DispatchQueue.main.async { [weak self] in guard let self else { return }
                let denied = CBCentralManager.authorization == .denied || CBCentralManager.authorization == .restricted
                bluetoothGate = denied ? .denied : .ready; if !denied { bluetooth.start()
                    hardware.bluetoothStarted = true; requestHardwareRefresh(includeBattery: panelVisible)
                    if panelVisible { ble.refresh(force: true) } }
                self.hardware.bluetoothStarting = false } } }
    func panelDidClose() { (panelVisible, scheduleMenuVisible) = (false, false)
        batteryRefreshTimer?.invalidate(); batteryRefreshTimer = nil; clearMenuBarSearch() }
    private func armBatteryRefreshTimer() {
        batteryRefreshTimer?.invalidate()
        batteryRefreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.panelVisible else { return }
                self.requestHardwareRefresh(includeBattery: true)
                if CBCentralManager.authorization == .allowedAlways { self.ble.refresh(force: true) } } } }
    struct PinnedMenuBarEntry: Identifiable, Equatable { var id: String { key }
        var key: String, name: String, icon: MenuBarIcon? }
    // Read every tracked input before consulting a cache, so a cached result still registers its observers.
    var orderedFoldedMenuBarIcons: [MenuBarIcon] {
        let icons = menuBarIcons, pinned = menuState.pinnedKeys, recent = menuState.recentKeys, revision = menuState.projectionRevision
        if let orderedIcons, orderedIcons.revision == revision { return orderedIcons.value }
        let value = MenuBarSearch.ordered(icons, pinnedKeys: pinned, recentKeys: recent)
        orderedIcons = Memo(revision: revision, value: value); return value }
    var filteredFoldedMenuBarIcons: [MenuBarIcon] {
        let ordered = orderedFoldedMenuBarIcons, query = menuState.searchQuery, revision = menuState.searchRevision
        if let filteredIcons, filteredIcons.revision == revision { return filteredIcons.value }
        let value = MenuBarSearch.filter(ordered, query: query)
        filteredIcons = Memo(revision: revision, value: value); return value }
    var pinnedMenuBarIcons: [MenuBarIcon] { menuBarIcons.filter { isMenuBarIconPinned($0) } }
    var pinnedMenuBarEntries: [PinnedMenuBarEntry] {
        let icons = menuBarIcons, keys = menuState.pinnedKeys, labels = menuState.pinnedLabels, revision = menuState.projectionRevision
        if let pinnedEntries, pinnedEntries.revision == revision { return pinnedEntries.value }
        let byKey = Dictionary(icons.map { (MenuBarPinKey.stableKey(for: $0), $0) }, uniquingKeysWith: { first, _ in first })
        let value = keys.sorted().map { key in let icon = byKey[key]
            return PinnedMenuBarEntry(key: key, name: icon?.name ?? labels[key] ?? Self.fallbackLabel(forPinKey: key), icon: icon) }
        pinnedEntries = Memo(revision: revision, value: value); return value }
    var selectedSearchMenuBarIcon: MenuBarIcon? { let matches = filteredFoldedMenuBarIcons
        guard !matches.isEmpty else { return nil }; return matches[max(0, min(menuState.searchSelection, matches.count - 1))] }
    func isMenuBarIconPinned(_ icon: MenuBarIcon) -> Bool { menuState.pinnedKeys.contains(MenuBarPinKey.stableKey(for: icon)) }
    func canPinMenuBarIcon(_ icon: MenuBarIcon) -> Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion == 27 || icon.id.hasPrefix("system.") }
    func setMenuBarIconPinned(_ icon: MenuBarIcon, pinned: Bool) {
        updatePinState(key: MenuBarPinKey.stableKey(for: icon), label: icon.name, pinned: pinned) }
    func unpinMenuBarKey(_ key: String) { updatePinState(key: key, label: nil, pinned: false) }
    private func updatePinState(key: String, label: String?, pinned: Bool) { var keys = menuState.pinnedKeys
        var labels = menuState.pinnedLabels; if pinned { guard keys.insert(key).inserted else { return }
            if let label, !label.isEmpty { labels[key] = label } } else { guard keys.remove(key) != nil else { return }
            labels.removeValue(forKey: key) }
        (menuState.pinnedKeys, menuState.pinnedLabels, store.pinnedMenuBarKeys) = (keys, labels, keys)
        store.pinnedMenuBarLabels = labels
        if menuBarFolded && !menuBarRevealed && !menuState.layoutPending && !menuState.recoveryPending {
            let revision = fold.foldRevision; menuServices.updatePin?(key, pinned, keys) { [weak self] ok in
                guard let self, revision == self.fold.foldRevision else { return }
                if !ok { menuBarMessage = pinned ? "未能将图标固定在菜单栏，展开后即可调整。" : "未能隐藏该图标，请确认其显示开关已由系统记录。" }
                refreshMenuBarItems(force: true) } } }
    func editMenuBarSearchWithoutFieldEditor(characters: String?, backspace: Bool) -> Bool {
        let searching = menuState.searchActive || !menuState.searchQuery.isEmpty
        if backspace { guard searching else { return false }
            if !menuState.searchQuery.isEmpty { menuState.searchQuery.removeLast() } } else {
            guard let characters, let scalar = characters.unicodeScalars.first, !CharacterSet.controlCharacters.contains(scalar),
                  searching || !CharacterSet.whitespacesAndNewlines.contains(scalar) else { return false }
            menuState.searchActive = true; menuState.searchQuery += characters }
        menuState.searchSelection = 0; return true }
    func clearMenuBarSearch() { if menuState.searchActive { menuState.searchActive = false }
        if !menuState.searchQuery.isEmpty { menuState.searchQuery = "" }
        if menuState.searchSelection != 0 { menuState.searchSelection = 0 } }
    func moveMenuBarSearchSelection(_ delta: Int) { let count = filteredFoldedMenuBarIcons.count
        guard count > 0 else { menuState.searchSelection = 0; return }
        let clamped = max(0, min(count - 1, menuState.searchSelection))
        menuState.searchSelection = (clamped + delta + count) % count }
    func setRememberMenuBarFold(_ on: Bool) { (settingsState.rememberMenuBarFold, store.rememberMenuBarFold) = (on, on) }
    /// Longest time a launch restore may wait for the startup scan before folding without it.
    @ObservationIgnored var launchRestoreWait: Duration = .seconds(2)
    private var canRestoreSavedFold: Bool { store.rememberMenuBarFold && store.savedMenuBarFolded
        && !menuState.recoveryPending && !menuBarFolded && menuServices.isTrusted() }
    /// Folding now would discard the startup scan, take another inside the native worker and a third afterwards.
    /// Wait for the current scan and fold with its icons instead.
    func restoreSavedFoldOnLaunch() { guard canRestoreSavedFold, fold.launchRestoreDeadline == nil else { return }
        guard menuServices.waitsForLayout, applyMenuBarLayout != nil, menuBarIcons.isEmpty,
              fold.scanning, fold.scanRevision == fold.revision, !isSessionLocked() else { return restoreSavedFold() }
        fold.launchRestoreDeadline = Task { [weak self, launchRestoreWait] in
            try? await Task.sleep(for: launchRestoreWait); guard !Task.isCancelled else { return }
            self?.finishLaunchRestore() } }
    private func restoreSavedFold() { guard canRestoreSavedFold else { return }
        fold.deferred = isSessionLocked(); if !fold.deferred { setMenuBarFolded(true) } }
    private func finishLaunchRestore() { let sawEvent = fold.launchRestoreSawEvent
        cancelLaunchRestore(); restoreSavedFold()
        if sawEvent { scheduleMenuBarReconcile(newLifecycleEvent: true) } }
    private func cancelLaunchRestore() { fold.launchRestoreDeadline?.cancel()
        (fold.launchRestoreDeadline, fold.launchRestoreSawEvent) = (nil, false) }
    func handleSessionUnlocked() { guard fold.deferred, !isSessionLocked() else { return }
        fold.deferred = false; restoreSavedFold() }
    private static func fallbackLabel(forPinKey key: String) -> String { if let module = MenuBarPinKey.systemModule(from: key) {
            switch module {
            case "WiFi": return "Wi-Fi"
            case "Battery": return "电池"
            case "Sound": return "声音"
            case "FocusModes": return "专注模式"
            default: return module } }
        return MenuBarPinKey.ownerBundle(from: key) ?? key }
    private func recordMenuBarUsage(_ icon: MenuBarIcon) { let key = MenuBarPinKey.stableKey(for: icon)
        let recent = [key] + menuState.recentKeys.filter { $0 != key }.prefix(31)
        (menuState.recentKeys, store.recentMenuBarKeys) = (recent, recent) }
    private func runMenuBarTransition(_ hidden: Bool, completion: @escaping () -> Void) {
        if let transitionWithPinned = menuServices.transitionWithPinned {
            transitionWithPinned(hidden, menuState.pinnedKeys, completion)
        } else { menuServices.transition(hidden, completion) } }
    func setMenuBarFolded(_ on: Bool) { SwitchTrace.intent("fold")
        fold.deferred = false; resetFoldPresentation()
        menuBarFolded = on; menuBarNeedsAccess = on && !menuServices.isTrusted()
        guard !menuBarNeedsAccess else {
            (menuBarFolded, menuBarMessageOpensPermissions) = (false, true)
            menuBarMessage = "需要辅助功能权限。请打开「设置 → 权限」启用辅助功能后重试。"
            return }
        if !on { clearMenuBarSearch() }; let revision = fold.foldRevision
        let transition = { [weak self] in guard let self, revision == fold.foldRevision else { return }
            transitionFold(on) { [weak self] in guard let self else { return }
                if menuServices.refreshesAfterTransition || menuBarIcons.isEmpty { refreshMenuBarItems() } } }
        // A layout that completes immediately must not release deferred scans before this transition has run.
        let waits = menuServices.waitsForLayout; if !waits { fold.transitioning = true }
        requestMenuBarLayout(on, persistIntent: true) { if waits && $0 { transition() } }; if !waits { transition() } }
    private func transitionFold(_ folded: Bool, completed: @escaping () -> Void) { let revision = fold.foldRevision
        fold.transitioning = true
        runMenuBarTransition(folded) { [weak self] in guard let self, revision == fold.foldRevision else { return }
            fold.transitioning = false; completed(); resumeDeferredMenuBarWork() } }
    private func requestMenuBarLayout(_ on: Bool, persistIntent: Bool = false, completed: @escaping (Bool) -> Void = { _ in }) {
        guard let applyMenuBarLayout else { setMenuBarSpacer?(on)
            if persistIntent { store.savedMenuBarFolded = on }; completed(true); resumeDeferredMenuBarWork()
            return }
        let revision = fold.foldRevision; fold.layoutRevision += 1
        let layoutRevision = fold.layoutRevision; menuState.layoutPending = true
        applyMenuBarLayout(on) { [weak self] error in
            guard let self, revision == self.fold.foldRevision, layoutRevision == self.fold.layoutRevision else { return }
            menuState.layoutPending = false; guard let error else { menuState.recoveryPending = false
                if persistIntent { store.savedMenuBarFolded = on }; completed(true); resumeDeferredMenuBarWork()
                return }
            self.fold.revision += 1; self.fold.foldRevision += 1
            self.fold.session?.cancel(); (self.fold.session, self.menuBarFolded) = (nil, error.stillFolded)
            if persistIntent { self.store.savedMenuBarFolded = error.stillFolded }
            (self.menuState.recoveryPending, self.menuBarRevealed, self.menuBarOpening) = (error.stillFolded, false, false)
            (self.menuBarNeedsAccess, self.menuBarMessageOpensPermissions) = (false, error.opensPermissions)
            self.menuBarMessage = error.message
            self.transitionFold(error.stillFolded) { [weak self] in self?.refreshMenuBarItems() }; completed(false) } }
    var menuBarScanPending: Bool { fold.scanning }
    private var menuBarLayoutBusy: Bool { fold.transitioning || menuState.layoutPending || menuBarOpening || menuBarRevealed }
    private var canScanMenuBar: Bool { !menuBarLayoutBusy && !fold.scanning }
    private func beginMenuBarScan() -> Int {
        (fold.scanning, fold.refreshPending, fold.scanRevision) = (true, false, fold.revision); return fold.revision }
    func refreshMenuBarItems(force: Bool = true) {
        guard canScanMenuBar else { if force && menuBarLayoutBusy { fold.refreshPending = true }; return }
        guard force || Date().timeIntervalSince(fold.scannedAt) >= 2 else { return }; let revision = beginMenuBarScan()
        if menuBarIcons.isEmpty && !menuState.refreshing { menuState.refreshing = true }
        Task { [weak self, menuServices] in let icons = await menuServices.snapshot()
            self?.applyMenuBarSnapshot(icons, revision: revision) } }
    private func applyMenuBarSnapshot(_ icons: [MenuBarIcon], revision: Int, retryPending: Bool = false) { fold.scanning = false
        defer { resumeDeferredMenuBarWork() }
        if menuState.refreshing { menuState.refreshing = false }
        guard revision == fold.revision else {
            // A handoff discarded this retry's result, so return its attempt. A cancelled retry belongs to an older fold.
            if retryPending, !Task.isCancelled, menuBarFolded {
                (fold.reconcileBlocked, fold.retries) = (true, max(0, fold.retries - 1)) }
            refreshMenuBarItems(); return }
        var seen = Set<String>(); let icons = icons.filter { seen.insert($0.id).inserted }
        fold.scannedAt = Date(); let previousIDs = Set(menuBarIcons.map(\.id))
        fold.items = Dictionary(uniqueKeysWithValues: icons.map { ($0.id, $0) }); menuBarIcons = icons
        let needsAccess = menuBarFolded && !menuServices.isTrusted(); menuBarNeedsAccess = needsAccess
        // An empty list also folds now: the native worker then takes its own inventory.
        if fold.launchRestoreDeadline != nil { finishLaunchRestore(); return }
        guard menuServices.waitsForLayout, menuBarFolded, !needsAccess else { return }; let appeared = icons.filter { icon in
            guard !icon.id.hasPrefix("system."), !isMenuBarIconPinned(icon) else { return false }
            if !previousIDs.contains(icon.id) { return true }
            return retryPending && icon.target.map { fold.pendingOwners.contains($0.bundleIdentifier) } == true }
        guard !appeared.isEmpty || (retryPending && !fold.pendingOwners.isEmpty) else { return }; extendMenuBarFold(appeared) }
    private func extendMenuBarFold(_ icons: [MenuBarIcon]) { let revision = fold.foldRevision
        let done: @MainActor @Sendable (Bool, Set<String>) -> Void = { [weak self] ok, pending in
            guard let self, revision == self.fold.foldRevision, self.menuBarFolded else { return }
            var retryScheduled = false
            if ok { if !pending.isSubset(of: fold.retryWaveOwners) { fold.retryWaveOwners.formUnion(pending)
                    fold.retries = 0 }
                fold.pendingOwners = pending; if !pending.isEmpty { retryScheduled = scheduleMenuBarReconcile() } }
            // The scheduled retry takes its own scan.
            if !retryScheduled { self.refreshMenuBarItems(force: true) } }
        if let extendWithPinned = menuServices.extendWithPinned { extendWithPinned(icons, menuState.pinnedKeys, done)
        } else { menuServices.extend(icons, done) } }
    func openMenuBarItem(_ icon: MenuBarIcon) {
        guard menuBarFolded, !menuBarOpening, !menuState.layoutPending, !menuState.recoveryPending else { return }
        let icon = fold.items[icon.id] ?? icon; recordMenuBarUsage(icon)
        clearMenuBarSearch(); fold.revision += 1
        let revision = fold.revision; fold.session?.cancel()
        (fold.session, menuBarOpening, menuBarMessage) = (nil, true, nil)
        afterPanelDismissal { [weak self] in self?.beginMenuBarHandoff(icon, revision: revision) } }
    private func beginMenuBarHandoff(_ icon: MenuBarIcon, revision: Int) {
        guard revision == fold.revision, menuBarFolded else { return }; menuBarRevealed = true
        requestMenuBarLayout(false) { [weak self] ok in guard let self else { return }
            guard ok else { presentPanel?(); return }
            guard revision == fold.revision, menuBarFolded else { return }; runMenuBarTransition(false) { [weak self] in
                guard let self, revision == fold.revision, menuBarFolded else { return }
                resolveMenuBarHandoff(icon, revision: revision) } } }
    private func resolveMenuBarHandoff(_ icon: MenuBarIcon, revision: Int) {
        Task { [weak self] in
            var target: MenuBarTarget?
            let deadline = ContinuousClock.now + .seconds(1.2)
            repeat { guard let self, revision == self.fold.revision, self.menuBarFolded else { return }
                let resolved = await Task.detached { () -> (MenuBarTarget, CGRect)? in
                    guard let candidate = MenuBarCensus.target(for: icon), candidate.canPress,
                          let rect = MenuBarCensus.axRect(candidate.element) else { return nil }
                    return (candidate, rect)
                }.value
                if let (candidate, rect) = resolved { let primaryHeight = NSScreen.screens.first?.frame.maxY ?? 0
                    let visible = NSScreen.screens.contains { screen in
                        let frame = screen.frame
                        return CGRect(x: frame.minX, y: primaryHeight - frame.maxY,
                                      width: frame.width, height: frame.height).intersects(rect) }
                    if rect.width > 0 && visible { target = candidate; break } }
                try? await Task.sleep(for: .milliseconds(15)) } while ContinuousClock.now < deadline
            guard let self, revision == self.fold.revision, self.menuBarFolded else { return }; menuBarOpening = false
            guard let target else { finishMenuBarInteraction("这个项目未提供可用的原菜单入口，可用折叠开关展开后直接点击原图标。")
                return }
            let session = MenuBarInteraction(target: target) { [weak self] message in
                guard let self, revision == self.fold.revision else { return }; finishMenuBarInteraction(message) }
            self.fold.session = session; session.start() } }
    private func finishMenuBarInteraction(_ message: String?) { fold.session?.cancel()
        (fold.session, menuBarOpening, menuBarRevealed, menuBarMessageOpensPermissions) = (nil, false, false, false)
        menuBarMessage = message; if menuBarFolded { let revision = fold.revision
            requestMenuBarLayout(true) { [weak self] ok in
                guard let self, ok, revision == self.fold.revision, self.menuBarFolded else { return }
                runMenuBarTransition(true) { [weak self] in guard let self, revision == fold.revision else { return }
                    if message != nil { presentPanel?() } } } } else if message != nil { presentPanel?() } }
    func openMenuBarApplication(_ icon: MenuBarIcon) { let icon = fold.items[icon.id] ?? icon
        guard let target = icon.target, let app = NSRunningApplication(processIdentifier: target.pid),
              let url = MenuBarCensus.ownerApplicationURL(app) else { return }
        if menuBarRevealed { finishMenuBarInteraction(nil) }; let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        afterPanelDismissal { NSWorkspace.shared.openApplication(at: url, configuration: configuration) } }
    private func resetFoldPresentation() { fold.revision += 1
        fold.foldRevision += 1; fold.session?.cancel()
        fold.session = nil; cancelMenuBarReconcile(); cancelLaunchRestore()
        (menuBarRevealed, menuBarOpening, menuBarMessage, menuBarMessageOpensPermissions) = (false, false, nil, false) }
    func restoreMenuBarFold() { resetFoldPresentation(); fold.refreshPending = false
        (fold.transitioning, menuBarFolded, menuBarNeedsAccess, menuBarIcons) = (false, false, false, [])
        requestMenuBarLayout(false); MenuBarPrefs.show() }
    func setAppearanceSwitch(_ on: Bool) { SwitchTrace.intent("appearance")
        let previous = scheduleMode
        if !on { scheduleMode = .off; store.scheduleMode = .off; armScheduleTimer() }
        requestAppearance(on, rollback: on ? nil : previous); SwitchTrace.applied("appearance-intent") }
    private func requestAppearance(_ dark: Bool, rollback: ScheduleMode?) {
        (appearanceState.requested, permissionMessage) = (dark, nil)
        appearanceCommands.submit(.init(dark: dark, fromUser: true, rollback: rollback)) }
    private func appearanceCompleted(_ intent: AppearanceIntent, ok: Bool) { appearanceState.requested = nil
        if ok { (isDark, permissionMessage, scheduleRetries) = (intent.dark, nil, 0) } else {
            if let previous = intent.rollback, scheduleMode == .off { (scheduleMode, store.scheduleMode) = (previous, previous)
                armScheduleTimer() }
            // The next transition can be half a day away, so give a failed automatic switch a few more chances.
            if !intent.fromUser, scheduleRetries < 5 { scheduleRetries += 1; armScheduleTimer(retry: true) }
            permissionMessage = AppearanceService.permissionSubtitle }
        SwitchTrace.applied("appearance-result") }
    func selectSchedule(_ mode: ScheduleMode) {
        (scheduleMode, store.scheduleMode, store.automaticSchedule, permissionMessage) = (mode, mode, mode, nil)
        if mode == .solar { prepareSolarCoordinate() }; refreshSchedule()
        scheduleMenuVisible = false }
    func setCustomStart(_ minutes: Int) { (customStart, store.customStart) = (minutes, minutes)
        if scheduleMode == .custom { refreshSchedule() } }
    func setCustomEnd(_ minutes: Int) { (customEnd, store.customEnd) = (minutes, minutes)
        if scheduleMode == .custom { refreshSchedule() } }
    func setLaunchAtLogin(_ on: Bool) { applyLaunchAtLogin(on) }

    func selectOutput(_ item: OutputItem, on: Bool) {
        guard let current = outputs.first(where: { $0.id == item.id }), let target = outputTarget(current, on: on) else { return }
        SwitchTrace.intent("audio"); beginAudioIntent(target)
        defer { SwitchTrace.applied("audio-intent") }
        guard let address = target.bluetoothAddress else {
            audioCommands.submit(.init(id: target.id, uid: target.audioUID ?? target.id)); return }
        let revision = audio.revision
        audio.headphoneTask = Task { [weak self] in
            guard let self else { return }
            let needsConnection = !target.connected || audio.connections[AudioOutputInventory.addressKey(address)] != nil
            if needsConnection { updateOutput(target.id) { $0.operation = .connecting } }
            let connected = needsConnection ? await headphoneConnection(address, connected: true) : true
            guard audio.revision == revision, !Task.isCancelled else { return }
            hardware.revision += 1
            guard connected else { audioPreparationFailed(id: target.id, failure: .connection)
                return }
            self.updateOutput(target.id) { $0.connected = true; $0.operation = .waitingForOutput }
            let deadline = ContinuousClock.now + .seconds(self.services.audioReadyTimeout)
            repeat { let deviceRevision = self.audio.deviceRevision
                let available = await self.services.availableOutputs()
                guard self.audio.revision == revision, !Task.isCancelled else { return }
                if let endpoint = AudioOutputInventory.endpoint(for: address, in: available) {
                    self.updateOutput(target.id) { $0.audioUID = endpoint.uid; $0.operation = .switching }
                    self.audioCommands.submit(AudioSelection(id: target.id, uid: endpoint.uid)); self.audio.headphoneTask = nil
                    return }
                if deviceRevision == self.audio.deviceRevision, ContinuousClock.now < deadline {
                    let nextCheck = min(deadline, ContinuousClock.now + self.services.audioReadyCheckInterval)
                    let wait = Task { try await Task.sleep(until: nextCheck, clock: .continuous) }
                    self.audio.endpointWait = wait
                    await withTaskCancellationHandler { _ = await wait.result } onCancel: { wait.cancel() }
                    guard self.audio.revision == revision, !Task.isCancelled else { return }
                    self.audio.endpointWait = nil } } while ContinuousClock.now < deadline
            guard self.audio.revision == revision, !Task.isCancelled else { return }
            self.audioPreparationFailed(id: target.id, failure: .routing) } }
    private func outputTarget(_ current: OutputItem, on: Bool) -> OutputItem? {
        if on { return !current.switchOn || current.failure != nil || current.operation == .disconnecting ? current : nil }
        guard current.switchOn else { return nil }
        return outputs.first { $0.kind == .mac && $0.id != current.id } ?? outputs.first { $0.id != current.id } }
    private func beginAudioIntent(_ target: OutputItem) { let id = target.id
        audio.revision += 1; audio.headphoneTask?.cancel()
        audio.headphoneTask = nil; audio.endpointWait?.cancel()
        audio.endpointWait = nil; hardware.revision += 1
        audio.requested = id; audio.rowRevisions[id, default: 0] += 1
        updateOutputs { let selected = $0.id == id
            ($0.pending, $0.pendingSelection) = (selected || audio.disconnects[$0.id] != nil, selected)
            if selected { ($0.failed, $0.failure, $0.wasOfflineAtRequest) = (false, nil, target.isInPairedGroup)
                $0.operation = target.bluetoothAddress != nil && !target.connected ? .connecting : .switching
            } else if $0.operation != .disconnecting { $0.operation = nil } } }
    private func headphoneConnection(_ address: String, connected: Bool) async -> Bool {
        let key = AudioOutputInventory.addressKey(address)
        if let job = audio.connections[key], job.connected == connected { return await job.task.value }
        let previous = audio.connections[key]?.task; let id = UUID()
        let task = Task { [services] in if let previous { _ = await previous.value }
            return await services.device(address, connected) }
        audio.connections[key] = (id, connected, task); let ok = await task.value
        if audio.connections[key]?.id == id { audio.connections.removeValue(forKey: key) }; return ok }
    func disconnectOutput(_ item: OutputItem) { guard let current = outputs.first(where: { $0.id == item.id }),
              let address = current.bluetoothAddress, current.connected, !current.pending else { return }
        hardware.revision += 1; audio.rowRevisions[current.id, default: 0] += 1
        let revision = audio.rowRevisions[current.id]!
        updateOutput(current.id) { ($0.pending, $0.operation, $0.failure, $0.failed) = (true, .disconnecting, nil, false) }
        audio.disconnects[current.id] = Task { [weak self] in guard let self else { return }
            let ok = await headphoneConnection(address, connected: false); hardware.revision += 1
            audio.disconnects.removeValue(forKey: current.id)
            if audio.rowRevisions[current.id] == revision { updateOutput(current.id) {
                    ($0.pending, $0.operation, $0.pendingSelection) = (false, nil, nil)
                    $0.failure = ok ? nil : .disconnection
                    if ok { ($0.connected, $0.isCurrent, $0.audioUID, $0.battery) = (false, false, nil, nil) } } }
            self.requestHardwareRefresh(includeBattery: false) } }
    func activateOutput(_ item: OutputItem) {
        if item.failure == .disconnection { disconnectOutput(item) } else { selectOutput(item, on: true) } }
    private func audioPreparationFailed(id: String, failure: AudioRowFailure) { hardware.revision += 1
        (audio.requested, audio.headphoneTask) = (nil, nil); finishAudioRows(id: id) { $0.failure = failure }
        requestHardwareRefresh(includeBattery: false) }
    private func updateOutputs(where matches: (OutputItem) -> Bool = { _ in true }, _ change: (inout OutputItem) -> Void) {
        var next = outputs; for index in next.indices where matches(next[index]) { change(&next[index]) }
        outputs = next }
    private func updateOutput(_ id: String, _ change: (inout OutputItem) -> Void) {
        updateOutputs(where: { $0.id == id }, change) }
    private func finishAudioRows(id: String, routed: Bool = false, _ updateTarget: (inout OutputItem) -> Void) {
        updateOutputs { ($0.pending, $0.pendingSelection) = (audio.disconnects[$0.id] != nil, nil)
            if !$0.pending { $0.operation = nil }; if routed { $0.isCurrent = $0.id == id }
            if $0.id == id { updateTarget(&$0) } } }
    private func audioCompleted(_ selection: AudioSelection, ok: Bool) { guard audio.requested == selection.id else { return }
        hardware.revision += 1; audio.requested = nil
        finishAudioRows(id: selection.id, routed: ok) {
            ($0.failed, $0.failure) = (!ok, !ok && $0.bluetoothAddress != nil ? .routing : nil) }
        if ok, outputs.contains(where: { $0.id == selection.id && $0.bluetoothAddress != nil }) {
            (store.recentHeadphoneID, audioState.recentHeadphoneID) = (selection.id, selection.id) }
        requestHardwareRefresh(includeBattery: false); SwitchTrace.applied("audio-result") }
    func toggleDevice(_ item: DeviceItem, on: Bool) {
        guard let current = inputs.first(where: { $0.address == item.address }), current.switchOn != on else { return }
        SwitchTrace.intent("bluetooth"); hardware.revision += 1
        update(address: item.address) { device in
            (device.pending, device.pendingConnection, device.failed) = (true, on, false) }
        let address = item.address; if deviceCommands[address] == nil { deviceCommands[address] = LatestRequest<Bool>(
                operation: { [services] connected in
                    await SwitchTrace.operation("bluetooth") { await services.device(address, connected) } },
                completion: { [weak self] connected, ok in guard let self else { return }
                    hardware.revision += 1; update(address: address) { device in
                        (device.pending, device.pendingConnection, device.failed) = (false, nil, !ok)
                        if ok { device.connected = connected } }
                    self.requestHardwareRefresh(includeBattery: self.panelVisible); SwitchTrace.applied("bluetooth-result") }) }
        deviceCommands[address]?.submit(on); SwitchTrace.applied("bluetooth-intent") }
    func toggleKeepAwake() { keepAwake.toggle(defaultDuration: .indefinite) }
    func startKeepAwake(_ duration: KeepAwakeDuration) { keepAwake.start(duration: duration) }
    func stopKeepAwake() { keepAwake.stop() }
    @discardableResult
    func setHotKey(_ combo: HotKeyCombo?, for action: HotKeyAction) -> Bool { let ok = hotKeys.set(combo, for: action)
        (settingsState.hotKeys, store.hotKeys) = (hotKeys.assignments, hotKeys.assignments); return ok }
    func suspendHotKeys(_ suspended: Bool) { hotKeys.setSuspended(suspended) }
    func setOutputVolume(_ scalar: Float) { guard var volume = audioState.volume, volume.canAdjustVolume else { return }
        let clamped = max(0, min(1, scalar)); var command = volumeCommand(for: volume.deviceUID)
        (command.scalar, volume.volume) = (clamped, clamped)
        if clamped > 0, volume.muted, volume.canMute { (volume.muted, command.muted) = (false, false) }
        submitVolume(command, optimisticState: volume) }
    func toggleOutputMute() { guard var volume = audioState.volume, volume.canMute else { return }
        var command = volumeCommand(for: volume.deviceUID); volume.muted.toggle()
        command.muted = volume.muted; submitVolume(command, optimisticState: volume) }
    private func volumeCommand(for uid: String) -> VolumeCommand {
        if let pending = audio.volume, pending.deviceUID == uid { return pending }; return VolumeCommand(deviceUID: uid) }
    private func submitVolume(_ command: VolumeCommand, optimisticState: OutputVolumeState) { audio.volumeRevision += 1
        (audio.volume, audioState.volume) = (command, optimisticState); volumeCommands.submit(command) }
    func selectAudioInput(_ input: ListedInput) { if audioState.lockedInputUID != nil {
            setLockedAudioInput(uid: input.uid, name: input.name); return }
        resetInputLockBackoff(); audioState.audioInputs = audioState.audioInputs.map {
            .init(uid: $0.uid, name: $0.name, transport: $0.transport, isCurrent: $0.uid == input.uid) }
        submitInput(input.uid, automatic: false) }
    func toggleLockCurrentAudioInput() { if audioState.lockedInputUID != nil { setLockedAudioInput(uid: nil, name: nil); return }
        guard let current = audioState.audioInputs.first(where: \.isCurrent) ?? audioState.audioInputs.first else { return }
        setLockedAudioInput(uid: current.uid, name: current.name) }
    func setLockedAudioInput(uid: String?, name: String?) {
        (audioState.lockedInputUID, audioState.lockedInputName, store.lockedInputUID) = (uid, name, uid)
        store.lockedInputName = name; resetInputLockBackoff()
        if let uid, audioState.audioInputs.contains(where: { $0.uid == uid && !$0.isCurrent }) {
            submitInput(uid, automatic: false) } }
    private func submitInput(_ uid: String, automatic: Bool) { audio.inputRevision += 1
        audio.inputPending = true; inputCommands.submit(InputSelection(uid: uid, automatic: automatic)) }
    private func resetInputLockBackoff() { audio.lockCooldown?.cancel()
        (audio.lockCooldown, audio.lockStart, audio.lockAttempts, audio.lockFailures) = (nil, nil, 0, 0)
        audioState.inputLockPaused = false }
    private func enforceInputLock(_ device: ListedInput) { let now = ContinuousClock.now
        if let start = audio.lockStart, now >= start.advanced(by: .seconds(10)) { resetInputLockBackoff() }
        if device.isCurrent { (audio.lockFailures, audioState.inputLockPaused) = (0, false); return }
        let start = audio.lockStart ?? now; audio.lockStart = start
        if audio.lockAttempts < 3 && audio.lockFailures < 2 { audio.lockAttempts += 1
            submitInput(device.uid, automatic: true) } else { audioState.inputLockPaused = true
            guard audio.lockCooldown == nil else { return }
            audio.lockCooldown = Task { [weak self] in try? await Task.sleep(until: start + .seconds(10), clock: .continuous)
                guard !Task.isCancelled, let self else { return }; resetInputLockBackoff()
                requestHardwareRefresh(includeBattery: false) } } }
    func setShowAllAudioOutputs(_ on: Bool) { guard settingsState.showAllAudioOutputs != on else { return }
        (settingsState.showAllAudioOutputs, store.showAllAudioOutputs) = (on, on); hardware.revision += 1
        requestHardwareRefresh(includeBattery: false) }
    func lockScreen() { guard !screenLockState.pending else { return }
        (screenLockState.pending, screenLockState.message) = (true, nil); var performed = false
        let action = { [weak self] in guard let self, !performed else { return }
            performed = true; defer { screenLockState.pending = false }
            do { try screenLockAction() }
            catch { screenLockState.message = "锁屏失败：\(error.localizedDescription)"
                presentPanel?() } }
        afterPanelDismissal(action) }
    func openSettings() { afterPanelDismissal { SettingsWindow.show(model: self) } }
    private func afterPanelDismissal(_ action: @escaping () -> Void) {
        if let dismissPanel { dismissPanel(action) } else { action() } }
    func openPermissions() { settingsState.selectedTab = .permissions; openSettings() }
    private func prepareSolarCoordinate() { if store.latitude != nil, store.longitude != nil, !store.locationIsEstimate { return }
        if store.didAskLocation, store.latitude != nil, !locationFetcher.isAuthorized { return }
        guard !solarLocationPending else { return }; (solarLocationPending, store.didAskLocation) = (true, true)
        locationFetcher.request { [weak self] location in Task { @MainActor [weak self] in
                guard let self else { return }; solarLocationPending = false
                let place = location.map { ($0.coordinate.latitude, $0.coordinate.longitude) } ?? TimeZoneEstimate.coordinate()
                (store.latitude, store.longitude, store.locationIsEstimate) = (place.0, place.1, location == nil)
                refreshSchedule() } } }
    private func coordinate() -> (Double, Double) {
        if let latitude = store.latitude, let longitude = store.longitude { return (latitude, longitude) }
        return TimeZoneEstimate.coordinate() }
    private func applyScheduleIfNeeded() { guard scheduleMode != .off else { return }
        let place = coordinate(); let shouldBeDark = Solar.isDark(
            at: Date(), mode: scheduleMode, customStart: customStart, customEnd: customEnd, latitude: place.0, longitude: place.1,
            timeZone: .current)
        guard appearanceState.requested != shouldBeDark, appearanceState.requested != nil || shouldBeDark != isDark else { return }
        appearanceState.requested = shouldBeDark
        appearanceCommands.submit(AppearanceIntent(dark: shouldBeDark, fromUser: false)) }
    private func refreshSchedule() { scheduleRetries = 0; applyScheduleIfNeeded(); armScheduleTimer() }
    var scheduleWakeDate: Date? { scheduleTimer?.fireDate }
    /// One wakeup per transition, and none while the schedule is off.
    private func armScheduleTimer(retry: Bool = false) { scheduleTimer?.invalidate(); scheduleTimer = nil
        guard scheduleMode != .off else { return }
        let now = Date(), place = coordinate()
        guard let next = retry ? now.addingTimeInterval(60) : Self.nextScheduleTransition(after: now, mode: scheduleMode,
            customStart: customStart, customEnd: customEnd, latitude: place.0, longitude: place.1, timeZone: .current) else { return }
        let fire = min(max(next, now.addingTimeInterval(1)), now.addingTimeInterval(12 * 3600))
        let timer = Timer(fire: fire, interval: 0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in guard let self else { return }
                if !retry { scheduleRetries = 0 }; applyScheduleIfNeeded(); armScheduleTimer() } }
        timer.tolerance = 1; RunLoop.main.add(timer, forMode: .common); scheduleTimer = timer }
    /// The next moment `Solar.isDark` can change, or nil when it never does.
    nonisolated static func nextScheduleTransition(after now: Date, mode: ScheduleMode, customStart: Int, customEnd: Int,
                                                   latitude: Double, longitude: Double, timeZone: TimeZone) -> Date? {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        func next(_ minutes: Int...) -> Date? {
            minutes.compactMap { minute in
                calendar.nextDate(after: now, matching: DateComponents(hour: minute / 60, minute: minute % 60, second: 0),
                                  matchingPolicy: .nextTime) }.min() }
        func minuteOfDay(_ minute: Int) -> Int { (minute % 1440 + 1440) % 1440 }
        switch mode {
        case .off: return nil
        case .fixed: return next(6 * 60, 18 * 60)
        case .custom:
            let start = minuteOfDay(customStart), end = minuteOfDay(customEnd)
            return start == end ? nil : next(start, end)
        case .solar:
            func upcoming(on day: Date) -> Date? {
                Solar.sunriseSunset(on: day, latitude: latitude, longitude: longitude, timeZone: timeZone)
                    .flatMap { [$0.sunrise, $0.sunset].filter { $0 > now }.min() } }
            guard let tomorrow = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else { return nil }
            // Without a sunrise or sunset, the answer can only change with the calendar day.
            let polar = Solar.sunriseSunset(on: now, latitude: latitude, longitude: longitude, timeZone: timeZone) == nil
            return (polar ? nil : upcoming(on: now) ?? upcoming(on: tomorrow)) ?? tomorrow.addingTimeInterval(1) } }

    func requestHardwareRefresh(includeBattery: Bool) {
        (hardware.dirty, hardware.wantsBattery) = (true, hardware.wantsBattery || includeBattery)
        guard hardware.task == nil else { return }
        hardware.task = Task { [weak self] in
            await Task.yield()
            guard let self else { return }
            while hardware.dirty {
                hardware.dirty = false
                let battery = hardware.wantsBattery; hardware.wantsBattery = false
                let includeHidden = settingsState.showAllAudioOutputs; let revision = hardware.revision
                let volumeReadRevision = audio.volume == nil ? audio.volumeRevision : nil
                let inputReadRevision = audio.inputPending ? nil : audio.inputRevision
                let snapshot = await SwitchTrace.operation("hardware-refresh") {
                    if let snapshotWithHiddenAudio = services.snapshotWithHiddenAudio {
                        return await snapshotWithHiddenAudio(battery, includeHidden) }
                    return await services.snapshot(battery) }
                if revision == hardware.revision {
                    applyHardwareSnapshot(snapshot, acceptVolume: volumeReadRevision == audio.volumeRevision,
                                               acceptInputs: inputReadRevision == audio.inputRevision)
                } else { (hardware.dirty, hardware.wantsBattery) = (true, hardware.wantsBattery || battery) }
                if hardware.dirty { await Task.yield() } }
            self.hardware.task = nil } }
    func finishHardwareRefresh() async { await hardware.task?.value }
    /// Volume keys and other apps' sliders send bursts of events. Read only the level, not the device lists.
    func requestVolumeRefresh() {
        guard let readVolume = services.readVolume else { return requestHardwareRefresh(includeBattery: false) }
        // A pending command owns the level, and its completion runs a full refresh.
        guard audio.volume == nil else { return }
        // A full snapshot already in progress may hold the level from before this event.
        audio.volumeRevision += 1; audio.volumeDirty = true
        guard audio.volumeTask == nil else { return }
        audio.volumeTask = Task { [weak self] in
            while let self, self.audio.volumeDirty { self.audio.volumeDirty = false
                let volumeReadRevision = self.audio.volumeRevision, volume = await readVolume()
                guard self.audio.volume == nil, volumeReadRevision == self.audio.volumeRevision else { continue }
                if self.audioState.volume != volume { self.audioState.volume = volume } }
            self?.audio.volumeTask = nil } }
    func finishVolumeRefresh() async { await audio.volumeTask?.value }
    private func applyHardwareSnapshot(_ snapshot: HardwareSnapshot, acceptVolume: Bool, acceptInputs: Bool) {
        let start = DispatchTime.now().uptimeNanoseconds; defer { SwitchTrace.duration("hardware-apply", since: start) }
        hardware.pairedNames = snapshot.devices.map { ($0.address, $0.name, Self.foldName($0.name)) }; hardware.batteries = snapshot.batteries
        let inventory = AudioOutputInventory.items(snapshot); if audioState.recentHeadphoneID == nil,
           let active = inventory.first(where: { $0.isCurrent && $0.bluetoothAddress != nil }) {
            (audioState.recentHeadphoneID, store.recentHeadphoneID) = (active.id, active.id) }
        let audioAddresses = Set(inventory.compactMap(\.bluetoothAddress).map(AudioOutputInventory.addressKey))
        let previousInputs = Dictionary(uniqueKeysWithValues: inputs.map { ($0.address, $0) })
        let nextDevices = snapshot.devices.filter { !audioAddresses.contains(AudioOutputInventory.addressKey($0.address)) }
        let nextInputs = nextDevices.map { device in
            let prior = previousInputs[device.address]
            return DeviceItem(address: device.address, name: device.name, kind: device.kind,
                connected: device.connected, pending: prior?.pending ?? false,
                failed: prior?.connected == device.connected && prior?.failed == true,
                battery: batteryLabel(name: device.name, address: device.address) ?? prior?.battery,
                pendingConnection: prior?.pendingConnection)
        }.sorted(by: sortDevices)
        inputs = StableRows.ordered(nextInputs, previous: inputs, preserve: panelVisible)
        if hardware.bluetoothStarted { bluetooth.watchDevices(addresses: snapshot.devices.map(\.address)) }
        let previousOutputs = Dictionary(uniqueKeysWithValues: outputs.map { ($0.id, $0) })
        let nextOutputs = inventory.map { item in var next = item
            let prior = previousOutputs[item.id]; next.pending = audio.requested == item.id || audio.disconnects[item.id] != nil
            next.operation = next.pending ? prior?.operation : nil
            next.wasOfflineAtRequest = next.pending && prior?.wasOfflineAtRequest == true
            next.pendingSelection = audio.requested.map { $0 == item.id }
            next.failed = !item.isCurrent && prior?.failed == true
            if let failure = prior?.failure { let resolved = (failure == .connection && item.connected) ||
                    (failure == .routing && item.isCurrent) ||
                    (failure == .disconnection && !item.connected)
                next.failure = resolved ? nil : failure }
            if item.kind == .bluetooth && item.connected {
                next.battery = batteryLabel(name: item.name, address: item.bluetoothAddress) }
            return next
        }.sorted(by: sortOutputs)
        outputs = StableRows.ordered(nextOutputs, previous: outputs, preserve: panelVisible)
        if acceptVolume { audio.volumeRevision += 1 // Supersedes any older volume-only read.
            if audioState.volume != snapshot.volume { audioState.volume = snapshot.volume } }
        if acceptInputs { let lockedUID = audioState.lockedInputUID
            let wasPresent = audioState.audioInputs.contains { $0.uid == lockedUID }
            let lockedDevice = snapshot.inputs.first { $0.uid == lockedUID }
            if wasPresent != (lockedDevice != nil) { resetInputLockBackoff() }
            if audioState.audioInputs != snapshot.inputs { audioState.audioInputs = snapshot.inputs }
            if let lockedDevice { if audioState.lockedInputName != lockedDevice.name {
                    (audioState.lockedInputName, store.lockedInputName) = (lockedDevice.name, lockedDevice.name) }
                enforceInputLock(lockedDevice) } }
        SwitchTrace.applied("hardware-snapshot") }
    private func applyKnownBatteries() { var nextInputs = inputs
        for index in nextInputs.indices {
            if let label = batteryLabel(name: nextInputs[index].name, address: nextInputs[index].address) {
                nextInputs[index].battery = label } }
        inputs = nextInputs; updateOutputs(where: { $0.kind == .bluetooth && $0.connected }) {
            if let label = batteryLabel(name: $0.name, address: $0.bluetoothAddress) { $0.battery = label } } }
    private func sortOutputs(_ lhs: OutputItem, _ rhs: OutputItem) -> Bool {
        if lhs.isCurrent != rhs.isCurrent { return lhs.isCurrent && !rhs.isCurrent }
        if lhs.kindRank != rhs.kindRank { return lhs.kindRank < rhs.kindRank }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
    private func batteryLabel(name: String, address: String?) -> String? { if let address {
            if let label = hardware.batteries[address] { return label }
            let folded = Self.foldName(name)
            guard hardware.pairedNames.lazy.filter({ Self.namesMatch($0.folded, folded) }).prefix(2).count == 1 else { return nil }
            return ble.level(named: name) }
        let folded = Self.foldName(name), match = hardware.pairedNames.first { Self.namesMatch($0.folded, folded) }
        return match.flatMap { hardware.batteries[$0.address] } ?? ble.level(named: name)
            ?? match.flatMap { ble.level(named: $0.name) } }
    private static func foldName(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
    private static func namesMatch(_ left: String, _ right: String) -> Bool {
        left == right || left.contains(right) || right.contains(left) }
    private func sortDevices(_ lhs: DeviceItem, _ rhs: DeviceItem) -> Bool {
        if lhs.connected != rhs.connected { return lhs.connected && !rhs.connected }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending }
    private func update(address: String, _ change: (inout DeviceItem) -> Void) {
        if let index = inputs.firstIndex(where: { $0.address == address }) { change(&inputs[index]) } }
    private func applyLaunchAtLogin(_ on: Bool) {
        do { try loginItem.setEnabled(on); launchAtLogin = on } catch { launchAtLogin = loginItem.enabled }
        store.launchAtLogin = launchAtLogin }
}
@MainActor protocol LoginItemManaging {
    var enabled: Bool { get }
    func setEnabled(_ on: Bool) throws
}
struct NativeLoginItemManager: LoginItemManaging {
    var enabled: Bool { SMAppService.mainApp.status == .enabled }
    func setEnabled(_ on: Bool) throws { guard on != enabled else { return }
        if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
}
@MainActor protocol SolarLocationFetching {
    var isAuthorized: Bool { get }
    func request(_ completion: @escaping (CLLocation?) -> Void)
}
final class LocationFetcher: NSObject, @MainActor CLLocationManagerDelegate, SolarLocationFetching {
    private let manager = CLLocationManager()
    private var completion: ((CLLocation?) -> Void)?
    var isAuthorized: Bool { manager.authorizationStatus == .authorized || manager.authorizationStatus == .authorizedAlways }
    func request(_ completion: @escaping (CLLocation?) -> Void) { NSApp.activate()
        (self.completion, manager.delegate) = (completion, self); switch manager.authorizationStatus {
        case .authorized, .authorizedAlways: manager.requestLocation()
        case .notDetermined: manager.requestWhenInUseAuthorization()
        default: finish(nil) } }
    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) { switch manager.authorizationStatus {
        case .authorized, .authorizedAlways: manager.requestLocation()
        case .denied, .restricted: finish(nil)
        default: break } }
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) { finish(locations.last) }
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) { finish(nil) }
    private func finish(_ location: CLLocation?) { let completion = completion
        self.completion = nil; completion?(location) }
}
