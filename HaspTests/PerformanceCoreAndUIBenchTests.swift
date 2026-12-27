import AppKit
import AudioToolbox
import CoreAudio
import Foundation
import Observation
import SwiftUI
import Synchronization

@MainActor enum SettingsWindow { static func show(model: AppModel) {} }

/// Implementations replaced by the optimized paths, kept only to check equivalence and measure the change.
private enum Legacy {
    static func normalize(_ address: String) -> String {
        address.lowercased().filter { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }
    static func normalize(_ data: Data) -> String { data.map { String(format: "%02x", $0) }.joined() }
    static let addressPattern = try! NSRegularExpression(
        pattern: #"(?i)(?<![0-9a-f])(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}(?![0-9a-f])|(?<![0-9a-f])[0-9a-f]{12}(?![0-9a-f])"#)
    static func bluetoothAddress(_ text: String) -> String? {
        let uid = text as NSString
        guard let match = addressPattern.firstMatch(in: text, range: NSRange(location: 0, length: uid.length)) else { return nil }
        return normalize(uid.substring(with: match.range))
    }
}

/// Deterministic input for the regex comparison, so a failure can be reproduced.
private struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E3779B97F4A7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
        z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
        return z ^ (z >> 31)
    }
}

private actor VolumeRig {
    var level: Float = 0.2, volumeReads = 0, snapshots = 0
    private var held: CheckedContinuation<Void, Never>?, holdNext = false
    var isHolding: Bool { held != nil }
    private var state: OutputVolumeState {
        OutputVolumeState(deviceUID: "mac", volume: level, muted: false, canAdjustVolume: true, canMute: true)
    }
    func set(_ value: Float) { level = value }
    func readVolume() -> OutputVolumeState? { volumeReads += 1; return state }
    func holdSnapshot() { holdNext = true }
    func release() { held?.resume(); held = nil }
    func snapshot() async -> HardwareSnapshot {
        snapshots += 1
        let captured = HardwareSnapshot(outputs: [
            ListedOutput(uid: "mac", name: "Mac", transport: kAudioDeviceTransportTypeBuiltIn, isCurrent: true)
        ], devices: [], batteries: [:], volume: state)
        if holdNext { holdNext = false; await withCheckedContinuation { held = $0 } }
        return captured
    }
}

