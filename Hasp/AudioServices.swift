import AudioToolbox
import CoreAudio
import Foundation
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
        guard device != 0 else { return nil }; let uid = knownUID ?? CoreAudioHAL.uid(device)
        guard !uid.isEmpty else { return nil }; let volumeRead = readVolume(device)
        let muteRead = readMuted(device); let canAdjust = volumeProperties.contains { CoreAudioHAL.isSettable(device, $0) }
        let canMute = muteProperties.contains { CoreAudioHAL.isSettable(device, $0) }
        guard volumeRead != nil || muteRead != nil || canAdjust || canMute else { return nil }
        return .init(deviceUID: uid, volume: volumeRead ?? 0, muted: muteRead ?? false, canAdjustVolume: canAdjust, canMute: canMute) }
    static func setVolume(_ scalar: Float, forUID uid: String) -> Bool {
        guard let device = currentOutput(matching: uid) else { return false }
        return write(device, properties: volumeProperties, value: max(0, min(1, scalar))) }
    static func setMuted(_ muted: Bool, forUID uid: String) -> Bool {
        guard let device = currentOutput(matching: uid) else { return false }
        return write(device, properties: muteProperties, value: muted ? UInt32(1) : UInt32(0)) }
    private static func currentOutput(matching uid: String) -> AudioDeviceID? { let device = currentOutputID()
        guard device != 0, CoreAudioHAL.uid(device) == uid, currentOutputID() == device else { return nil }; return device }
    static func volumeDescription() -> String? { let device = currentOutputID(); guard device != 0 else { return nil }
        if readMuted(device) == true { return "已静音" }
        if let volume = readVolume(device) { return "音量 \(Int((max(0, min(1, volume)) * 100).rounded()))%" }
        let name = CoreAudioHAL.name(device); return name.isEmpty ? nil : name }
    static func startWatching(onDevicesChanged: @escaping @MainActor @Sendable () -> Void = {},
                              _ onChange: @escaping @MainActor @Sendable () -> Void) {
        watch.queue.async { watch.callbacks.append((onChange, onDevicesChanged)); watch.rebind() } }
    static func stopWatching(completion: @escaping @MainActor @Sendable () -> Void) { watch.queue.async { watch.stop()
            DispatchQueue.main.async { completion() } } }
    private static func currentOutputID() -> AudioDeviceID { CoreAudioHAL.current(.output) }
    private static let volumeProperties = [CoreAudioHAL.address(kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        scope: kAudioDevicePropertyScopeOutput)] + channelAddresses(kAudioDevicePropertyVolumeScalar)
    private static let muteProperties = channelAddresses(kAudioDevicePropertyMute)
    private static func readVolume(_ device: AudioDeviceID) -> Float? {
        read(device, properties: volumeProperties, initial: Float(0)) { $0.reduce(0, +) / Float($0.count) }.map { max(0, min(1, $0)) } }
    private static func readMuted(_ device: AudioDeviceID) -> Bool? {
        read(device, properties: muteProperties, initial: UInt32(0)) { $0.allSatisfy { $0 != 0 } ? 1 : 0 }.map { $0 != 0 } }
    // Try main controls in priority order, then fall back to the two channels.
    private static func read<T: BitwiseCopyable>(_ device: AudioDeviceID, properties: [AudioObjectPropertyAddress],
        initial: T, combine: ([T]) -> T) -> T? {
        for property in properties.dropLast(2) { if let value = CoreAudioHAL.get(device, property, initial: initial) { return value } }
        let channels = properties.suffix(2).compactMap { CoreAudioHAL.get(device, $0, initial: initial) }
        return channels.isEmpty ? nil : combine(channels) }
    private static func write<T: BitwiseCopyable>(_ device: AudioDeviceID, properties: [AudioObjectPropertyAddress], value: T) -> Bool {
        func set(_ property: AudioObjectPropertyAddress) -> Bool {
            CoreAudioHAL.isSettable(device, property) && CoreAudioHAL.set(device, property, value: value) }
        if properties.dropLast(2).contains(where: set) { return true }; var updated = false
        for property in properties.suffix(2) where set(property) { updated = true }
        return updated }
    private static func channelAddresses(_ selector: AudioObjectPropertySelector) -> [AudioObjectPropertyAddress] {
        [0, 1, 2].map { CoreAudioHAL.address(selector, scope: kAudioDevicePropertyScopeOutput, element: $0) } }
    private static let watch = WatchBox()
    /// The serial worker owns the HAL registrations and callback list.
    private final class WatchBox: @unchecked Sendable {
        private struct Registration: Equatable { var object: AudioObjectID, address: AudioObjectPropertyAddress
            static func == (lhs: Self, rhs: Self) -> Bool { lhs.object == rhs.object && lhs.address.mSelector == rhs.address.mSelector &&
                    lhs.address.mScope == rhs.address.mScope && lhs.address.mElement == rhs.address.mElement } }
        let queue = DispatchQueue(label: "app.hasp.audio-listeners", qos: .userInitiated)
        var callbacks: [(change: @MainActor @Sendable () -> Void, devicesChanged: @MainActor @Sendable () -> Void)] = []
        private var registered: [Registration] = [], listener: AudioObjectPropertyListenerBlock?, generation = 0
        func rebind() {
            if listener == nil { let generation = generation; listener = { [weak self] count, addresses in
                    guard let self, self.generation == generation else { return }
                    let properties = UnsafeBufferPointer(start: addresses, count: Int(count))
                    let devicesChanged = properties.contains { $0.mSelector == kAudioHardwarePropertyDevices }
                    if devicesChanged || properties.contains(where: { $0.mSelector == kAudioHardwarePropertyDefaultOutputDevice }) {
                        self.rebind() }
                    let callbacks = self.callbacks
                    DispatchQueue.main.async {
                        for callback in callbacks {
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
    static func snapshot(includeHidden: Bool) -> (outputs: [ListedOutput], inputs: [ListedInput], volume: OutputVolumeState?) {
        let scan = inventory(includeHidden: includeHidden, directions: [.input, .output])
        let volume = AudioOutputService.volumeState(for: scan.currentOutput, knownUID: scan.outputs.first(where: \.isCurrent)?.uid)
        return (scan.outputs, scan.inputs, volume) }
    static func inventory(includeHidden: Bool, directions: Set<Direction>) -> (outputs: [ListedOutput], inputs: [ListedInput], currentOutput: AudioDeviceID) {
        let input = directions.contains(.input) ? current(.input) : 0; let output = directions.contains(.output) ? current(.output) : 0
        var outputs: [ListedOutput] = [], inputs: [ListedInput] = []
        for device in devices() { let transport = get(device, address(kAudioDevicePropertyTransportType), initial: UInt32(0)) ?? 0
            if !includeHidden && [kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate].contains(transport) { continue }
            let outputAllowed = includeHidden || ![kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI].contains(transport)
            let hasOutput = directions.contains(.output) && outputAllowed && hasStreams(device, .output)
            let hasInput = directions.contains(.input) && hasStreams(device, .input); guard hasInput || hasOutput else { continue }
            let uid = uid(device), name = name(device); guard !uid.isEmpty, !name.isEmpty else { continue }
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
        return result == noErr ? Array(ids.prefix(Int(size) / stride)) : [] }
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
    private static let addressPattern = try! NSRegularExpression(
        pattern: #"(?i)(?<![0-9a-f])(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}(?![0-9a-f])|(?<![0-9a-f])[0-9a-f]{12}(?![0-9a-f])"#)
    static func addressKey(_ address: String) -> String { SystemBluetoothCatalog.normalize(address) }
    /// Route by the address embedded in the UID, since paired headphones may share a name.
    static func bluetoothAddress(_ output: ListedOutput) -> String? {
        guard output.transport == kAudioDeviceTransportTypeBluetooth ||
                output.transport == kAudioDeviceTransportTypeBluetoothLE else { return nil }
        let uid = output.uid as NSString
        guard let match = addressPattern.firstMatch(in: output.uid, range: NSRange(location: 0, length: uid.length)) else { return nil }
        return addressKey(uid.substring(with: match.range)) }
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
