import ApplicationServices
import Foundation

@main enum PerformanceMenuBarBenchTests {
    static func measure(_ iterations: Int, _ body: (Int) throws -> Void) rethrows -> Double {
        let start = DispatchTime.now().uptimeNanoseconds
        for i in 0..<iterations { try body(i) }
        return Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
    }

    static func pack(_ object: Any) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: object, format: .binary, options: 0)
    }

    static func row(_ owner: String, _ children: [String]) -> [Any] {
        func key(_ id: String) -> [String: [String: String]] { ["bundle": ["_0": id]] }
        return [key(owner), ["isAllowed": true, "menuItemLocations": children.map(key)] as [String: Any]]
    }

    static func resolver() throws -> Double {
        var rows = row("one", ["two", "two"]) + row("two", ["one"]) + row("other", ["helper"])
        rows += row("unsafe", ["com.apple.system"]) + row("shared", ["unsafe"])
        rows += row("blocked", ["pinnedHelper"]) + row("self", ["app.hasp.menu.helper"])
        rows += row("unknown", []) + row("excluded", ["pin"])
        rows += [["bundle": ["_0": "malformed"]], ["isAllowed": true, "menuItemLocations": ["opaque"]] as [String: Any]]
        let records = try MenuBarVisibilityRecords(data: pack(rows))
        let aliases = ["alias": "A", "two": "A", "helper": "A", "pin": "B", "pinnedHelper": "B"]
        let result = records.resolve(["alias", "one", "shared", "blocked", "self", "missing", "unknown",
                                      "pinnedHelper", "pin", "excluded", "malformed", "com.apple.system"],
                                     excluded: ["pin"]) { aliases[$0] }
        precondition(result.controls == ["one", "two", "other", "unknown"])
        precondition(result.matched == ["alias", "one", "unknown"])
        precondition(result.unmapped == ["missing"])
        precondition(result.conflicts == ["shared", "blocked", "self", "excluded", "malformed"])

        let names = (0..<200).map { "test.app.\($0)" }
        let graph = try MenuBarVisibilityRecords(data: pack(names.indices.flatMap { row(names[$0], [names[($0 + 1) % 200]]) }))
        let all = Set(names)
        let linked = graph.resolve([names[0]])
        precondition(linked.controls == all && linked.matched == [names[0]] && linked.conflicts.isEmpty && linked.unmapped.isEmpty)
        let ms = measure(100) { _ in
            let mapping = graph.resolve(all)
            precondition(mapping.controls == all && mapping.matched == all && mapping.conflicts.isEmpty && mapping.unmapped.isEmpty)
        } / 100
        print("200-row resolve average \(ms) ms")
        precondition(ms < 2, "200-row resolver exceeded 2 ms per call")
        return ms
    }

    static func search() -> Double {
        let icons = (0..<100).map { MenuBarIcon(id: "test.\($0).pid.5.status.0", name: "Café \($0)", status: $0 == 42 ? "Online" : nil) }
        let expected = [icons[99], icons[3]] + icons.enumerated().filter { ![0, 3, 99].contains($0.offset) }.map(\.element)
        return measure(200) { _ in
            let ordered = MenuBarSearch.ordered(icons, pinnedKeys: ["owner.test.0"], recentKeys: ["owner.test.99", "owner.test.3", "owner.test.99"])
            precondition(ordered == expected)
            precondition(MenuBarSearch.filter(ordered, query: " cafe ") == expected)
            precondition(MenuBarSearch.filter(ordered, query: "ONLINE") == [icons[42]])
            precondition(MenuBarSearch.filter(ordered, query: "owner.test.99") == [icons[99]])
        }
    }

    static func solar() -> [String: Double] {
        for (id, lat, lon) in [("Asia/Shanghai", 31.23, 121.47), ("Atlantic/Reykjavik", 64.1466, -21.9426), ("Europe/Oslo", 69.6492, 18.9553)] {
            let zone = TimeZone(identifier: id)!
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            for (month, day) in [(6, 21), (12, 21), (3, 29), (10, 25)] {
                for hour in [0, 12, 23] {
                    let date = calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
                    let reference = Solar.uncachedSunriseSunset(on: date, latitude: lat, longitude: lon, timeZone: zone)
                    let actual = Solar.sunriseSunset(on: date, latitude: lat, longitude: lon, timeZone: zone)
                    precondition(actual?.sunrise.timeIntervalSinceReferenceDate.bitPattern == reference?.sunrise.timeIntervalSinceReferenceDate.bitPattern)
                    precondition(actual?.sunset.timeIntervalSinceReferenceDate.bitPattern == reference?.sunset.timeIntervalSinceReferenceDate.bitPattern)
                    let dark = reference.map { rise, set in rise <= set ? date < rise || date >= set : date >= set && date < rise }
                        ?? Solar.isPolarNight(on: date, latitude: lat, longitude: lon, timeZone: zone)
                    precondition(Solar.isSolarDark(at: date, latitude: lat, longitude: lon, timeZone: zone) == dark)
                }
            }
        }
        let zone = TimeZone(identifier: "Asia/Shanghai")!, date = Date(timeIntervalSince1970: 1_800_000_000)
        let reference = Solar.uncachedSunriseSunset(on: date, latitude: 31.23, longitude: 121.47, timeZone: zone)!
        let baseline = measure(10_000) { _ in
            precondition(Solar.uncachedSunriseSunset(on: date, latitude: 31.23, longitude: 121.47, timeZone: zone)?.sunrise == reference.sunrise)
        }
        let cached = measure(10_000) { _ in
            precondition(Solar.sunriseSunset(on: date, latitude: 31.23, longitude: 121.47, timeZone: zone)?.sunrise == reference.sunrise)
        }
        let expected = date < reference.sunrise || date >= reference.sunset
        let darkBaseline = measure(10_000) { _ in
            let events = Solar.uncachedSunriseSunset(on: date, latitude: 31.23, longitude: 121.47, timeZone: zone)!
            precondition((date < events.sunrise || date >= events.sunset) == expected)
        }
        let dark = measure(10_000) { _ in
            precondition(Solar.isSolarDark(at: date, latitude: 31.23, longitude: 121.47, timeZone: zone) == expected)
        }
        let strings = (0..<1440).map { String(format: "%02d:%02d", $0 / 60, $0 % 60) }
        let formatBaseline = measure(10_000) { i in
            let minute = i % 1440
            precondition(String(format: "%02d:%02d", minute / 60, minute % 60) == strings[minute])
        }
        let format = measure(10_000) { i in precondition(Solar.formatMinute(i - 1440) == strings[i % 1440]) }
        return ["solarBaselineMs": baseline, "solarCachedMs": cached, "solarSpeedup": baseline / cached,
                "solarDarkMs": dark, "solarDarkBaselineMs": darkBaseline, "solarDarkSpeedup": darkBaseline / dark,
                "formatMs": format, "formatBaselineMs": formatBaseline]
    }

    static func transport() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let config = dir.appendingPathComponent("test.plist"), support = dir.appendingPathComponent("support")
        let storage = NativeMenuBarVisibilityStorage(configuration: config, folder: support, transport: .command)
        let opaque = Data(repeating: 42, count: 256 * 1024)
        let data = try pack(row("test", ["child"]))
        try pack(["trackedApplications": data, "unrelated": opaque]).write(to: config)
        let initial = try MenuBarVisibilityRecords(data: storage.read())
        let changed = try initial.changing(["test": false])
        try storage.write(changed)
        let imported = try storage.read()
        let outer = try PropertyListSerialization.propertyList(from: Data(contentsOf: config), format: nil) as! [String: Any]
        let files = try fm.contentsOfDirectory(atPath: support.path)
        precondition(imported == changed && outer["unrelated"] as? Data == opaque && files.isEmpty)
    }

    static func checkAXErrors() {
        for expected in [AXError.attributeUnsupported, .noValue, .cannotComplete, .invalidUIElement] {
            var error = expected
            let sentinel = AXValueCreate(.axError, &error)!
            precondition(AXKeys.error(sentinel) == expected)
        }
        var rect = CGRect.zero
        precondition(AXKeys.error(AXValueCreate(.cgRect, &rect)!) == nil)
        precondition(AXKeys.error("AXMenu" as NSString) == nil)
    }

    static func main() throws {
        checkAXErrors()
        var timings = solar()
        timings["resolve200Ms"] = try resolver()
        timings["search200IterationsMs"] = search()
        timings["pipeRoundTripMs"] = try measure(1) { _ in try transport() }
        print(String(decoding: try JSONSerialization.data(withJSONObject: timings, options: .sortedKeys), as: UTF8.self))
    }
}