@main enum PerformanceCoreAndUIBenchTests {
    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let suite = "app.hasp.performance-tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        testNormalize()
        testBluetoothAddress()
        await testCatalogPersistence(defaults)
        testVolumeEventClassification()
        try await testVolumeOnlyRefresh(defaults)
        testMenuBarProjections(defaults)
        testScheduleTransitions()
        try await testScheduleTimer(defaults)
        testGlyphCache()
        testSoundIsolation(defaults)
        try testPanelLayout(defaults)
        print("PASS: performance core and UI checks")
    }

    /// Reports the ratio without asserting on it: this suite is built with -Onone and shares the machine.
    @MainActor static func bench(_ name: String, iterations: Int, legacy: () -> Int, optimized: () -> Int) {
        func run(_ body: () -> Int) -> (ms: Double, sum: Int) {
            var sum = 0
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<iterations { sum &+= body() }
            return (Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000, sum)
        }
        _ = legacy(); _ = optimized()
        let old = run(legacy), new = run(optimized)
        precondition(old.sum == new.sum, "\(name) results differ")
        print(String(format: "bench: %@ x%d legacy %.2f ms, optimized %.2f ms, %.1fx", name, iterations, old.ms, new.ms, old.ms / new.ms))
    }

    // MARK: Bluetooth

    @MainActor static func testNormalize() {
        for text in ["", "-", "AA-BB-CC-DD-EE-01", "aa:bb:cc:dd:ee:01", "AABBCCDDEE01", "aabbccddee01", "04-b5-b2-7b-86-a1",
                     "not-a-mac", "xyz", "  12 34 ", "0123456789abcdefABCDEF", "GgZz@`/:", "耳机 01"] {
            precondition(SystemBluetoothCatalog.normalize(text) == Legacy.normalize(text), "normalize(\(text))")
        }
        // Character ranges used to admit accented letters. Only ASCII hex digits belong in a key.
        precondition(SystemBluetoothCatalog.normalize("é0") == "0")
        let bytes = Data([0x00, 0x0F, 0xF0, 0xFF, 0x7B, 0xA1])
        precondition(SystemBluetoothCatalog.normalize(property: bytes) == "000ff0ff7ba1")
        precondition(SystemBluetoothCatalog.normalize(property: bytes as NSData) == "000ff0ff7ba1")
        precondition(SystemBluetoothCatalog.normalize(property: (Data([1, 2]) + bytes).dropFirst(2)) == "000ff0ff7ba1", "Slices keep their own indices")
        for value: Any? in [nil, Data(), Data(repeating: 1, count: 5), Data(repeating: 1, count: 7), 42, "", "AABBCCDDEE0", "AABBCCDDEE011"] {
            precondition(SystemBluetoothCatalog.normalize(property: value) == nil)
        }
        let address = "AA-BB-CC-DD-EE-01"
        bench("normalize(String)", iterations: 50_000, legacy: { Legacy.normalize(address).utf8.count },
              optimized: { SystemBluetoothCatalog.normalize(address).utf8.count })
        bench("normalize(Data)", iterations: 50_000, legacy: { Legacy.normalize(bytes).utf8.count },
              optimized: { SystemBluetoothCatalog.normalize(property: bytes)!.utf8.count })
        print("ok: address normalization")
    }

    @MainActor static func testBluetoothAddress() {
        func output(_ uid: String, _ transport: UInt32 = kAudioDeviceTransportTypeBluetooth) -> ListedOutput {
            ListedOutput(uid: uid, name: "Test", transport: transport, isCurrent: false)
        }
        let key = "aabbccddee01"
        let expected: [(String, String?)] = [
            ("AA:BB:CC:DD:EE:01", key), ("AA-BB-CC-DD-EE-01:output", key), ("aabbccddee01", key), ("AABBCCDDEE01:input", key),
            ("AA:BB-CC:DD-EE:01", key), ("prefix_AA-BB-CC-DD-EE-01_suffix", key), ("耳机AA-BB-CC-DD-EE-01耳机", key),
            ("AABBCCDDEE012", nil), ("0AABBCCDDEE01", nil), ("AA-BB-CC-DD-EE-012", nil), ("0AA-BB-CC-DD-EE-01", nil),
            ("AA_BB_CC_DD_EE_01", nil), ("AA-BB-CC-DD-EE", nil), ("AA--BB-CC-DD-EE-01", nil), ("AABBCCDDEE0", nil), ("", nil),
            ("AA-BB-CC-DD-EE-01-02", key), ("1-AA-BB-CC-DD-EE-01", key), ("AABBCCDDEE012 AA:BB:CC:DD:EE:01", key),
            ("gAABBCCDDEE01g", key), ("AA-BB-CC-DD-EE-FF0 aabbccddee01", key)
        ]
        for (uid, result) in expected {
            precondition(AudioOutputInventory.bluetoothAddress(output(uid)) == result, "bluetoothAddress(\(uid))")
            precondition(Legacy.bluetoothAddress(uid) == result, "The expectation for \(uid) must match the original pattern")
        }
        precondition(AudioOutputInventory.bluetoothAddress(output("AA:BB:CC:DD:EE:01", kAudioDeviceTransportTypeBluetoothLE)) == key)
        for transport in [kAudioDeviceTransportTypeUSB, kAudioDeviceTransportTypeBuiltIn, UInt32(0)] {
            precondition(AudioOutputInventory.bluetoothAddress(output("AA:BB:CC:DD:EE:01", transport)) == nil)
        }
        // Mutate near-matches, which is where a scanner and the regex would disagree.
        var random = SplitMix(state: 27)
        let alphabet = Array("0aF9:-_g耳 ")
        var matches = 0
        for _ in 0..<20_000 {
            var text = Array(["AA:BB:CC:DD:EE:01", "aabbccddee01", "AA-BB-CC-DD-EE-01-02", "x AABBCCDDEE01:y"].randomElement(using: &random)!)
            for _ in 0..<Int.random(in: 0...3, using: &random) {
                let index = Int.random(in: 0..<text.count, using: &random), character = alphabet.randomElement(using: &random)!
                switch Int.random(in: 0..<3, using: &random) {
                case 0: text[index] = character
                case 1: text.insert(character, at: index)
                default: if text.count > 1 { text.remove(at: index) }
                }
            }
            let uid = String(text), legacy = Legacy.bluetoothAddress(uid)
            precondition(AudioOutputInventory.bluetoothAddress(output(uid)) == legacy, "Scanner and regex disagree on \(uid)")
            if legacy != nil { matches += 1 }
        }
        precondition((1_000..<19_000).contains(matches), "The generated input must cover both outcomes: \(matches)")
        let sample = output("AA-BB-CC-DD-EE-01:output")
        bench("bluetoothAddress", iterations: 50_000, legacy: { Legacy.bluetoothAddress(sample.uid)!.utf8.count },
              optimized: { AudioOutputInventory.bluetoothAddress(sample)!.utf8.count })
        print("ok: Bluetooth address scanner matches the regex, \(matches) of 20000 generated inputs matched")
    }

    @MainActor static func testCatalogPersistence(_ defaults: UserDefaults) async {
        let known = "001122334455", miss = "aabbccddeeff", new = "0123456789ab"
        let loads = Mutex(0), saved = Mutex<[String: DeviceKind]>([:]), savedMisses = Mutex<Set<String>>([])
        let catalog = BackgroundBluetoothCatalog(lifetime: 300, loader: { loads.withLock { $0 += 1 }; return [known: .mouse] },
            initialSnapshot: [known: .mouse], initialUnresolved: [miss],
            onPersist: { kinds, misses in saved.withLock { $0 = kinds }; savedMisses.withLock { $0 = misses } })
        precondition(catalog.values == [known: .mouse])
        precondition(!catalog.refresh(addresses: [known, miss]) {}, "Restored hits and misses must not start the profiler")
        await catalog.finishRefresh()
        precondition(loads.withLock { $0 } == 0)
        precondition(catalog.refresh(addresses: [known, miss, new]) {}, "A new address must still refresh")
        await catalog.finishRefresh()
        precondition(loads.withLock { $0 } == 1 && saved.withLock { $0 } == [known: .mouse] && savedMisses.withLock { $0 } == [miss, new])
        let failing = BackgroundBluetoothCatalog(loader: { nil }, onPersist: { _, _ in preconditionFailure("A failed report must not be saved") })
        failing.refresh(addresses: [new]) {}
        await failing.finishRefresh()

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        precondition(SystemBluetoothCatalog.restoredCache(from: defaults, now: now) == nil)
        SystemBluetoothCatalog.persistCache(kinds: [known: .trackpad], unresolved: [miss], to: defaults, now: now)
        let restored = SystemBluetoothCatalog.restoredCache(from: defaults, now: now.addingTimeInterval(86_399))
        precondition(restored?.kinds == [known: .trackpad] && restored?.unresolved == [miss])
        precondition(SystemBluetoothCatalog.restoredCache(from: defaults, now: now.addingTimeInterval(86_400)) == nil, "Expires after 24 hours")
        precondition(SystemBluetoothCatalog.restoredCache(from: defaults, now: now.addingTimeInterval(-1)) == nil, "Reject a date in the future")
        defaults.set("damaged", forKey: SystemBluetoothCatalog.cacheKey)
        precondition(SystemBluetoothCatalog.restoredCache(from: defaults, now: now) == nil)
        print("ok: persisted catalog skips the profiler for known addresses and misses")
    }

    // MARK: Volume

    @MainActor static func testVolumeEventClassification() {
        let volume = [kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar, kAudioDevicePropertyMute]
        precondition(AudioOutputService.isVolumeOnly(volume) && volume.allSatisfy { AudioOutputService.isVolumeOnly([$0]) })
        for other in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultOutputDevice, kAudioHardwarePropertyDefaultInputDevice] {
            precondition(!AudioOutputService.isVolumeOnly([other]) && !AudioOutputService.isVolumeOnly(volume + [other]))
        }
        precondition(!AudioOutputService.isVolumeOnly([AudioObjectPropertySelector]()))
        print("ok: only pure volume and mute events take the fast path")
    }

    @MainActor static func testVolumeOnlyRefresh(_ defaults: UserDefaults) async throws {
        let rig = VolumeRig()
        let model = AppModel(services: SwitchServices(appearance: { _ in true }, audio: { _ in true }, device: { _, _ in true },
            snapshot: { _ in await rig.snapshot() }, readVolume: { await rig.readVolume() }), store: SettingsStore(defaults: defaults))
        model.requestHardwareRefresh(includeBattery: false)
        await model.finishHardwareRefresh()
        precondition(model.audioState.volume?.volume == 0.2)
        await rig.set(0.5)
        for _ in 0..<50 { model.requestVolumeRefresh() }
        await model.finishVolumeRefresh()
        let reads = await rig.volumeReads, snapshots = await rig.snapshots
        precondition(model.audioState.volume?.volume == 0.5 && reads == 1 && snapshots == 1, "A burst needs one level read and no snapshot")

        // The snapshot captures 0.5, then the level changes before it is applied.
        await rig.holdSnapshot()
        model.requestHardwareRefresh(includeBattery: false)
        let deadline = Date().addingTimeInterval(3)
        while !(await rig.isHolding) { precondition(Date() < deadline); try await Task.sleep(for: .milliseconds(2)) }
        await rig.set(0.9)
        model.requestVolumeRefresh()
        await model.finishVolumeRefresh()
        await rig.release()
        await model.finishHardwareRefresh()
        precondition(model.audioState.volume?.volume == 0.9, "An older snapshot must not undo a newer volume event")
        print("ok: volume-only refresh coalesces and survives a stale snapshot")
    }

    // MARK: Menu bar projections

    @MainActor static func testMenuBarProjections(_ defaults: UserDefaults) {
        let model = AppModel(store: SettingsStore(defaults: defaults)), state = model.menuState
        func check(_ step: String) {
            for _ in 0..<2 { // The second pass reads the cached values.
                let ordered = MenuBarSearch.ordered(state.icons, pinnedKeys: state.pinnedKeys, recentKeys: state.recentKeys)
                precondition(model.orderedFoldedMenuBarIcons.map(\.id) == ordered.map(\.id), "ordered: \(step)")
                precondition(model.filteredFoldedMenuBarIcons.map(\.id) == MenuBarSearch.filter(ordered, query: state.searchQuery).map(\.id), "filtered: \(step)")
                precondition(model.pinnedMenuBarEntries.map(\.key) == state.pinnedKeys.sorted(), "pinned: \(step)")
            }
        }
        check("empty")
        state.icons = (0..<40).map { MenuBarIcon(id: "com.example.app\($0).pid.\($0).status.0", name: "App \($0)", status: $0 % 3 == 0 ? "Active" : nil) }
        check("icons")
        state.recentKeys = ["owner.com.example.app7", "owner.com.example.app3"]
        check("recent")
        precondition(model.orderedFoldedMenuBarIcons.prefix(2).map(\.name) == ["App 7", "App 3"])
        state.pinnedKeys = ["owner.com.example.app7", "owner.com.missing"]
        check("pinned")
        precondition(model.pinnedMenuBarEntries.map(\.name) == ["App 7", "com.missing"])
        state.pinnedLabels = ["owner.com.missing": "Missing"]
        precondition(model.pinnedMenuBarEntries.map(\.name) == ["App 7", "Missing"], "Labels must refresh cached entries")
        state.searchQuery = "active"
        check("query")
        state.searchQuery.append("x")
        check("in-place query edit")
        precondition(model.filteredFoldedMenuBarIcons.isEmpty)
        state.searchQuery = "app 1"
        state.icons.removeLast()
        check("in-place icon edit")
        state.pinnedKeys.insert("owner.com.example.app1")
        check("in-place pin edit")

        // A cached read must still subscribe the view that performs it.
        func changes(_ read: () -> Void, after mutate: () -> Void) -> Bool {
            let changed = Mutex(false)
            withObservationTracking(read) { changed.withLock { $0 = true } }
            mutate()
            return changed.withLock { $0 }
        }
        precondition(changes({ _ = model.orderedFoldedMenuBarIcons }) { state.recentKeys = [] })
        precondition(changes({ _ = model.filteredFoldedMenuBarIcons }) { state.searchQuery = "app 2" })
        _ = model.pinnedMenuBarEntries
        precondition(changes({ _ = model.pinnedMenuBarEntries }) { state.pinnedLabels = [:] })
        precondition(!changes({ _ = model.orderedFoldedMenuBarIcons }) { state.searchQuery = "app" }, "A query must not invalidate the full list")

        bench("menu bar projections", iterations: 10_000, legacy: {
            let ordered = MenuBarSearch.ordered(state.icons, pinnedKeys: state.pinnedKeys, recentKeys: state.recentKeys)
            return ordered.count + MenuBarSearch.filter(ordered, query: state.searchQuery).count
        }, optimized: { model.orderedFoldedMenuBarIcons.count + model.filteredFoldedMenuBarIcons.count })
        print("ok: cached projections stay correct and observable")
    }

    // MARK: Schedule

    @MainActor static func testScheduleTransitions() {
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!, newYork = TimeZone(identifier: "America/New_York")!
        let utc = TimeZone(identifier: "UTC")!
        func date(_ text: String, _ zone: TimeZone) -> Date {
            let parts = text.split(whereSeparator: { "- :".contains($0) }).map { Int($0)! }
            var calendar = Calendar(identifier: .gregorian); calendar.timeZone = zone
            return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2], hour: parts[3], minute: parts[4], second: parts[5]))!
        }
        func next(_ now: Date, _ mode: ScheduleMode, _ start: Int, _ end: Int, _ place: (Double, Double), _ zone: TimeZone) -> Date? {
            AppModel.nextScheduleTransition(after: now, mode: mode, customStart: start, customEnd: end, latitude: place.0, longitude: place.1, timeZone: zone)
        }
        func next(_ now: Date, _ mode: ScheduleMode, _ start: Int, _ end: Int, _ zone: TimeZone) -> Date? {
            next(now, mode, start, end, (31.23, 121.47), zone)
        }
        func next(_ now: Date, _ mode: ScheduleMode, _ zone: TimeZone) -> Date? { next(now, mode, 0, 0, zone) }
        let noon = date("2026-12-27 12:00:00", shanghai)
        precondition(next(noon, .off, shanghai) == nil)
        precondition(next(noon, .fixed, shanghai) == date("2026-12-27 18:00:00", shanghai))
        precondition(next(date("2026-12-27 18:00:00", shanghai), .fixed, shanghai) == date("2026-12-28 06:00:00", shanghai), "Strictly after now")
        precondition(next(date("2026-12-27 05:59:59", shanghai), .fixed, shanghai) == date("2026-12-27 06:00:00", shanghai))
        precondition(next(noon, .custom, 21 * 60 + 15, 7 * 60 + 5, shanghai) == date("2026-12-27 21:15:00", shanghai))
        precondition(next(date("2026-12-27 23:00:00", shanghai), .custom, 21 * 60 + 15, 7 * 60 + 5, shanghai) == date("2026-12-28 07:05:00", shanghai))
        precondition(next(noon, .custom, 600, 600, shanghai) == nil && next(noon, .custom, 0, 1440, shanghai) == nil, "An empty window never changes")
        // 02:30 does not exist on this day, so the clock first passes it at 03:00.
        precondition(next(date("2026-03-08 01:00:00", newYork), .custom, 150, 600, newYork) == date("2026-03-08 03:00:00", newYork))

        // No minute before the returned moment may disagree with the state now, and the state must differ right after it.
        func verify(_ now: Date, _ mode: ScheduleMode, _ start: Int, _ end: Int, _ place: (Double, Double), _ zone: TimeZone) {
            func dark(_ date: Date) -> Bool {
                Solar.isDark(at: date, mode: mode, customStart: start, customEnd: end, latitude: place.0, longitude: place.1, timeZone: zone)
            }
            let target = next(now, mode, start, end, place, zone)!, before = dark(now)
            precondition(target > now && target.timeIntervalSince(now) <= 86_402)
            var probe = now
            while probe < target { precondition(dark(probe) == before, "Missed a change at \(probe)"); probe += 60 }
            precondition(dark(target.addingTimeInterval(0.01)) != before, "Nothing changes at \(target)")
        }
        for hour in 0..<24 {
            let now = date("2026-06-15 \(hour):17:31", shanghai)
            verify(now, .fixed, 0, 0, (31.23, 121.47), shanghai)
            verify(now, .custom, 22 * 60, 6 * 60 + 30, (31.23, 121.47), shanghai)
            verify(now, .custom, 9 * 60, 17 * 60, (31.23, 121.47), shanghai)
            verify(now, .solar, 0, 0, (31.23, 121.47), shanghai)
            verify(now, .solar, 0, 0, (40.71, -74.01), newYork)
        }
        let polar = next(date("2026-06-21 12:00:00", utc), .solar, 0, 0, (78.2, 15.6), utc)
        precondition(polar == date("2026-06-22 00:00:01", utc), "Polar day checks again after midnight")
        print("ok: schedule transitions are exact")
    }

    @MainActor static func testScheduleTimer(_ defaults: UserDefaults) async throws {
        let model = AppModel(services: SwitchServices(appearance: { _ in true }, audio: { _ in false }, device: { _, _ in false },
            snapshot: { _ in HardwareSnapshot(outputs: [], devices: [], batteries: [:]) }), store: SettingsStore(defaults: defaults))
        precondition(model.scheduleWakeDate == nil)
        func settle() async throws {
            let deadline = Date().addingTimeInterval(3)
            while model.appearanceState.requested != nil { precondition(Date() < deadline); try await Task.sleep(for: .milliseconds(2)) }
        }
        model.selectSchedule(.fixed)
        let expected = AppModel.nextScheduleTransition(after: Date(), mode: .fixed, customStart: 0, customEnd: 0, latitude: 0, longitude: 0, timeZone: .current)!
        precondition(abs(model.scheduleWakeDate!.timeIntervalSince(min(expected, Date().addingTimeInterval(12 * 3600)))) < 1.5)
        try await settle()
        model.selectSchedule(.off)
        precondition(model.scheduleWakeDate == nil, "Off must leave no timer")
        model.selectSchedule(.custom)
        model.setCustomStart(600)
        model.setCustomEnd(600)
        precondition(model.scheduleWakeDate == nil, "An empty custom window needs no timer")
        model.setCustomEnd(601)
        precondition(model.scheduleWakeDate! <= Date().addingTimeInterval(12 * 3600))
        try await settle()
        model.selectAppearance(.light)
        precondition(model.scheduleWakeDate == nil, "Choosing a fixed appearance ends the schedule")
        try await settle()
        print("ok: schedule timer follows the mode")
    }

    // MARK: UI

    @MainActor static func testGlyphCache() {
        precondition(HaspGlyph.menuBarImage === HaspGlyph.menuBarImage(activeBadge: false))
        precondition(HaspGlyph.menuBarImage(activeBadge: true) === HaspGlyph.menuBarImage(activeBadge: true))
        precondition(HaspGlyph.menuBarImage !== HaspGlyph.menuBarImage(activeBadge: true))
        precondition(HaspGlyph.path === HaspGlyph.path && HaspGlyph.path.boundingBox == CGRect(x: 1, y: 1, width: 14, height: 14))
        for image in [HaspGlyph.menuBarImage, HaspGlyph.menuBarImage(activeBadge: true)] {
            precondition(image.isTemplate && image.size == NSSize(width: 18, height: 18) && image.tiffRepresentation != nil)
        }
        print("ok: glyph images are shared")
    }

    @MainActor static func testSoundIsolation(_ defaults: UserDefaults) {
        let model = AppModel(store: SettingsStore(defaults: defaults))
        model.outputs = [OutputItem(id: "mac", name: "Mac", kind: .mac, isCurrent: true, pending: false)]
        func invalidated(_ read: () -> Void) -> Bool {
            model.audioState.volume = OutputVolumeState(deviceUID: "mac", volume: 0.1, muted: false, canAdjustVolume: true, canMute: true)
            let changed = Mutex(false)
            withObservationTracking(read) { changed.withLock { $0 = true } }
            model.audioState.volume?.volume = 0.7
            return changed.withLock { $0 }
        }
        precondition(invalidated { _ = SoundVolumeSubSection(model: model).body })
        precondition(!invalidated { _ = SoundSection(model: model).body })
        precondition(!invalidated { _ = SoundOutputsSubSection(model: model).body })
        precondition(!invalidated { _ = SoundInputSubSection(model: model).body })
        print("ok: volume changes only invalidate the volume row")
    }

    @MainActor static func testPanelLayout(_ defaults: UserDefaults) throws {
        let model = AppModel(store: SettingsStore(defaults: defaults))
        model.bluetoothGate = .ready
        model.audioState.volume = OutputVolumeState(deviceUID: "mac", volume: 0.5, muted: false, canAdjustVolume: true, canMute: true)
        model.outputs = [OutputItem(id: "mac", name: "Mac", kind: .mac, isCurrent: true, pending: false)]
        model.inputs = [DeviceItem(address: "keyboard", name: "Keyboard", kind: .keyboard, connected: true, pending: false, failed: false)]
        let host = NSHostingView(rootView: PanelView(maximumHeight: 720).environment(model))
        host.sizingOptions = [.intrinsicContentSize]
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 800), styleMask: [.borderless], backing: .buffered, defer: true)
        window.contentView = host
        // The controller measures a hidden panel synchronously just before showing it.
        func passes() -> [CGFloat] { (0..<4).map { _ in host.layoutSubtreeIfNeeded(); return ceil(host.fittingSize.height) } }
        func settled() -> CGFloat {
            for _ in 0..<6 { RunLoop.main.run(until: Date().addingTimeInterval(0.02)); host.layoutSubtreeIfNeeded() }
            return ceil(host.fittingSize.height)
        }
        let first = passes(), firstSettled = settled()
        model.outputs += (0..<3).map { OutputItem(id: "extra\($0)", name: "Output \($0)", kind: .other, isCurrent: false, pending: false) }
        let second = passes(), secondSettled = settled()
        print("layout: initial passes \(first) settled \(firstSettled); after hidden change \(second) settled \(secondSettled)")
        precondition(abs(secondSettled - firstSettled - 3 * PanelLayout.rowHeight) < 1.5, "Each added output is one 44pt row")
        precondition(abs(host.fittingSize.width - PanelLayout.width) < 1 && !window.isVisible)
        host.setFrameSize(host.fittingSize)
        let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: bitmap)
        try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "verification/performance-panel.png"))
        print("ok: offscreen panel layout")
    }
}
