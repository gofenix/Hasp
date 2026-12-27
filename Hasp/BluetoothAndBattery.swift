import CoreBluetooth
import Foundation
import IOBluetooth
import IOKit
@_silgen_name("IOBluetoothPreferenceGetControllerPowerState")
private func IOBluetoothPreferenceGetControllerPowerState() -> Int32
@_silgen_name("IOBluetoothPreferenceSetControllerPowerState")
private func IOBluetoothPreferenceSetControllerPowerState(_ state: Int32)
// Notification registrations are main-actor state. Hardware reads and commands run independently.
final class BluetoothService: NSObject, @unchecked Sendable {
    @MainActor var onDevicesChanged: (@MainActor @Sendable () -> Void)?
    @MainActor private var connectNotification: IOBluetoothUserNotification?
    @MainActor private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    private let pageTimeout: BluetoothHCIPageTimeout = 24_000
    @MainActor func start() { precondition(Thread.isMainThread)
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self, selector: #selector(deviceConnectionChanged(_:device:))) }
    @MainActor func watchDevices(addresses: [String]) { precondition(Thread.isMainThread)
        // Skip native lookups for addresses with existing registrations.
        for address in addresses where disconnectNotifications[address] == nil {
            guard let device = IOBluetoothDevice(addressString: address), let key = device.addressString,
                  disconnectNotifications[key] == nil else { continue }
            disconnectNotifications[key] = device.register(
                forDisconnectNotification: self, selector: #selector(deviceConnectionChanged(_:device:))) } }
    func isPoweredOn() -> Bool {
        IOBluetoothPreferenceGetControllerPowerState() == 1 || IOBluetoothHostController.default()?.powerState == kBluetoothHCIPowerStateON }
    func ensurePowered() -> Bool {
        if isPoweredOn() { return true }
        IOBluetoothPreferenceSetControllerPowerState(1); let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if isPoweredOn() { return true }
            Thread.sleep(forTimeInterval: 0.015) }
        return isPoweredOn() }
    func pairedDevices(onFallback: () -> Void = {}) -> [PairedDevice] { scan(includeBattery: false, onFallback: onFallback).devices }
    /// Batteries are keyed by normalized address. A single registry pass also supplies any missing HID kinds.
    func scan(includeBattery: Bool, onFallback: () -> Void = {}) -> (devices: [PairedDevice], batteries: [String: BatteryReader.Levels]) {
        let native = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []
        let found = native.compactMap { device -> (address: String, key: String, name: String, kind: DeviceKind?, connected: Bool)? in
            guard let address = device.addressString, !address.isEmpty else { return nil }
            let name = device.name ?? device.nameOrAddress ?? ""
            return (address, SystemBluetoothCatalog.normalize(address), name,
                    DeviceClassifier.classify(name: name, classOfDevice: device.classOfDevice), device.isConnected()) }
        let connected = includeBattery ? Set(found.filter { $0.connected }.map { $0.key }) : []
        var hidKinds: [String: DeviceKind] = [:], batteries: [String: BatteryReader.Levels] = [:]
        if found.contains(where: { $0.kind == nil }) {
            (hidKinds, batteries) = BluetoothRegistry.hidKindsAndBatteries(batteryAddresses: connected)
        } else if includeBattery { batteries = BatteryReader.allLevels(addresses: connected) }
        var unknown = Set<String>(); let catalog = SystemBluetoothCatalog.kindsByAddress()
        let devices = found.map { device in
            var kind = device.kind ?? hidKinds[device.key]
            if kind == nil { unknown.insert(device.key); kind = catalog[device.key] }
            return PairedDevice(address: device.address, name: device.name.isEmpty ? "蓝牙设备" : device.name,
                                kind: kind ?? .other, connected: device.connected) }
        if !unknown.isEmpty, SystemBluetoothCatalog.refresh(addresses: unknown, onUpdate: { [weak self] in
            self?.onDevicesChanged?() }) { onFallback() }
        return (devices, batteries) }
    func connect(address: String) -> Bool {
        guard ensurePowered(), let device = IOBluetoothDevice(addressString: address) else { return false }
        if device.isConnected() { return true }
        _ = device.openConnection(nil, withPageTimeout: pageTimeout, authenticationRequired: false); return device.isConnected() }
    func disconnect(address: String) -> Bool {
        guard let device = IOBluetoothDevice(addressString: address) else { return false }
        if !device.isConnected() { return true }
        _ = device.closeConnection(); return !device.isConnected() }
    @objc private func deviceConnectionChanged(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        DispatchQueue.main.async { [weak self] in self?.onDevicesChanged?() } }
}
enum DeviceKind: String, Sendable {
    case headphone, keyboard, mouse, trackpad, other
    var symbolName: String { switch self {
        case .headphone: "headphones"; case .keyboard: "keyboard"; case .mouse: "computermouse"
        case .trackpad: "rectangle.and.hand.point.up.left"
        case .other: "antenna.radiowaves.left.and.right" } }
}
enum DeviceClassifier {
    private static let posixLocale = Locale(identifier: "en_US_POSIX")
    private static func fold(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return text.lowercased() }
        return text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: posixLocale) }
    static func classify(name: String, classOfDevice: UInt32) -> DeviceKind? {
        let major = (classOfDevice & 0x1F00) >> 8, minor = (classOfDevice & 0xFC) >> 2
        let folded = fold(name)
        switch major {
        case 0x04: return [0x01, 0x02, 0x06].contains(minor) ? .headphone : nil
        case 0x05:
            let group = minor & 0x30; if group == 0x10 { return .keyboard }
            guard group == 0x20 || group == 0x30 else { return nil }
            if containsTrackpad(folded) { return .trackpad }; return group == 0x20 || containsMouse(folded) ? .mouse : .keyboard
        case 0, 0x1F, 0x07:
            if containsHeadphone(folded) { return .headphone }; if containsTrackpad(folded) { return .trackpad }
            if containsKeyboard(folded) { return .keyboard }; return containsMouse(folded) ? .mouse : nil
        default: return nil } }
    static func classify(systemMinorType: String) -> DeviceKind? {
        switch fold(systemMinorType) {
        case "mouse": .mouse; case "keyboard": .keyboard; case "trackpad", "magic trackpad": .trackpad
        case "headphones", "headset": .headphone; default: nil } }
    private static func containsTrackpad(_ name: String) -> Bool { name.contains("trackpad") || name.contains("触控板") }
    private static func containsMouse(_ name: String) -> Bool { name.contains("mouse") || name.contains("鼠标") }
    private static func containsKeyboard(_ name: String) -> Bool { name.contains("keyboard") || name.contains("键盘") }
    private static func containsHeadphone(_ name: String) -> Bool {
        ["airpod", "beats", "headphone", "headset", "earbud", "buds", "耳机"].contains { name.contains($0) } }
}
enum SystemBluetoothCatalog {
    static let cacheKey = "hasp.bluetoothCatalogCache.v1"
    private static let cacheLifetime: TimeInterval = 24 * 60 * 60
    private static let cache: BackgroundBluetoothCatalog = {
        let saved = restoredCache()
        return BackgroundBluetoothCatalog(lifetime: 300, loader: load, initialSnapshot: saved?.kinds,
            initialUnresolved: saved?.unresolved, onPersist: { persistCache(kinds: $0, unresolved: $1) }) }()
    static func restoredCache(from defaults: UserDefaults = .standard, now: Date = Date()) -> (kinds: [String: DeviceKind], unresolved: Set<String>)? {
        guard let saved = defaults.dictionary(forKey: cacheKey), let savedAt = saved["savedAt"] as? Date,
              let kinds = saved["kinds"] as? [String: String], let unresolved = saved["unresolved"] as? [String],
              (0..<cacheLifetime).contains(now.timeIntervalSince(savedAt)) else { return nil }
        return (kinds.compactMapValues(DeviceKind.init(rawValue:)), Set(unresolved)) }
    static func persistCache(kinds: [String: DeviceKind], unresolved: Set<String>, to defaults: UserDefaults = .standard, now: Date = Date()) {
        defaults.set(["savedAt": now, "kinds": kinds.mapValues(\.rawValue), "unresolved": unresolved.sorted()] as [String: Any], forKey: cacheKey) }
    static func kindsByAddress() -> [String: DeviceKind] { cache.values }
    static func refresh(addresses: Set<String>, onUpdate: @escaping @MainActor @Sendable () -> Void) -> Bool {
        cache.refresh(addresses: addresses, onUpdate: onUpdate) }
    static func finishRefresh() async { await cache.finishRefresh() }
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    /// The lowercase ASCII hex digit for a byte, or nil for anything else.
    @inline(__always) static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case 0x30...0x39, 0x61...0x66: byte
        case 0x41...0x46: byte | 0x20
        default: nil } }
    static func normalize(_ address: String) -> String {
        // Size exactly: a 12-digit key fits Swift's inline string storage and never reaches the heap.
        let count = address.utf8.reduce(0) { hexDigit($1) == nil ? $0 : $0 + 1 }
        return String(unsafeUninitializedCapacity: count) { buffer in
            var index = 0
            for byte in address.utf8 { if let digit = hexDigit(byte) { buffer[index] = digit; index += 1 } }
            return index } }
    /// IOKit may expose the same MAC as a string or as 6 raw bytes (BD_ADDR).
    static func normalize(property value: Any?) -> String? {
        if let string = value as? String {
            let key = normalize(string); return key.count == 12 ? key : nil }
        let data = (value as? Data) ?? (value as? NSData).map { Data(referencing: $0) }
        guard let data, data.count == 6 else { return nil }
        return String(unsafeUninitializedCapacity: 12) { buffer in
            var index = 0
            for byte in data {
                buffer[index] = hexDigits[Int(byte >> 4)]; buffer[index + 1] = hexDigits[Int(byte & 0x0F)]; index += 2 }
            return index } }
    private static func load() -> [String: DeviceKind]? { let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/system_profiler"); process.arguments = ["SPBluetoothDataType", "-json"]
        let pipe = Pipe(); process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice; guard (try? process.run()) != nil else { return nil }
        // Drain on the worker before waiting, so a large report cannot block the child.
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard process.terminationStatus == 0, let json = try? JSONSerialization.jsonObject(with: data) else { return nil }
        var result: [String: DeviceKind] = [:]; walk(json, into: &result); return result }
    private static func walk(_ value: Any, into result: inout [String: DeviceKind]) {
        if let dict = value as? [String: Any] {
            if let address = dict["device_address"] as? String, let minor = dict["device_minorType"] as? String,
               let kind = DeviceClassifier.classify(systemMinorType: minor) { result[normalize(address)] = kind }
            for child in dict.values { walk(child, into: &result) }
        } else if let list = value as? [Any] { for child in list { walk(child, into: &result) } } }
}
/// UI reads never wait for system_profiler, even when the cache has expired.
/// A single worker refreshes the snapshot and reports changes on the main queue.
final class BackgroundBluetoothCatalog: @unchecked Sendable { private let lock = NSLock()
    private let queue = DispatchQueue(label: "app.hasp.bluetooth-catalog", qos: .utility)
    private let loader: @Sendable () -> [String: DeviceKind]?
    private let lifetime: TimeInterval
    private var snapshot: [String: DeviceKind] = [:], updatedAt = Date.distantPast, loading = false
    private var queried = Set<String>(), unresolved = Set<String>()
    private let onPersist: (@Sendable ([String: DeviceKind], Set<String>) -> Void)?
    /// Purely in memory unless the caller supplies a restored snapshot and a persistence callback.
    init(lifetime: TimeInterval = 5, loader: @escaping @Sendable () -> [String: DeviceKind]?,
         initialSnapshot: [String: DeviceKind]? = nil, initialUnresolved: Set<String>? = nil,
         onPersist: (@Sendable ([String: DeviceKind], Set<String>) -> Void)? = nil) {
        self.lifetime = lifetime; self.loader = loader; self.onPersist = onPersist
        if initialSnapshot != nil || initialUnresolved != nil {
            snapshot = initialSnapshot ?? [:]; unresolved = initialUnresolved ?? []
            queried = unresolved.union(snapshot.keys); updatedAt = Date() } }
    var values: [String: DeviceKind] { lock.withLock { snapshot } }
    func finishRefresh() async { await withCheckedContinuation { continuation in queue.async { continuation.resume() } } }
    @discardableResult func refresh(addresses: Set<String>? = nil, onUpdate: @escaping @MainActor @Sendable () -> Void) -> Bool {
        let shouldLoad = lock.withLock {
            guard !loading else { return false }
            let expired = Date().timeIntervalSince(updatedAt) >= lifetime; if expired { queried.removeAll() }
            // Cache negative lookups while still probing new paired addresses.
            loading = addresses.map { !$0.subtracting(unresolved).isSubset(of: queried) } ?? expired; return loading }
        guard shouldLoad else { return false }
        queue.async { [self] in
            let result = loader(); let (changed, misses) = lock.withLock { () -> (Bool, Set<String>) in
                defer { updatedAt = Date(); loading = false }
                if let addresses { queried.formUnion(addresses) }; guard let result else { return (false, []) }
                let changed = result != snapshot; unresolved.subtract(result.keys)
                if let addresses { unresolved.formUnion(addresses.subtracting(result.keys)) }
                snapshot = result; return (changed, unresolved) }
            if let result { onPersist?(result, misses) }
            if changed { DispatchQueue.main.async(execute: onUpdate) } }
        return true }
}
enum BluetoothRegistry {
    private static let addressKeys = ["BD_ADDR", "Address", "DeviceAddress", "Bluetooth Address", "BluetoothAddress", "SerialNumber"]
    private static let hidClasses = ["AppleDeviceManagementHIDEventService", "IOBluetoothHIDDriver"]
    fileprivate static let batteryClasses = ["AppleHSBluetoothDevice", "AppleDeviceManagementHIDEventService", "IOBluetoothObject"]
    /// Copy every property in one kernel call, instead of trapping once per key.
    private static func properties(_ service: io_registry_entry_t) -> NSDictionary? {
        var raw: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS else { return nil }
        return raw?.takeRetainedValue() }
    /// Reads HID kinds and batteries together, so providers holding both are walked once. Battery providers keep their priority order.
    static func hidKindsAndBatteries(batteryAddresses: Set<String>) -> (kinds: [String: DeviceKind], batteries: [String: BatteryReader.Levels]) {
        var kinds: [String: DeviceKind] = [:], batteries: [String: BatteryReader.Levels] = [:]
        for name in batteryClasses + hidClasses.filter({ !batteryClasses.contains($0) }) {
            let readsHID = hidClasses.contains(name)
            let readsBattery = batteryClasses.contains(name) && batteries.count < batteryAddresses.count
            guard readsHID || readsBattery else { continue }
            visit([name]) { properties, address in
                if readsHID, properties["PrimaryUsagePage"] as? Int == 1 {
                    switch properties["PrimaryUsage"] as? Int {
                    case 2: kinds[address] = kinds[address] ?? .mouse
                    case 6: kinds[address] = .keyboard
                    default: break } }
                if readsBattery, batteries[address] == nil, batteryAddresses.contains(address) {
                    batteries[address] = BatteryReader.read(properties) }
                return !readsHID && batteries.count == batteryAddresses.count } }
        return (kinds, batteries) }
    fileprivate static func visit(_ classes: [String], _ body: (NSDictionary, String) -> Bool) {
        for name in classes {
            guard let matching = IOServiceMatching(name) else { continue }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }
            while case let service = IOIteratorNext(iterator), service != 0 {
                defer { IOObjectRelease(service) }
                guard let properties = properties(service) else { continue }
                let address = addressKeys.lazy.compactMap { SystemBluetoothCatalog.normalize(property: properties[$0]) }.first
                if let address, body(properties, address) { return } } } }
}
enum BatteryReader {
    struct Levels { var single: Int?, left: Int?, right: Int?, casePercent: Int? = nil
        var subtitle: String? {
            switch (left, right, single) {
            case let (left?, right?, _):
                return "L \(left)% · R \(right)%" + (casePercent.map { " · 盒 \($0)%" } ?? "")
            case let (left?, nil, _): return "L \(left)%"
            case let (nil, right?, _): return "R \(right)%"
            case let (_, _, single?): return "\(single)%"
            default: return nil } } }
    static func levels(forAddress address: String) -> Levels? { let key = SystemBluetoothCatalog.normalize(address)
        return key.isEmpty ? nil : allLevels(addresses: [key])[key] }
    /// One registry walk per provider, preserving the original provider priority.
    static func allLevels(addresses: Set<String>? = nil) -> [String: Levels] {
        if addresses?.isEmpty == true { return [:] }; var result: [String: Levels] = [:]
        BluetoothRegistry.visit(BluetoothRegistry.batteryClasses) { properties, key in
            guard result[key] == nil, addresses?.contains(key) != false else { return false }
            result[key] = read(properties); return result.count == addresses?.count }
        return result }
    static func read(_ properties: NSDictionary) -> Levels? {
        let single = percent(properties, "BatteryPercent") ?? percent(properties, "BatteryPercentSingle") ?? percent(properties, "BatteryPercentCombined")
        let levels = Levels(single: single, left: percent(properties, "BatteryPercentLeft"),
            right: percent(properties, "BatteryPercentRight"), casePercent: percent(properties, "BatteryPercentCase"))
        return levels.subtitle == nil ? nil : levels }
    private static func percent(_ properties: NSDictionary, _ key: String) -> Int? {
        guard let value = properties[key] as? Int, (0...100).contains(value) else { return nil }; return value }
}
/// The worker owns peripheral state, the lock protects levels, and the callback runs on the main actor.
final class BLEBatteryMonitor: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate, @unchecked Sendable {
    @MainActor var onUpdate: (@MainActor @Sendable () -> Void)?
    private let batteryService = CBUUID(string: "180F"); private let batteryLevel = CBUUID(string: "2A19")
    private let queue = DispatchQueue(label: "app.hasp.ble-battery", qos: .utility)
    private var central: CBCentralManager?
    private var peripherals: [UUID: CBPeripheral] = [:]; private var knownIDs: [UUID] = []
    private var initiatedConnect = Set<UUID>(); private var pending = 0
    private var reading = false; private var lastRefresh = Date.distantPast
    private let lock = NSLock(); private var levels: [String: String] = [:]
    func level(named name: String) -> String? { let key = Self.fold(name); guard !key.isEmpty else { return nil }
        return lock.withLock { levels[key] ?? levels.first { key.contains($0.key) || $0.key.contains(key) }?.value } }
    // Share the delegates' serial queue to protect pending and reading.
    func refresh(force: Bool = false) { queue.async { [weak self] in self?.refreshOnQueue(force: force) } }
    private func refreshOnQueue(force: Bool) {
        guard !reading else { return }
        if !force, !levels.isEmpty, Date().timeIntervalSince(lastRefresh) < 8 { return }
        lastRefresh = Date(); if central == nil { reading = true
            central = CBCentralManager(delegate: self, queue: queue)
        } else { readConnected() } }
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central.state == .poweredOn else { reading = false; return }
        readConnected() }
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) { peripheral.delegate = self
        peripheral.discoverServices([batteryService]) }
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        initiatedConnect.remove(peripheral.identifier); finishOne() }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services, !services.isEmpty else { return finishOne(for: peripheral) }
        for service in services { peripheral.discoverCharacteristics([batteryLevel], for: service) } }
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let characteristics = service.characteristics, !characteristics.isEmpty else { return finishOne(for: peripheral) }
        for characteristic in characteristics { peripheral.readValue(for: characteristic) } }
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        if let byte = characteristic.value?.first, (0...100).contains(Int(byte)), let name = peripheral.name {
            lock.withLock { levels[Self.fold(name)] = "\(byte)%" }
            DispatchQueue.main.async { [weak self] in self?.onUpdate?() } }
        finishOne(for: peripheral) }
    private func readConnected() { reading = false; guard let central, central.state == .poweredOn else { return }
        let connected = central.retrieveConnectedPeripherals(withServices: [batteryService])
        let remembered = knownIDs.isEmpty ? [] : central.retrievePeripherals(withIdentifiers: knownIDs)
        var seen = Set<UUID>(); var found: [CBPeripheral] = []
        for peripheral in connected + remembered where seen.insert(peripheral.identifier).inserted { found.append(peripheral) }
        guard !found.isEmpty else { return }
        knownIDs = found.map(\.identifier); reading = true; pending = found.count
        for peripheral in found { peripherals[peripheral.identifier] = peripheral; peripheral.delegate = self
            if peripheral.state == .connected { peripheral.discoverServices([batteryService]) }
            else { initiatedConnect.insert(peripheral.identifier); central.connect(peripheral, options: nil) } } }
    private func finishOne(for peripheral: CBPeripheral? = nil) {
        if let peripheral, initiatedConnect.remove(peripheral.identifier) != nil {
            central?.cancelPeripheralConnection(peripheral) }
        pending = max(pending - 1, 0); if pending == 0 { reading = false } }
    private static func fold(_ name: String) -> String { name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
}
