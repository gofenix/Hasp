import CoreBluetooth
import Foundation
import OSLog
import Observation
@MainActor @Observable final class AppearanceState {
    var isDark = false; var scheduleMode: ScheduleMode = .off
    var customStart = 18 * 60; var customEnd = 6 * 60
    var permissionMessage: String?
    var scheduleMenuVisible = false; var requested: Bool?
}
@MainActor @Observable final class AudioState {
    var outputs: [OutputItem] = []; var recentHeadphoneID: String?
    var volume: OutputVolumeState? = nil; var audioInputs: [ListedInput] = []
    var lockedInputUID: String? = nil; var lockedInputName: String? = nil
    var inputLockPaused = false
}
@MainActor @Observable final class DeviceState {
    var inputs: [DeviceItem] = []; var bluetoothGate: BluetoothGate = .pending
}
@MainActor @Observable final class MenuBarState {
    var folded = false; var icons: [MenuBarIcon] = []
    var revealed = false; var needsAccess = false
    var message: String?
    var messageOpensPermissions = false; var opening = false
    var refreshing = false; var layoutPending = false
    var recoveryPending = false; var pinnedKeys: Set<String> = []
    var pinnedLabels: [String: String] = [:]; var recentKeys: [String] = []
    var searchActive = false; var searchQuery = ""
    var searchSelection = 0; var switchOn: Bool { folded && !revealed }
    var progressDescription: String { revealed ? "正在显示原菜单…" : folded ? "正在折叠状态栏…" : "正在展开状态栏…" }
}
enum SettingsTab: Hashable { case general, permissions }
@MainActor @Observable final class SettingsState {
    var panelMaxHeight: CGFloat = 720; var launchAtLogin = true
    var selectedTab: SettingsTab = .general; var rememberMenuBarFold = true
    var showAllAudioOutputs = false; var hotKeys: [HotKeyAction: HotKeyCombo] = [:]
}
final class SettingsStore {
    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    private subscript<Value>(_ key: String) -> Value? { get { defaults.object(forKey: key) as? Value }
        set { defaults.set(newValue, forKey: key) } }
    private func flag(_ key: String, fallback: Bool = false) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key) }
    private func mode(_ key: String) -> ScheduleMode? { (self[key] as String?).flatMap(ScheduleMode.init(rawValue:)) }
    var recentHeadphoneID: String? { get { self[#function] } set { self[#function] = newValue } }
    var automaticSchedule: ScheduleMode {
        get { mode(#function) ?? .solar }
        set { if newValue != .off { self[#function] = newValue.rawValue } }
    }
    var scheduleMode: ScheduleMode { get { mode(#function) ?? .off } set { self[#function] = newValue.rawValue } }
    var customStart: Int { get { self[#function] ?? 18 * 60 } set { self[#function] = newValue } }
    var customEnd: Int { get { self[#function] ?? 6 * 60 } set { self[#function] = newValue } }
    var launchAtLogin: Bool { get { flag(#function, fallback: true) } set { self[#function] = newValue } }
    var latitude: Double? { get { self[#function] } set { self[#function] = newValue } }
    var longitude: Double? { get { self[#function] } set { self[#function] = newValue } }
    var locationIsEstimate: Bool { get { flag(#function) } set { self[#function] = newValue } }
    var didAskLocation: Bool { get { flag(#function) } set { self[#function] = newValue } }
    var rememberMenuBarFold: Bool { get { flag(#function, fallback: true) } set { self[#function] = newValue } }
    var savedMenuBarFolded: Bool { get { flag(#function) } set { self[#function] = newValue } }
    var pinnedMenuBarKeys: Set<String> { get { Set(self[#function] ?? []) } set { self[#function] = newValue.sorted() } }
    var pinnedMenuBarLabels: [String: String] { get { self[#function] ?? [:] } set { self[#function] = newValue } }
    var recentMenuBarKeys: [String] { get { self[#function] ?? [] } set { self[#function] = Array(newValue.prefix(32)) } }
    var showAllAudioOutputs: Bool { get { flag(#function) } set { self[#function] = newValue } }
    var lockedInputUID: String? { get { self[#function] } set { self[#function] = newValue } }
    var lockedInputName: String? { get { self[#function] } set { self[#function] = newValue } }
    var hotKeys: [HotKeyAction: HotKeyCombo] { get { let raw = defaults.data(forKey: #function).flatMap {
                try? JSONDecoder().decode([String: HotKeyCombo].self, from: $0) } ?? [:]
            return Dictionary(uniqueKeysWithValues: raw.compactMap { key, combo in
                guard let action = HotKeyAction(rawValue: key), combo.isValid else { return nil }; return (action, combo) }) }
        set { let raw = Dictionary(uniqueKeysWithValues: newValue.map { ($0.key.rawValue, $0.value) })
            if let data = try? JSONEncoder().encode(raw) { self[#function] = data } } }
}
struct PairedDevice: Sendable { var address: String, name: String, kind: DeviceKind, connected: Bool }
struct HardwareSnapshot: Sendable {
    var outputs: [ListedOutput], devices: [PairedDevice], batteries: [String: String]
    var volume: OutputVolumeState?, inputs: [ListedInput], needsBluetoothCatalog = false
    init(outputs: [ListedOutput], devices: [PairedDevice], batteries: [String: String],
         volume: OutputVolumeState? = nil, inputs: [ListedInput] = []) {
        (self.outputs, self.devices, self.batteries, self.volume, self.inputs) = (outputs, devices, batteries, volume, inputs) }
}
private extension DispatchQueue {
    func read<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in async { continuation.resume(returning: body()) } } }
}
final class HardwareReader: @unchecked Sendable {
    private let audioQueue = DispatchQueue(label: "app.hasp.hardware-audio", qos: .userInitiated),
                deviceQueue = DispatchQueue(label: "app.hasp.hardware-devices", qos: .userInitiated)
    private let bluetooth: BluetoothService
    private var batteries: [String: String] = [:], batteryReadAt = Date.distantPast
    private var authorization: (allowed: Bool, expires: ContinuousClock.Instant)?
    init(bluetooth: BluetoothService) { self.bluetooth = bluetooth }
    func read(includeBattery: Bool, includeHiddenAudio: Bool = false) async -> HardwareSnapshot {
        async let audio = audioQueue.read { CoreAudioHAL.snapshot(includeHidden: includeHiddenAudio) }
        async let bt = deviceQueue.read { [self] in readDevices(includeBattery: includeBattery) }
        let ((outputs, inputs, volume), (devices, batteries, needsCatalog)) = await (audio, bt)
        var result = HardwareSnapshot(outputs: outputs, devices: devices, batteries: batteries, volume: volume, inputs: inputs)
        result.needsBluetoothCatalog = needsCatalog; return result }
    private func readDevices(includeBattery: Bool) -> ([PairedDevice], [String: String], Bool) { let now = ContinuousClock.now
        if authorization.map({ now >= $0.expires }) != false {
            authorization = (CBCentralManager.authorization == .allowedAlways, now + .seconds(1)) }
        guard authorization?.allowed == true else { return ([], [:], false) }; var needsCatalog = false
        let devices = bluetooth.pairedDevices { needsCatalog = true }.map {
            PairedDevice(address: $0.address, name: $0.name, kind: $0.kind, connected: $0.connected) }
        if includeBattery && Date().timeIntervalSince(batteryReadAt) >= 10 {
            let connected = devices.filter(\.connected).map { ($0.address, SystemBluetoothCatalog.normalize($0.address)) }
            let levels = BatteryReader.allLevels(addresses: Set(connected.map { $0.1 })); batteries.removeAll()
            for (address, key) in connected { batteries[address] = levels[key]?.subtitle }
            batteryReadAt = Date() }
        return (devices, batteries, needsCatalog) } }
struct AppearanceIntent: Equatable, Sendable { var dark: Bool, fromUser: Bool, rollback: ScheduleMode? = nil }
struct VolumeCommand: Equatable, Sendable { let deviceUID: String; var scalar: Float? = nil, muted: Bool? = nil }
struct SwitchServices: Sendable {
    var appearance: @Sendable (AppearanceIntent) async -> Bool, audio: @Sendable (String) async -> Bool
    var device: @Sendable (String, Bool) async -> Bool, snapshot: @Sendable (Bool) async -> HardwareSnapshot
    var snapshotWithHiddenAudio: (@Sendable (Bool, Bool) async -> HardwareSnapshot)? = nil
    var availableOutputs: @Sendable () async -> [ListedOutput] = { [] }
    var applyVolume: @Sendable (VolumeCommand) async -> Bool = { _ in false }
    var selectInput: @Sendable (String) async -> Bool = { _ in false }
    var audioReadyTimeout: TimeInterval = 8, audioReadyCheckInterval: Duration = .milliseconds(15)
    static func live(bluetooth: BluetoothService) -> Self { let reader = HardwareReader(bluetooth: bluetooth)
        let volumeQueue = DispatchQueue(label: "app.hasp.output-volume", qos: .userInitiated)
        return Self( appearance: { intent in
                guard await AppearanceService.ensureTargetRunning() else { return false }; return await Task.detached {
                    (intent.fromUser || AppearanceService.canReadWithoutPrompt()) && AppearanceService.setDark(intent.dark)
                }.value }, audio: { uid in await Task.detached { AudioOutputService.select(uid: uid) }.value },
            device: { address, connected in await Task.detached {
                connected ? bluetooth.connect(address: address) : bluetooth.disconnect(address: address)
            }.value }, snapshot: { await reader.read(includeBattery: $0) },
            snapshotWithHiddenAudio: { await reader.read(includeBattery: $0, includeHiddenAudio: $1) },
            availableOutputs: { await Task.detached { AudioOutputService.outputs() }.value },
            applyVolume: { command in await volumeQueue.read {
                let volumeOK = command.scalar.map { AudioOutputService.setVolume($0, forUID: command.deviceUID) } ?? true
                let muteOK = command.muted.map { AudioOutputService.setMuted($0, forUID: command.deviceUID) } ?? true
                return volumeOK && muteOK } },
            selectInput: { uid in await Task.detached { AudioInputService.select(uid: uid) }.value },
            audioReadyCheckInterval: .milliseconds(100)) } }
@MainActor final class LatestRequest<Value: Equatable & Sendable> {
    private var revision = 0, desired: (revision: Int, value: Value)?, running = false
    private let operation: @MainActor (Value) async -> Bool, completion: @MainActor (Value, Bool) -> Void
    init(operation: @escaping @MainActor (Value) async -> Bool, completion: @escaping @MainActor (Value, Bool) -> Void) {
        (self.operation, self.completion) = (operation, completion) }
    func submit(_ value: Value) {
        revision += 1; desired = (revision, value)
        guard !running else { return }
        running = true
        Task { [self] in defer { running = false }
            while let request = desired { let ok = await operation(request.value)
                guard request.revision == revision || (ok && desired?.value == request.value) else { continue }
                let value = desired?.value ?? request.value; desired = nil
                completion(value, ok) } } }
}
enum StableRows {
    static func ordered<Item: Identifiable>(_ next: [Item], previous: [Item], preserve: Bool) -> [Item] where Item.ID: Hashable {
        guard preserve else { return next }
        let index = Dictionary(uniqueKeysWithValues: next.map { ($0.id, $0) }), oldIDs = Set(previous.map(\.id))
        return previous.compactMap { index[$0.id] } + next.filter { !oldIDs.contains($0.id) } }
}
@MainActor final class StateObservation {
    private let read: () -> Void, didChange: () -> Void
    private var active = true
    init(read: @escaping () -> Void, didChange: @escaping () -> Void) { (self.read, self.didChange) = (read, didChange); arm() }
    func stop() { active = false }
    private func arm() { withObservationTracking(read) { [weak self] in Task { @MainActor [weak self] in
            guard let self, self.active else { return }; arm()
            didChange() } } }
}
enum SwitchTrace {
    static let signposter = OSSignposter(subsystem: "app.hasp.menu", category: "SwitchPerformance")
    static func intent(_ kind: String) { signposter.emitEvent("SwitchIntent", "kind=\(kind, privacy: .public)") }
    static func applied(_ kind: String) { signposter.emitEvent("SwitchStateApplied", "kind=\(kind, privacy: .public)") }
    @MainActor static func operation<T>(_ kind: String, _ body: @MainActor () async -> T) async -> T {
        let start = DispatchTime.now().uptimeNanoseconds
        let state = signposter.beginInterval("SwitchBackend", id: signposter.makeSignpostID(), "kind=\(kind, privacy: .public)")
        defer { signposter.endInterval("SwitchBackend", state); duration(kind, since: start) }
        return await body() }
    static func duration(_ kind: String, since start: UInt64) {
        let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
        signposter.emitEvent("SwitchDuration", "kind=\(kind, privacy: .public) ms=\(ms, privacy: .public)")
        guard let index = CommandLine.arguments.firstIndex(of: "--latency-log"),
              CommandLine.arguments.indices.contains(index + 1) else { return }
        let path = CommandLine.arguments[index + 1]; latencyQueue.async {
            guard let data = try? JSONSerialization.data(withJSONObject: ["kind": kind, "ms": ms, "at": Date().timeIntervalSince1970]),
                  let handle = FileHandle(forWritingAtPath: path) else { return }
            defer { try? handle.close() }; guard (try? handle.seekToEnd()) != nil else { return }
            try? handle.write(contentsOf: data + Data([10])) } }
    private static let latencyQueue = DispatchQueue(label: "app.hasp.latency-log", qos: .utility)
}
enum DiagnosticJSON {
    static func encode(_ build: () -> [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: build(), options: [.prettyPrinted, .sortedKeys]))
            ?? Data(#"{"failure":"Diagnostic encoding failed"}"#.utf8) }
    static func decode(_ data: Data) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? ["failure": "Diagnostic decoding failed"] }
}
