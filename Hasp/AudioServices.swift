import AudioToolbox
import CoreAudio
import Foundation
import Synchronization
struct ListedInput: Identifiable, Equatable, Sendable {
    var uid: String, name: String, transport: UInt32, isCurrent: Bool; var id: String { uid }
}
struct ListedOutput: Equatable, Sendable { var uid: String, name: String, transport: UInt32, isCurrent: Bool }
struct OutputVolumeState: Equatable, Sendable { var deviceUID: String, volume: Float, muted: Bool, canAdjustVolume: Bool, canMute: Bool }
enum AudioOutputService {
    static func outputs(includeHidden: Bool = false) -> [ListedOutput] {
        CoreAudioHAL.inventory(includeHidden: includeHidden, directions: [.output]).outputs }
    static func select(uid: String) -> Bool { CoreAudioHAL.select(uid: uid, direction: .output) }
    static func volumeState() -> OutputVolumeState? { volumeState(for: currentOutputID()) }
    fileprivate static func volumeState(for device: AudioDeviceID, knownUID: String? = nil) -> OutputVolumeState? {
        guard device != 0 else { return nil }; let uid = knownUID ?? CoreAudioHAL.metadata(device).uid
        guard !uid.isEmpty else { return nil }; let (volume, muted, controls) = readLevels(device)
        guard volume != nil || muted != nil || controls.canAdjustVolume || controls.canMute else { return nil }
        return .init(deviceUID: uid, volume: volume ?? 0, muted: muted ?? false,
                     canAdjustVolume: controls.canAdjustVolume, canMute: controls.canMute) }
    static func setVolume(_ scalar: Float, forUID uid: String) -> Bool {
        guard let device = currentOutput(matching: uid) else { return false }
        return write(device, properties: volumeProperties, value: max(0, min(1, scalar))) }
    static func setMuted(_ muted: Bool, forUID uid: String) -> Bool {
        guard let device = currentOutput(matching: uid) else { return false }
        return write(device, properties: muteProperties, value: muted ? UInt32(1) : UInt32(0)) }
    private static func currentOutput(matching uid: String) -> AudioDeviceID? { let device = currentOutputID()
        guard device != 0, CoreAudioHAL.uid(device) == uid, currentOutputID() == device else { return nil }; return device }
    static func volumeDescription() -> String? { let device = currentOutputID(); guard device != 0 else { return nil }
        let (volume, muted, _) = readLevels(device); if muted == true { return "已静音" }
        if let volume { return "音量 \(Int((volume * 100).rounded()))%" }
        let name = CoreAudioHAL.name(device); return name.isEmpty ? nil : name }
    /// `onVolumeChanged` replaces `onChange` for events that only concern volume or mute.
    /// It follows `onChange` because Swift 6 matches trailing closures from the front.
    static func startWatching(onDevicesChanged: @escaping @MainActor @Sendable () -> Void = {},
                              _ onChange: @escaping @MainActor @Sendable () -> Void,
                              onVolumeChanged: (@MainActor @Sendable () -> Void)? = nil) {
        watch.queue.async { watch.callbacks.append((onChange, onDevicesChanged, onVolumeChanged)); watch.rebind() } }
    static func stopWatching(completion: @escaping @MainActor @Sendable () -> Void) { watch.queue.async { watch.stop()
            DispatchQueue.main.async { completion() } } }
    private static func currentOutputID() -> AudioDeviceID { CoreAudioHAL.current(.output) }
    private static let volumeProperties = [CoreAudioHAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        scope: kAudioDevicePropertyScopeOutput)] + channelAddresses(kAudioDevicePropertyVolumeScalar)
    private static let muteProperties = channelAddresses(kAudioDevicePropertyMute)
    private static func readLevels(_ device: AudioDeviceID) -> (volume: Float?, muted: Bool?, controls: CoreAudioHAL.VolumeControls) {
        func levels(_ volumes: [Float], _ mutes: [UInt32]) -> (Float?, Bool?) {
            (volumes.isEmpty ? nil : max(0, min(1, volumes.reduce(0, +) / Float(volumes.count))),
             mutes.isEmpty ? nil : mutes.allSatisfy { $0 != 0 }) }
        let (cached, generation) = CoreAudioHAL.cachedControls(device)
        if let cached {
            let volumes = cached.volume.compactMap { CoreAudioHAL.get(device, $0, initial: Float(0)) }
            let mutes = cached.mute.compactMap { CoreAudioHAL.get(device, $0, initial: UInt32(0)) }
            // A control that stopped answering means the cached layout is out of date.
            if volumes.count == cached.volume.count, mutes.count == cached.mute.count {
                let (volume, muted) = levels(volumes, mutes); return (volume, muted, cached) } }
        let volumes = resolve(device, volumeProperties, initial: Float(0)), mutes = resolve(device, muteProperties, initial: UInt32(0))
        let controls = CoreAudioHAL.VolumeControls(
            canAdjustVolume: volumeProperties.contains { CoreAudioHAL.isSettable(device, $0) },
            canMute: muteProperties.contains { CoreAudioHAL.isSettable(device, $0) },
            volume: volumes.map { $0.property }, mute: mutes.map { $0.property })
        // An unreadable volume may only mean that the device is still starting, so never remember it.
        CoreAudioHAL.store(volumes.isEmpty ? nil : controls, for: device, generation: generation)
        let (volume, muted) = levels(volumes.map { $0.value }, mutes.map { $0.value }); return (volume, muted, controls) }
    // Try main controls in priority order, then fall back to the two channels.
    private static func resolve<T: BitwiseCopyable>(_ device: AudioDeviceID, _ properties: [AudioObjectPropertyAddress],
        initial: T) -> [(property: AudioObjectPropertyAddress, value: T)] {
        for property in properties.dropLast(2) {
            if let value = CoreAudioHAL.get(device, property, initial: initial) { return [(property, value)] } }
        return properties.suffix(2).compactMap { property in
            CoreAudioHAL.get(device, property, initial: initial).map { (property, $0) } } }
    private static func write<T: BitwiseCopyable>(_ device: AudioDeviceID, properties: [AudioObjectPropertyAddress], value: T) -> Bool {
        func set(_ property: AudioObjectPropertyAddress) -> Bool {
            CoreAudioHAL.isSettable(device, property) && CoreAudioHAL.set(device, property, value: value) }
        if properties.dropLast(2).contains(where: set) { return true }; var updated = false
        for property in properties.suffix(2) where set(property) { updated = true }
        return updated }
    private static func channelAddresses(_ selector: AudioObjectPropertySelector) -> [AudioObjectPropertyAddress] {
        [0, 1, 2].map { CoreAudioHAL.address(selector, scope: kAudioDevicePropertyScopeOutput, element: $0) } }
    static func isVolumeOnly(_ selectors: some Collection<AudioObjectPropertySelector>) -> Bool {
        !selectors.isEmpty && selectors.allSatisfy { $0 == kAudioHardwareServiceDeviceProperty_VirtualMainVolume ||
            $0 == kAudioDevicePropertyVolumeScalar || $0 == kAudioDevicePropertyMute } }
    private static let watch = WatchBox()
    /// The serial worker owns the HAL registrations and callback list.
    private final class WatchBox: @unchecked Sendable {
        private struct Registration: Equatable { var object: AudioObjectID, address: AudioObjectPropertyAddress
            static func == (lhs: Self, rhs: Self) -> Bool { lhs.object == rhs.object && lhs.address.mSelector == rhs.address.mSelector &&
                    lhs.address.mScope == rhs.address.mScope && lhs.address.mElement == rhs.address.mElement } }
        let queue = DispatchQueue(label: "app.hasp.audio-listeners", qos: .userInitiated)
        var callbacks: [(change: @MainActor @Sendable () -> Void, devicesChanged: @MainActor @Sendable () -> Void,
                         volumeChanged: (@MainActor @Sendable () -> Void)?)] = []
        private var registered: [Registration] = [], listener: AudioObjectPropertyListenerBlock?, generation = 0
        func rebind() {
            if listener == nil { let generation = generation; listener = { [weak self] count, addresses in
                    guard let self, self.generation == generation else { return }
                    let properties = UnsafeBufferPointer(start: addresses, count: Int(count))
                    let devicesChanged = properties.contains { $0.mSelector == kAudioHardwarePropertyDevices }
                    let volumeOnly = AudioOutputService.isVolumeOnly(properties.map(\.mSelector))
                    // Route changes can also alter a headset's streams, so only pure volume events keep the cache.
                    if !volumeOnly { CoreAudioHAL.invalidateCache() }
                    if devicesChanged || properties.contains(where: { $0.mSelector == kAudioHardwarePropertyDefaultOutputDevice }) {
                        self.rebind() }
                    let callbacks = self.callbacks
                    DispatchQueue.main.async {
                        for callback in callbacks {
                            if volumeOnly, let volumeChanged = callback.volumeChanged { volumeChanged(); continue }
                            if devicesChanged { callback.devicesChanged() }
                            callback.change() } } } }
            guard let listener else { return }
            let system = AudioObjectID(kAudioObjectSystemObject); let target = currentOutputID()
            var desired = [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice,
                           kAudioHardwarePropertyDefaultInputDevice].map { Registration(object: system, address: CoreAudioHAL.address($0)) }
            if target != 0 { desired += (volumeProperties + muteProperties).map { Registration(object: target, address: $0) } }
            removeRegistrations(keeping: desired, listener: listener)
            for registration in desired where !registered.contains(registration) { var property = registration.address
                if AudioObjectAddPropertyListenerBlock(registration.object, &property, queue, listener) == noErr {
                    registered.append(registration) } } }
        func stop() { generation += 1; callbacks.removeAll()
            if let listener { removeRegistrations(keeping: [], listener: listener) }
            listener = nil }
        private func removeRegistrations(keeping desired: [Registration], listener: @escaping AudioObjectPropertyListenerBlock) {
            let queue = queue
            registered.removeAll { registration in
                guard !desired.contains(registration) else { return false }
                var property = registration.address; AudioObjectRemovePropertyListenerBlock(registration.object, &property, queue, listener)
                return true } } }
}
/// Reads HAL metadata without ever opening an audio stream or requesting recording access.
enum AudioInputService {
    static func inputs(includeHidden: Bool = false) -> [ListedInput] {
        CoreAudioHAL.inventory(includeHidden: includeHidden, directions: [.input]).inputs }
    static func select(uid: String) -> Bool { CoreAudioHAL.select(uid: uid, direction: .input) }
}
enum CoreAudioHAL {
    enum Direction {
        case input, output
        var scope: AudioObjectPropertyScope { self == .input ? kAudioDevicePropertyScopeInput : kAudioDevicePropertyScopeOutput }
        var defaultSelector: AudioObjectPropertySelector {
            self == .input ? kAudioHardwarePropertyDefaultInputDevice : kAudioHardwarePropertyDefaultOutputDevice } }
    private static let system = AudioObjectID(kAudioObjectSystemObject)
    struct DeviceMetadata: Sendable { var transport: UInt32, hasOutput: Bool, hasInput: Bool, uid: String, name: String }
    /// The addresses that answered: one main control, or up to two channels.
    struct VolumeControls: Sendable { var canAdjustVolume: Bool, canMute: Bool, volume: [AudioObjectPropertyAddress], mute: [AudioObjectPropertyAddress] }
    private struct Cache {
        var devices: [AudioDeviceID] = [], metadata: [AudioDeviceID: DeviceMetadata] = [:], controls: [AudioDeviceID: VolumeControls] = [:]
        var generation: UInt64 = 0, expires = ContinuousClock.now
        mutating func clear() { metadata.removeAll(); controls.removeAll(); generation &+= 1; expires = .now + .seconds(30) }
        /// Renames and stream changes send no device-list event, so entries also age out.
        mutating func validate() { if ContinuousClock.now >= expires { clear() } } }
    private static let cache = Mutex(Cache())
    static func invalidateCache() { cache.withLock { $0.clear() } }
    static func metadata(_ device: AudioDeviceID) -> DeviceMetadata {
        let (cached, generation) = cache.withLock { cache in cache.validate(); return (cache.metadata[device], cache.generation) }
        if let cached { return cached }
        let transport = get(device, address(kAudioDevicePropertyTransportType), initial: UInt32(0))
        let result = DeviceMetadata(transport: transport ?? 0, hasOutput: hasStreams(device, .output), hasInput: hasStreams(device, .input),
                                    uid: uid(device), name: name(device))
        // A device that is still starting reports partial data. Read it again next time.
        if transport != nil, result.hasOutput || result.hasInput, !result.uid.isEmpty, !result.name.isEmpty {
            cache.withLock { if $0.generation == generation { $0.metadata[device] = result } } }
        return result }
    static func cachedControls(_ device: AudioDeviceID) -> (controls: VolumeControls?, generation: UInt64) {
        cache.withLock { cache in cache.validate(); return (cache.controls[device], cache.generation) } }
    /// Results read before an invalidation belong to an older generation and are dropped.
    static func store(_ controls: VolumeControls?, for device: AudioDeviceID, generation: UInt64) {
        cache.withLock { if $0.generation == generation { $0.controls[device] = controls } } }
    static func snapshot(includeHidden: Bool) -> (outputs: [ListedOutput], inputs: [ListedInput], volume: OutputVolumeState?) {
        let scan = inventory(includeHidden: includeHidden, directions: [.input, .output])
        let volume = AudioOutputService.volumeState(for: scan.currentOutput, knownUID: scan.outputs.first(where: \.isCurrent)?.uid)
        return (scan.outputs, scan.inputs, volume) }
    static func inventory(includeHidden: Bool, directions: Set<Direction>) -> (outputs: [ListedOutput], inputs: [ListedInput], currentOutput: AudioDeviceID) {
        let input = directions.contains(.input) ? current(.input) : 0; let output = directions.contains(.output) ? current(.output) : 0
        var outputs: [ListedOutput] = [], inputs: [ListedInput] = []
        for device in devices() { let info = metadata(device), transport = info.transport
            if !includeHidden && [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate].contains(transport) { continue }
            let outputAllowed = includeHidden || ![kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI].contains(transport)
            let hasOutput = directions.contains(.output) && outputAllowed && info.hasOutput
            let hasInput = directions.contains(.input) && info.hasInput; guard hasInput || hasOutput else { continue }
            let uid = info.uid, name = info.name; guard !uid.isEmpty, !name.isEmpty else { continue }
            if hasOutput { outputs.append(.init(uid: uid, name: name, transport: transport, isCurrent: device == output)) }
            if hasInput { inputs.append(.init(uid: uid, name: name, transport: transport, isCurrent: device == input)) } }
        return (outputs, inputs, output) }
    static func current(_ direction: Direction) -> AudioDeviceID { get(system, address(direction.defaultSelector), initial: AudioDeviceID(0)) ?? 0 }
    static func select(uid: String, direction: Direction) -> Bool {
        guard let device = devices().first(where: { hasStreams($0, direction) && Self.uid($0) == uid }) else { return false }
        return set(system, address(direction.defaultSelector), value: device) && current(direction) == device }
    private static func devices() -> [AudioDeviceID] { var property = address(kAudioHardwarePropertyDevices); var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &property, 0, nil, &size) == noErr, Int(size) >= MemoryLayout<AudioDeviceID>.stride else { return [] }
        let stride = MemoryLayout<AudioDeviceID>.stride; var ids = [AudioDeviceID](repeating: 0, count: Int(size) / stride)
        let result = ids.withUnsafeMutableBytes { AudioObjectGetPropertyData(system, &property, 0, nil, &size, $0.baseAddress!) }
        guard result == noErr else { return [] }; let listed = Array(ids.prefix(Int(size) / stride))
        cache.withLock { if $0.devices != listed { $0.devices = listed; $0.clear() } }
        return listed }
    private static func hasStreams(_ device: AudioDeviceID, _ direction: Direction) -> Bool {
        var property = address(kAudioDevicePropertyStreams, scope: direction.scope); var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &property, 0, nil, &size) == noErr && size > 0 }
    static func uid(_ device: AudioDeviceID) -> String { string(device, kAudioDevicePropertyDeviceUID) }
    static func name(_ device: AudioDeviceID) -> String { string(device, kAudioDevicePropertyDeviceNameCFString) }
    private static func string(_ device: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String { var value: Unmanaged<CFString>?
        var property = address(selector); var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &property, 0, nil, &size, &value) == noErr else { return "" }
        return value.map { $0.takeRetainedValue() as String } ?? "" }
    static func get<T: BitwiseCopyable>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, initial: T) -> T? {
        var address = address, value = initial; var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil }
    static func isSettable(_ device: AudioDeviceID, _ address: AudioObjectPropertyAddress) -> Bool { var property = address
        var settable = DarwinBoolean(false); return AudioObjectIsPropertySettable(device, &property, &settable) == noErr && settable.boolValue }
    static func set<T: BitwiseCopyable>(_ object: AudioObjectID, _ address: AudioObjectPropertyAddress, value: T) -> Bool {
        var address = address, value = value
        return AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr }
    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                        element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element) }
}
enum AudioOutputInventory {
    static func addressKey(_ address: String) -> String { SystemBluetoothCatalog.normalize(address) }
    /// Route by the address embedded in the UID, since paired headphones may share a name.
    static func bluetoothAddress(_ output: ListedOutput) -> String? {
        guard output.transport == kAudioDeviceTransportTypeBluetooth ||
                output.transport == kAudioDeviceTransportTypeBluetoothLE else { return nil }
        var uid = output.uid; return uid.withUTF8(firstAddress) }
    /// Finds the first run of exactly 12 hex digits, or six 2-digit groups separated by ":" or "-". ASCII hex digits may not touch either end.
    private static func firstAddress(_ bytes: UnsafeBufferPointer<UInt8>) -> String? {
        func isHex(_ index: Int) -> Bool { index < bytes.count && SystemBluetoothCatalog.hexDigit(bytes[index]) != nil }
        func isPair(_ index: Int) -> Bool { isHex(index) && isHex(index + 1) && !isHex(index + 2) }
        var start = 0
        while start + 12 <= bytes.count {
            guard isHex(start) else { start += 1; continue }
            var end = start + 1; while isHex(end) { end += 1 }
            let grouped = end - start == 2 && start + 17 <= bytes.count && (1...5).allSatisfy { group in
                let next = start + group * 3
                return (bytes[next - 1] == UInt8(ascii: ":") || bytes[next - 1] == UInt8(ascii: "-")) && isPair(next) }
            if grouped || end - start == 12 {
                return String(unsafeUninitializedCapacity: 12) { key in
                    var count = 0, index = start
                    while count < 12 { if let digit = SystemBluetoothCatalog.hexDigit(bytes[index]) { key[count] = digit; count += 1 }; index += 1 }
                    return count } }
            start = end }
        return nil }
    static func endpoint(for address: String, in outputs: [ListedOutput]) -> ListedOutput? { let key = addressKey(address)
        let matches = outputs.filter { bluetoothAddress($0) == key }; return matches.first(where: \.isCurrent) ?? matches.first }
    static func items(_ snapshot: HardwareSnapshot) -> [OutputItem] { var result: [OutputItem] = []; var usedAddresses = Set<String>()
        var endpoints: [String: [ListedOutput]] = [:]
        for output in snapshot.outputs { if let address = bluetoothAddress(output) { endpoints[address, default: []].append(output) } }
        for device in snapshot.devices { let key = addressKey(device.address); let candidates = endpoints[key] ?? []
            let output = candidates.first(where: \.isCurrent) ?? candidates.first
            guard device.kind == .headphone || output != nil, usedAddresses.insert(key).inserted else { continue }
            let connected = device.connected || output != nil
            result.append(OutputItem(id: "bluetooth:\(key)", name: device.name, kind: .bluetooth,
                isCurrent: output?.isCurrent ?? false, pending: false, battery: connected ? snapshot.batteries[device.address] : nil,
                bluetoothAddress: device.address, audioUID: output?.uid, connected: connected)) }
        var usedUIDs = Set<String>()
        for output in snapshot.outputs {
            if let address = bluetoothAddress(output), usedAddresses.contains(address) { continue }
            guard usedUIDs.insert(output.uid).inserted else { continue }
            result.append(OutputItem(id: output.uid, name: output.name,
                kind: OutputKind.classify(name: output.name, transport: output.transport),
                isCurrent: output.isCurrent, pending: false, audioUID: output.uid)) }
        return result }
}
