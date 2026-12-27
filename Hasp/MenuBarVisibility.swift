import AppKit
import ApplicationServices
import CoreFoundation
import Darwin
import Foundation
import OSLog
import Synchronization

/// macOS 27 visibility codec. Changes to isAllowed preserve unknown rows, fields, and opaque locations.
struct MenuBarVisibilityRecords {
    private let rows: [Any]
    private struct Entry {
        let index: Int; let value: [String: Any]; let allowed: Bool }
    private let entries: [String: Entry]
    init(data: Data) throws { guard let rows = try PropertyListSerialization.propertyList(from: data, format: nil) as? [Any],
              rows.count.isMultiple(of: 2) else { throw MenuBarVisibilityError.format }; var entries: [String: Entry] = [:]
        for index in stride(from: 0, to: rows.count, by: 2) { guard let owner = Self.owner(rows[index]) else { continue }
            guard entries[owner] == nil, let value = rows[index + 1] as? [String: Any], let allowed = value["isAllowed"] as? NSNumber,
                  CFGetTypeID(allowed) == CFBooleanGetTypeID() else { throw MenuBarVisibilityError.format }
            entries[owner] = Entry(index: index + 1, value: value, allowed: allowed.boolValue) }
        self.rows = rows; self.entries = entries }
    private static func owner(_ row: Any) -> String? { ((row as? [String: Any])?["bundle"] as? [String: Any])?["_0"] as? String }
    private var knownRows: [(key: String, value: Entry)] { entries.sorted { $0.value.index < $1.value.index } }
    var states: [String: Bool] { entries.mapValues(\.allowed) }
    /// Bundle identifiers only, with no unrelated preference values or app content.
    var diagnosticRows: [[String: Any]] { knownRows.map { owner, entry in let value = entry.value; let locations = (value["menuItemLocations"] as? [Any] ?? []).compactMap(Self.owner)
            return ["owner": owner, "allowed": entry.allowed, "itemOwners": locations, "locationOwner": Self.owner(value["location"] as Any) ?? ""] } }
    /// Resolved native switches and owners, with missing records and unsafe shared switches reported separately.
    struct OwnerMapping {
        var controls: Set<String> = []; var matched: Set<String> = []
        var unmapped: Set<String> = []; var conflicts: Set<String> = [] }
    /// Control Center can store a helper’s switch under its enclosing app. Resolve every native record linked to the item.
    func resolve(_ requested: Set<String>, excluded: Set<String> = [], applicationIdentity: (String) -> String? = { _ in nil }) -> OwnerMapping {
        let mayHide = MenuBarVisibilityTransaction.mayHide; let excludedApps = Set(excluded.compactMap(applicationIdentity))
        func isExcluded(_ owner: String) -> Bool { excluded.contains(owner) || applicationIdentity(owner).map(excludedApps.contains) == true }
        let targets = requested.filter { mayHide($0) && !isExcluded($0) }
        var mapping = OwnerMapping()
        guard !targets.isEmpty else { return mapping }
        struct Switch {
            let owner: String, members: Set<String>, applications: Set<String>, safe: Bool
        }
        var switches = [Switch](), memberToSwitches = [String: [Int]](), appToSwitches = [String: [Int]]()
        var targetsByApp = [String: [String]]()
        for target in targets {
            if let app = applicationIdentity(target) { targetsByApp[app, default: []].append(target) }
        }
        for (owner, entry) in entries {
            let raw = entry.value["menuItemLocations"], locations = raw as? [Any] ?? []
            let associated = locations.compactMap(Self.owner)
            var members = Set(associated)
            members.insert(owner)
            var safe = (raw == nil || raw is [Any]) && associated.count == locations.count
            var apps = Set<String>()
            for member in members {
                memberToSwitches[member, default: []].append(switches.count)
                guard mayHide(member) else { safe = false; continue }
                if excluded.contains(member) { safe = false }
                if let app = applicationIdentity(member), apps.insert(app).inserted {
                    appToSwitches[app, default: []].append(switches.count)
                    if excludedApps.contains(app) { safe = false }
                }
            }
            switches.append(Switch(owner: owner, members: members, applications: apps, safe: safe))
        }
        // Consume each adjacency list once, including aliases with no row of their own.
        var visited = Array(repeating: false, count: switches.count)
        var remaining = targets
        for seed in targets where remaining.contains(seed) {
            var queue = [Int](), group = Set<String>(), safe = true
            func enqueue(_ indices: [Int]?) {
                guard let indices else { return }
                for index in indices where !visited[index] { visited[index] = true; queue.append(index) }
            }
            func visitMember(_ member: String) {
                if remaining.remove(member) != nil { group.insert(member) }
                enqueue(memberToSwitches.removeValue(forKey: member))
            }
            func visitApp(_ app: String) {
                if let aliases = targetsByApp.removeValue(forKey: app) {
                    for alias in aliases where remaining.remove(alias) != nil { group.insert(alias) }
                }
                enqueue(appToSwitches.removeValue(forKey: app))
            }
            visitMember(seed)
            if let app = applicationIdentity(seed) { visitApp(app) }
            var head = 0
            while head < queue.count {
                let row = switches[queue[head]]
                head += 1
                if !row.safe { safe = false }
                for member in row.members { visitMember(member) }
                for app in row.applications { visitApp(app) }
            }
            if queue.isEmpty { mapping.unmapped.formUnion(group) }
            else if safe {
                for index in queue { mapping.controls.insert(switches[index].owner) }
                mapping.matched.formUnion(group)
            } else { mapping.conflicts.formUnion(group) }
        }
        return mapping
    }
    // A parent and its helper can both render while the shared switch lists only the helper.
    func missingLocations(for requested: Set<String>, identity: (String) -> String?) throws -> [String: Data] {
        var result = [String: Data]()
        for owner in requested {
            guard let entry = entries[owner], entry.allowed, let location = entry.value["location"],
                  Self.owner(location) == owner, let app = identity(owner),
                  let items = entry.value["menuItemLocations"] as? [Any], !items.isEmpty,
                  items.allSatisfy({ item in
                      guard let child = Self.owner(item), child != owner else { return false }
                      return MenuBarVisibilityTransaction.mayHide(child) && identity(child) == app
                  }) else { continue }
            result[owner] = try PropertyListSerialization.data(fromPropertyList: location, format: .binary, options: 0)
        }
        return result
    }
    func containsAddedLocation(_ owner: String, data: Data) throws -> Bool {
        let location = try PropertyListSerialization.propertyList(from: data, format: nil)
        let items = entries[owner]?.value["menuItemLocations"] as? [Any] ?? []
        return items.contains { ($0 as? NSObject)?.isEqual(location) == true }
    }
    func changing(_ changes: [String: Bool], locations: [String: Data] = [:]) throws -> Data { var next = rows
        for (owner, allowed) in changes.sorted(by: { $0.key < $1.key }) {
            if let entry = entries[owner] { var value = entry.value; value["isAllowed"] = allowed
                if let data = locations[owner] {
                    let location = try PropertyListSerialization.propertyList(from: data, format: nil)
                    guard Self.owner(location) == owner, var items = value["menuItemLocations"] as? [Any] else { throw MenuBarVisibilityError.format }
                    if allowed {
                        if let i = items.lastIndex(where: { ($0 as? NSObject)?.isEqual(location) == true }) { items.remove(at: i) }
                    } else if !items.contains(where: { Self.owner($0) == owner }) { items.append(location) }
                    value["menuItemLocations"] = items
                }
                next[entry.index] = value
            } else { let key: [String: Any] = ["bundle": ["_0": owner]]; next += [key, ["isAllowed": allowed, "location": key, "menuItemLocations": [key]] as [String: Any]] } }
        return try PropertyListSerialization.data(fromPropertyList: next, format: .binary, options: 0) }
}
enum MenuBarVisibilityError: LocalizedError {
    case access, format, save, command, confirmation, layout, unreadableLayout, rollback, unmappedOwner
    /// Only permission or configuration-access failures should open Settings → 权限.
    var opensPermissions: Bool { [.access, .unreadableLayout, .rollback].contains(self) }
    var errorDescription: String? { switch self {
        case .access: return "需要允许 Hasp 访问菜单栏配置。请在「设置 → 权限 → 菜单栏配置访问」中打开完整磁盘访问设置，添加并启用 Hasp。"
        case .format: return "当前系统的菜单栏配置格式尚未适配，未继续修改。"
        case .save: return "无法保存折叠恢复记录，未开始隐藏图标。"
        case .command: return "系统未能更新菜单栏设置，请稍后重试。"
        case .confirmation: return "系统没有确认菜单栏设置更新，已尝试恢复。"
        case .layout: return "系统设置已更新，但图标仍可见，已恢复原状。"
        case .unreadableLayout: return "无法确认实际折叠效果，请检查辅助功能权限。已尝试恢复。"
        case .rollback: return "图标恢复尚未完成。请恢复菜单栏配置访问权限，再关闭折叠；恢复记录已保留。"
        case .unmappedOwner: return "未能匹配部分图标的系统显示开关，未开始折叠。请刷新状态栏名单后重试。" } }
}
protocol MenuBarVisibilityStorage: AnyObject {
    func read() throws -> Data
    func write(_ records: Data) throws
    func journal() throws -> [String: Bool]
    func saveJournal(_ originals: [String: Bool]) throws
    func addedLocations() throws -> [String: Data]
    func stageLocations(_ additions: [String: Data], originals: [String: Bool]) throws
}
extension MenuBarVisibilityStorage {
    func addedLocations() throws -> [String: Data] { [:] }
    func stageLocations(_ additions: [String: Data], originals: [String: Bool]) throws {
        guard additions.isEmpty else { throw MenuBarVisibilityError.save }
        try saveJournal(originals)
    }
}
/// A serial worker owns this transaction. A durable journal precedes any hide,
/// and restoration merges only our changes into the latest native records.
final class MenuBarVisibilityTransaction {
    private let storage: MenuBarVisibilityStorage
    private let awaitLocations: ((Set<String>) -> Void)?
    init(storage: MenuBarVisibilityStorage, awaitLocations: ((Set<String>) -> Void)? = nil) {
        self.storage = storage
        self.awaitLocations = awaitLocations
    }
    static func mayHide(_ owner: String) -> Bool { !owner.isEmpty && owner != "app.hasp.menu" && !owner.hasPrefix("app.hasp.menu.") && !owner.hasPrefix("com.apple.") }
    struct PreparedFold {
        let records: MenuBarVisibilityRecords; let originals: [String: Bool]
        let controls: Set<String>; let targetOwners: Set<String>; let skippedOwners: Set<String>
        let additions: [String: Data]
        var desired: [String: Bool] { originals.filter { controls.contains($0.key) }.mapValues { _ in false } } }
    func prepare(owners: Set<String>, excluded: Set<String> = [], rendered: Set<String> = [], applicationIdentity: (String) -> String? = { _ in nil }) throws -> PreparedFold {
        let records = try readRecords(); var originals = try storage.journal(); let states = records.states
        let mapping = records.resolve(owners, excluded: excluded, applicationIdentity: applicationIdentity)
        guard mapping.unmapped.isEmpty else { throw MenuBarVisibilityError.unmappedOwner }
        for owner in mapping.controls where originals[owner] == nil && states[owner] == true { originals[owner] = true }
        return PreparedFold(records: records, originals: originals, controls: mapping.controls,
                            targetOwners: owners.intersection(mapping.matched), skippedOwners: owners.intersection(mapping.conflicts),
                            additions: try records.missingLocations(for: rendered.intersection(mapping.matched).intersection(mapping.controls), identity: applicationIdentity)) }
    func stage(_ plan: PreparedFold) throws { if !plan.originals.isEmpty { try stageJournal(plan.originals, additions: plan.additions) } }
    private func stageJournal(_ originals: [String: Bool], additions: [String: Data] = [:]) throws { do { try storage.stageLocations(additions, originals: originals) } catch { throw MenuBarVisibilityError.save } }
    func commit(_ plan: PreparedFold) throws { try writeChanges(plan.desired, to: plan.records, locations: plan.additions) }
    func verify(_ plan: PreparedFold) throws { try verifyChanges(plan.desired, failure: .confirmation) }
    private func readRecords() throws -> MenuBarVisibilityRecords {
        if let native = storage as? NativeMenuBarVisibilityStorage { return try native.load().parsed }
        return try .init(data: storage.read())
    }
    private func writeChanges(_ desired: [String: Bool], to records: MenuBarVisibilityRecords, locations: [String: Data] = [:]) throws { let actual = records.states
        guard !locations.isEmpty || desired.contains(where: { actual[$0.key] != $0.value }) else { return }
        let data = try records.changing(desired, locations: locations)
        if let native = storage as? NativeMenuBarVisibilityStorage { try native.writeValidated(data) }
        else { try storage.write(data) }
    }
    private func verifyChanges(_ desired: [String: Bool], failure: MenuBarVisibilityError) throws { guard !desired.isEmpty else { return }; let actual = try readRecords().states
        guard desired.allSatisfy({ actual[$0.key] == $0.value }) else { throw failure } }
    func fold(owners: Set<String>, excluded: Set<String> = [], applicationIdentity: (String) -> String? = { _ in nil }, confirm: () -> Bool?) throws {
        let plan = try prepare(owners: owners, excluded: excluded, applicationIdentity: applicationIdentity)
        guard !plan.controls.isEmpty else { return }
        try stage(plan)
        do { try commit(plan); try verify(plan)
            switch confirm() {
            case true?: return
            case false?: throw MenuBarVisibilityError.layout
            case nil: throw MenuBarVisibilityError.unreadableLayout } } catch { let failure = error
            do { try restore() } catch { throw MenuBarVisibilityError.rollback }
            throw failure } }
    /// Unrecorded owners remain pending until Control Center creates their switches.
    struct ExtendOutcome {
        var hidden: Set<String> = []; var pending: Set<String> = []; var skipped: Set<String> = [] }
    /// Stage and write newly owned switches. A failure rolls back this batch and preserves the earlier recovery journal.
    func extend(owners: Set<String>, excluded: Set<String> = [], rendered: Set<String> = [], applicationIdentity: (String) -> String? = { _ in nil }) throws -> ExtendOutcome {
        let records = try readRecords(), originals = try storage.journal(); let mapping = records.resolve(owners, excluded: excluded, applicationIdentity: applicationIdentity)
        // Only missing records are retryable. Protected groups stay visible.
        let skipped = owners.intersection(mapping.conflicts); let states = records.states
        // Owners already in the journal were folded by an earlier batch; writing them again would only repeat identical native values.
        let added = mapping.controls.subtracting(originals.keys).filter { states[$0] == true }
        guard !added.isEmpty else { return ExtendOutcome(pending: mapping.unmapped, skipped: skipped) }
        var merged = originals
        for owner in added { merged[owner] = true }
        let plan = PreparedFold(records: records, originals: merged, controls: added, targetOwners: mapping.matched,
                                skippedOwners: skipped, additions: try records.missingLocations(
                                    for: rendered.intersection(mapping.matched).intersection(added), identity: applicationIdentity))
        try stage(plan)
        do { try commit(plan); try verify(plan) } catch { let failure = error
            do { try restoreControls(added, originals: merged, records: readRecords()) }
            catch { throw MenuBarVisibilityError.rollback }
            throw failure }
        return ExtendOutcome(hidden: added, pending: mapping.unmapped, skipped: skipped) }
    /// Isolate only a stable minority of third-party failures after the full visual timeout.
    /// An unreadable host, a system item or no observable progress still requires full rollback.
    func restoreResidualGroup(_ plan: PreparedFold, expected: Set<String>, before: Set<String>,
                              remaining: Set<String>, stableMs: Double,
                              applicationIdentity: (String) -> String?) throws -> Set<String> {
        let initiallyVisible = expected.intersection(before)
        guard stableMs >= 400, !remaining.isEmpty, remaining.isSubset(of: plan.targetOwners),
              remaining.isSubset(of: initiallyVisible), remaining.count * 2 < initiallyVisible.count else {
            throw MenuBarVisibilityError.layout }
        let controls = plan.records.resolve(remaining, applicationIdentity: applicationIdentity).controls
        guard !controls.isEmpty, controls.isSubset(of: plan.controls) else { throw MenuBarVisibilityError.layout }
        // Excluding the whole group also catches linked helpers and enclosing-app aliases.
        let unaffected = plan.records.resolve(plan.targetOwners, excluded: controls, applicationIdentity: applicationIdentity).matched
        let skipped = plan.targetOwners.subtracting(unaffected)
        guard remaining.isSubset(of: skipped), !initiallyVisible.isSubset(of: skipped) else { throw MenuBarVisibilityError.layout }
        let current = try readRecords()
        guard current.resolve(remaining, applicationIdentity: applicationIdentity).controls == controls else {
            throw MenuBarVisibilityError.layout }
        try restoreControls(controls, originals: try storage.journal(), records: current)
        try verifyChanges(plan.desired.filter { !controls.contains($0.key) }, failure: .confirmation)
        return skipped
    }
    func restore() throws { try restore(owners: nil) }
    func restore(owners: Set<String>?, applicationIdentity: (String) -> String? = { _ in nil }) throws { guard owners?.isEmpty != true else { return }
        let originals = try storage.journal()
        guard !originals.isEmpty else { return } // OFF needs no permission if nothing was hidden.
        let records = try readRecords(); let targets = owners.map { records.resolve($0, applicationIdentity: applicationIdentity).controls.union($0) }
            ?? Set(originals.keys)
        try restoreControls(targets, originals: originals, records: records) }
    private func restoreControls(_ targets: Set<String>, originals: [String: Bool], records: MenuBarVisibilityRecords) throws {
        let selected = originals.filter { targets.contains($0.key) }
        guard !selected.isEmpty else { return }
        let additions = try storage.addedLocations().filter { selected[$0.key] != nil }
        // Control Center needs the parent location when it processes the transition back to allowed.
        try writeChanges(selected, to: records)
        try verifyChanges(selected, failure: .rollback)
        if !additions.isEmpty {
            // The inserted locations belong to the rendered parents. A helper sharing
            // the switch (or the switch itself reading true) cannot confirm their return.
            if let awaitLocations { awaitLocations(Set(additions.keys)) }
            else { (storage as? NativeMenuBarVisibilityStorage)?.waitForRestoredLocations() }
            let current = try readRecords()
            let states = current.states
            guard selected.allSatisfy({ states[$0.key] == $0.value }) else { throw MenuBarVisibilityError.rollback }
            let cleanup = selected.filter { additions[$0.key] != nil }
            try writeChanges(cleanup, to: current, locations: additions)
            let restored = try readRecords()
            for (owner, data) in additions where try restored.containsAddedLocation(owner, data: data) { throw MenuBarVisibilityError.rollback }
            let restoredStates = restored.states
            guard selected.allSatisfy({ restoredStates[$0.key] == $0.value }) else { throw MenuBarVisibilityError.rollback }
        }
        try storage.saveJournal(originals.filter { !targets.contains($0.key) }) }
}
final class NativeMenuBarVisibilityStorage: MenuBarVisibilityStorage {
    // Production addresses the explicit container and domain. A denied absolute-path write can appear successful in the local cache.
    enum Transport { case command, direct, container, suiteRefresh }
    static let configuration = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
        "Library/Group Containers/group.com.apple.controlcenter/Library/Preferences/group.com.apple.controlcenter.plist")
    private let configurationURL: URL; private let folder: URL; private let transport: Transport
    init(configuration: URL = NativeMenuBarVisibilityStorage.configuration,
         folder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Hasp/MenuBar"),
         transport: Transport = .container) {
        precondition(transport != .container || configuration == Self.configuration, "An isolated test domain must select a non-container transport")
        configurationURL = configuration; self.folder = folder; self.transport = transport }
    private var journalURL: URL { folder.appendingPathComponent("visibility-restore-v1.json") }
    fileprivate func waitForRestoredLocations() {
        if transport == .container { Thread.sleep(forTimeInterval: Self.restoreGrace) }
    }
    static let restoreGrace = 1.3
    /// Use a monotonic deadline so AX time counts toward the existing grace period.
    static func waitForVisibility(_ parents: Set<String>, read: () -> MenuBarCensus.NativeRenderedMenu?,
                                  now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                                  sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:)) -> Bool {
        let deadline = now() + restoreGrace
        var previous: MenuBarCensus.NativeRenderedMenu?
        var count = 0, since = now()
        while now() < deadline {
            let sample = read()
            let time = now()
            if let sample, !parents.isEmpty, parents.isSubset(of: sample.owners), !sample.renderedPIDs.isEmpty {
                if previous?.owners != sample.owners || previous?.renderedPIDs != sample.renderedPIDs {
                    count = 0
                    since = time
                }
                count += 1
                if count >= 3, time - since >= 0.12, time < deadline { return true }
                previous = sample
            } else {
                // A transient AX gap invalidates the whole streak, not the remaining deadline.
                previous = nil
                count = 0
            }
            sleep(max(0, min(0.04, deadline - now())))
        }
        let remaining = deadline - now()
        if remaining > 0 { sleep(remaining) }
        return false
    }
    func read() throws -> Data { try load().data }
    fileprivate func load() throws -> (data: Data, parsed: MenuBarVisibilityRecords) {
        // A denied export can silently return an empty domain.
        let fd = open(configurationURL.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw MenuBarVisibilityError.access }
        var byte: UInt8 = 0
        let count = Darwin.read(fd, &byte, 1)
        guard close(fd) == 0, count == 1 else { throw MenuBarVisibilityError.access }
        let records: Data
        if transport == .direct || transport == .suiteRefresh {
            let domain = configurationURL.deletingPathExtension().path as CFString
            guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost),
                  let data = CFPreferencesCopyValue("trackedApplications" as CFString, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Data
            else { throw MenuBarVisibilityError.command }
            records = data
        } else {
            let export = try transfer("export")
            guard let outer = try PropertyListSerialization.propertyList(from: export, format: nil) as? [String: Any],
                  let data = outer["trackedApplications"] as? Data else { throw MenuBarVisibilityError.format }
            records = data
        }
        return (records, try MenuBarVisibilityRecords(data: records))
    }
    func write(_ records: Data) throws {
        _ = try MenuBarVisibilityRecords(data: records)
        try writeValidated(records)
    }
    fileprivate func writeValidated(_ records: Data) throws {
        guard records.count <= 48 * 1024 else { throw MenuBarVisibilityError.format }
        if transport == .direct || transport == .suiteRefresh { let domain = configurationURL.deletingPathExtension().path as CFString
            CFPreferencesSetValue("trackedApplications" as CFString, records as CFData, domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            guard CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else { throw MenuBarVisibilityError.command }
            if transport == .suiteRefresh { _ = CFPreferencesAppSynchronize("group.com.apple.controlcenter" as CFString) }; return }
        // A one-key import uses defaults’ native batch refresh and leaves unrelated preference keys alone.
        let data = try PropertyListSerialization.data(fromPropertyList: ["trackedApplications": records], format: .binary, options: 0)
        _ = try transfer("import", input: data)
    }
    private func transfer(_ operation: String, input: Data? = nil) throws -> Data {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let group = "group.com.apple.controlcenter", process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        process.arguments = transport == .container ? ["-container", group, operation, group, "-"]
            : [operation, configurationURL.deletingPathExtension().path, "-"]
        process.standardError = FileHandle.nullDevice
        if input != nil {
            process.standardInput = pipe
            process.standardOutput = FileHandle.nullDevice
            guard fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw MenuBarVisibilityError.command }
        } else {
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = pipe
        }
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        // Pump the only active pipe concurrently so a full pipe cannot block the watchdog.
        let output = Mutex<Data?>(nil), io = DispatchGroup()
        DispatchQueue.global(qos: .userInitiated).async(group: io) {
            do {
                let data: Data
                if let input {
                    defer { try? pipe.fileHandleForWriting.close() }
                    try pipe.fileHandleForWriting.write(contentsOf: input)
                    data = Data()
                } else { data = try pipe.fileHandleForReading.readToEnd() ?? Data() }
                output.withLock { $0 = data }
            } catch { return }
        }
        let deadline = DispatchTime.now() + 3
        if finished.wait(timeout: deadline) == .timedOut {
            process.terminate()
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
            throw MenuBarVisibilityError.command
        }
        guard io.wait(timeout: deadline) == .success, process.terminationStatus == 0,
              let data = output.withLock({ $0 }) else { throw MenuBarVisibilityError.command }
        return data
    }
    private struct Recovery: Codable { var flags: [String: Bool]; var locations: [String: Data] }
    private func recovery() throws -> Recovery {
        guard FileManager.default.fileExists(atPath: journalURL.path) else { return Recovery(flags: [:], locations: [:]) }
        let data = try Data(contentsOf: journalURL), decoder = JSONDecoder()
        let result: Recovery
        if let legacy = try? decoder.decode([String: Bool].self, from: data) { result = Recovery(flags: legacy, locations: [:]) }
        else { result = try decoder.decode(Recovery.self, from: data) }
        guard result.flags.allSatisfy({ MenuBarVisibilityTransaction.mayHide($0.key) && $0.value }),
              Set(result.locations.keys).isSubset(of: result.flags.keys) else { throw MenuBarVisibilityError.format }
        return result
    }
    func journal() throws -> [String: Bool] { try recovery().flags }
    func addedLocations() throws -> [String: Data] { try recovery().locations }
    func saveJournal(_ originals: [String: Bool]) throws { try stageLocations([:], originals: originals) }
    func stageLocations(_ additions: [String: Data], originals: [String: Bool]) throws {
        var locations = try addedLocations().filter { originals[$0.key] != nil }
        locations.merge(additions) { old, _ in old }
        let encoder = JSONEncoder()
        let data = try locations.isEmpty ? encoder.encode(originals) : encoder.encode(Recovery(flags: originals, locations: locations))
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: journalURL, options: .atomic)
    }
    func saveAttempt(_ report: [String: Any]) { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) else { return }
        try? data.write(to: folder.appendingPathComponent("last-fold-attempt.json"), options: .atomic) }
    func lastAttempt() -> [String: Any]? { guard let data = try? Data(contentsOf: folder.appendingPathComponent("last-fold-attempt.json")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
}
// MARK: - SystemMenuVisibility
protocol SystemMenuPreferenceStorage {
    func value(_ item: SystemMenuVisibility.Item) -> Any?
    func write(_ item: SystemMenuVisibility.Item, _ value: Any?) throws
}
struct NativeSystemMenuPreferences: SystemMenuPreferenceStorage {
    func value(_ item: SystemMenuVisibility.Item) -> Any? { CFPreferencesSynchronize(item.domain as CFString, kCFPreferencesCurrentUser,
                                 item.currentHost ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost)
        return CFPreferencesCopyValue(item.key as CFString, item.domain as CFString, kCFPreferencesCurrentUser, item.currentHost ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost) }
    func write(_ item: SystemMenuVisibility.Item, _ value: Any?) throws { let host = item.currentHost ? kCFPreferencesCurrentHost : kCFPreferencesAnyHost
        CFPreferencesSetValue(item.key as CFString, value as CFPropertyList?, item.domain as CFString, kCFPreferencesCurrentUser, host)
        guard CFPreferencesSynchronize(item.domain as CFString, kCFPreferencesCurrentUser, host) else { throw MenuBarVisibilityError.command } }
}
/// System status items use visibility preferences independent of input sources, search shortcuts, services, and indexes.
final class SystemMenuVisibility {
    enum Item: String, Codable, CaseIterable {
        case input, search
        var owner: String { self == .input ? "com.apple.TextInputMenuAgent" : "com.apple.campo" }; var owners: Set<String> { self == .input ? [owner] : [owner, "com.apple.Spotlight"] }
        var domain: String { self == .input ? "com.apple.TextInputMenu" : "com.apple.Spotlight" }; var key: String { self == .input ? "visible" : "MenuItemHidden" }
        var currentHost: Bool { self == .search }; var hidden: Bool { self == .search } }
    struct Original: Codable, Equatable {
        var item: Item; var value: Data? }
    static func manages(_ owner: String) -> Bool { Item.allCases.contains { $0.owners.contains(owner) } }
    static func isFoldTarget(_ owner: String) -> Bool { MenuBarVisibilityTransaction.mayHide(owner) || manages(owner) }
    private let journalURL: URL; private let preferences: any SystemMenuPreferenceStorage
    init(folder: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Hasp/MenuBar"),
         preferences: any SystemMenuPreferenceStorage = NativeSystemMenuPreferences()) {
        journalURL = folder.appendingPathComponent("system-visibility-restore-v1.json"); self.preferences = preferences }
    private func value(_ item: Item) -> Any? { preferences.value(item) }
    private func write(_ item: Item, _ value: Any?) throws { try preferences.write(item, value) }
    func snapshot() throws -> [Original] { try snapshot(Item.allCases) }
    private func snapshot(_ items: [Item]) throws -> [Original] { try items.map { item in Original(item: item, value: try value(item).map {
                try PropertyListSerialization.data(fromPropertyList: ["value": $0], format: .binary, options: 0) }) } }
    func journal() throws -> [Original] { guard FileManager.default.fileExists(atPath: journalURL.path) else { return [] }
        let originals = try JSONDecoder().decode([Original].self, from: Data(contentsOf: journalURL))
        guard Set(originals.map(\.item)).count == originals.count else { throw MenuBarVisibilityError.format }
        // Validate every original before any restoration writes.
        for original in originals { _ = try decoded(original) }; return originals }
    private func decoded(_ original: Original) throws -> Any? { guard let data = original.value else { return nil }
        guard let dict = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], let value = dict["value"] as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() || CFGetTypeID(value) == CFNumberGetTypeID() else { throw MenuBarVisibilityError.format }; return value }
    struct PreparedFold {
        let originals: [Original]
        let newItems: Set<Item>
        var needsSave: Bool { !newItems.isEmpty }
    }
    func prepare(owners: Set<String>) throws -> PreparedFold { try prepare(owners: owners, previous: journal()) }
    private func prepare(owners: Set<String>, previous: [Original]) throws -> PreparedFold {
        let existing = Set(previous.map(\.item))
        let added = Item.allCases.filter { !$0.owners.isDisjoint(with: owners) && !existing.contains($0) }
        let fresh = try snapshot(added)
        for original in fresh { _ = try decoded(original) }
        return PreparedFold(originals: previous + fresh, newItems: Set(added))
    }
    func stage(_ plan: PreparedFold) throws { guard plan.needsSave else { return }
        try FileManager.default.createDirectory(at: journalURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(plan.originals).write(to: journalURL, options: .atomic) }
    func commit(_ plan: PreparedFold) throws {
        for original in plan.originals {
            // Only this batch's originals are fresh. Earlier journal entries may
            // already be hidden. Always verify against live preferences afterward.
            let current = plan.newItems.contains(original.item) ? try decoded(original) : value(original.item)
            if (current as? NSNumber)?.boolValue != original.item.hidden { try write(original.item, original.item.hidden) }
        }
    }
    func verify(_ plan: PreparedFold) throws {
        guard plan.originals.allSatisfy({ (value($0.item) as? NSNumber)?.boolValue == $0.item.hidden }) else { throw MenuBarVisibilityError.confirmation } }
    func fold(owners: Set<String>) throws { let plan = try prepare(owners: owners)
        try stage(plan); try commit(plan); try verify(plan) }
    func extend(owners: Set<String>) throws { let previous = try journal()
        let plan = try prepare(owners: owners, previous: previous); let added = plan.newItems
        guard !added.isEmpty else { return }; try stage(plan)
        do { try commit(plan); try verify(plan) } catch { try? restore(items: added); throw error } }
    func restore(items: Set<Item>) throws { guard !items.isEmpty else { return }
        let originals = try journal(); let targets = originals.filter { items.contains($0.item) }
        guard !targets.isEmpty else { return }
        for original in targets { try write(original.item, decoded(original)) }
        for original in targets { let expected = try decoded(original) as? NSNumber; let actual = value(original.item) as? NSNumber
            guard actual == expected else { throw MenuBarVisibilityError.rollback } }; let remaining = originals.filter { !items.contains($0.item) }
        if remaining.isEmpty { try FileManager.default.removeItem(at: journalURL) } else { try JSONEncoder().encode(remaining).write(to: journalURL, options: .atomic) } }
    func restore() throws { try restore(items: Set(Item.allCases)) }
}
// MARK: - ModernMenuBarFold
/// Resolve helper aliases through enclosing bundles. Similar bundle identifiers can belong to unrelated apps.
private final class MenuBarOwnerApplications {
    private struct Cached {
        let urls: Set<URL>, root: String?, expiry: ContinuousClock.Instant
    }
    private static let cache = Mutex<[String: Cached]>([:])
    private lazy var runningByID: [String: Set<URL>] = {
        var result = [String: Set<URL>]()
        for app in NSWorkspace.shared.runningApplications {
            if let id = app.bundleIdentifier, let url = app.bundleURL { result[id, default: []].insert(url) }
        }
        return result
    }()
    private var resolved: [String: String] = [:]; private var checked = Set<String>()
    func identity(_ identifier: String) -> String? { guard checked.insert(identifier).inserted else { return resolved[identifier] }
        let running = runningByID[identifier] ?? [], now = ContinuousClock.now
        if let hit = Self.cache.withLock({ $0[identifier] }), hit.expiry > now, hit.urls == running {
            resolved[identifier] = hit.root
            return hit.root
        }
        let urls = running.isEmpty ? [NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier)].compactMap { $0 } : Array(running)
        let roots = Set(urls.compactMap { url -> String? in guard Bundle(url: url)?.bundleIdentifier == identifier else { return nil }
            var ancestor = url.resolvingSymlinksInPath().standardizedFileURL; var root: URL?
            while ancestor.path != "/" { if ancestor.pathExtension == "app", Bundle(url: ancestor)?.bundleIdentifier != nil { root = ancestor }
                ancestor.deleteLastPathComponent() }; return root?.path })
        let root = roots.count == 1 ? roots.first : nil
        Self.cache.withLock { cache in
            if cache.count >= 1024 { cache.removeAll(keepingCapacity: true) }
            cache[identifier] = Cached(urls: running, root: root, expiry: now + .seconds(60))
        }
        resolved[identifier] = root
        return root
    }
}
struct MenuBarLayoutFailure: ExpressibleByStringLiteral {
    var message: String; var stillFolded: Bool = false; var opensPermissions: Bool = false
    init(_ message: String, stillFolded: Bool = false, opensPermissions: Bool = false) { self.message = message
        self.stillFolded = stillFolded; self.opensPermissions = opensPermissions }
    init(stringLiteral value: String) { message = value }
}
/// One serial worker processes fold, restore, and verification in request order. The model generation-checks callbacks.
final class ModernMenuBarFold: @unchecked Sendable {
    static let shared = ModernMenuBarFold(); private static let log = Logger(subsystem: "app.hasp.menu", category: "NativeFold")
    private let queue = DispatchQueue(label: "app.hasp.native-menu-visibility", qos: .userInitiated)
    private let storage = NativeMenuBarVisibilityStorage(); private let cachedIcons = Mutex<[MenuBarIcon]>([])
    private var fallbackSkippedOwners: Set<String> = [] // confined to queue, one fold session
    func completeIcons(_ live: [MenuBarIcon]) -> [MenuBarIcon] { let cached = cachedIcons.withLock { $0 }; let liveIDs = Set(live.map(\.id))
        return (live + cached.filter { !liveIDs.contains($0.id) && $0.target.map { NSRunningApplication(processIdentifier: $0.pid)?.isTerminated == false } == true
        }).sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending } }
    private func cache(_ candidates: [MenuBarIcon]) { cachedIcons.withLock { icons in var known = Set(icons.map(\.id)); icons += candidates.filter { known.insert($0.id).inserted } } }
    // MenuBarAgent may not expose its complete AX tree immediately after launch.
    static func stableMenu(read: () -> MenuBarCensus.NativeRenderedMenu?,
                           wait: () -> Void = { Thread.sleep(forTimeInterval: 0.012) }) throws -> MenuBarCensus.NativeRenderedMenu {
        let deadline = ContinuousClock.now + .milliseconds(1500)
        var last: MenuBarCensus.NativeRenderedMenu?
        for _ in 0..<126 {
            let sample = read()
            if let sample, !sample.owners.isEmpty, sample.owners == last?.owners,
               sample.renderedPIDs == last?.renderedPIDs { return sample }
            last = sample
            guard ContinuousClock.now + .milliseconds(12) <= deadline else { break }
            wait()
        }
        throw MenuBarVisibilityError.unreadableLayout
    }
    struct Timings: Sendable {
        var phases: [String: Double] = [:]
        var visibilityReads = 0
        var unreadable = 0
    }
    private let timings = Mutex(Timings())
    func takeTimings() -> Timings { timings.withLock { value in defer { value = Timings() }; return value } }
    static func confirmationInterval(elapsedMs: Double, allStillVisible: Bool) -> TimeInterval {
        if allStillVisible && elapsedMs < 500 { return 0.05 }
        return elapsedMs < 100 ? 0.005 : elapsedMs < 400 ? 0.01 : 0.02
    }
    @MainActor func apply(_ folded: Bool, icons: [MenuBarIcon], pinnedKeys: Set<String> = [],
                          completion: @escaping @MainActor @Sendable (MenuBarLayoutFailure?) -> Void) {
        let strips = MenuBarCensus.screenStrips()
        let enqueued = DispatchTime.now().uptimeNanoseconds
        queue.async { [self] in var failure: MenuBarLayoutFailure?
            var metrics = Timings(), last = enqueued
            func mark(_ name: String) {
                let time = DispatchTime.now().uptimeNanoseconds
                metrics.phases[name] = Double(time - last) / 1_000_000
                last = time
            }
            mark("queue")
            fallbackSkippedOwners.removeAll()
            var attempt: [String: Any] = ["at": Date().timeIntervalSince1970, "transport": "single-key-import"]; var samples = [[String: Any]]()
            let transaction = MenuBarVisibilityTransaction(storage: storage, awaitLocations: folded ? nil : { parents in
                mark("restoreFlags")
                let visible = NativeMenuBarVisibilityStorage.waitForVisibility(parents) {
                    let sample = MenuBarCensus.nativeRenderedMenu(strips: strips)
                    metrics.visibilityReads += 1
                    if sample == nil { metrics.unreadable += 1 }
                    return sample
                }
                mark(visible ? "stableVisibility" : "conservativeWait")
            })
            let system = SystemMenuVisibility()
            func restoreAll() throws { var failed = false
                do { try transaction.restore() } catch { failed = true }
                mark("finishAppRestore")
                do { try system.restore() } catch { failed = true }
                mark("restoreSystem")
                MenuBarPrefs.show()
                mark("restoreModules")
                if failed { throw MenuBarVisibilityError.rollback } }
            do {
                if folded {
                    guard MenuBarCensus.isTrusted else { throw MenuBarVisibilityError.unreadableLayout }
                    let pinnedThirdParty = MenuBarPinKey.thirdPartyOwners(in: pinnedKeys)
                    let pinnedSystemOwners = MenuBarPinKey.systemVisibilityOwners(in: pinnedKeys); let pinnedModules = MenuBarPinKey.systemModules(in: pinnedKeys)
                    // The panel snapshot can predate a status item or omit an item rendered on an inactive display.
                    let rendered = try Self.stableMenu { MenuBarCensus.nativeRenderedMenu(strips: strips) }
                    mark("initialAX")
                    let source = completeIcons(icons.isEmpty ? MenuBarCensus.thirdPartyIcons(renderedPIDs: rendered.renderedPIDs) : icons)
                    let candidates = source.filter { $0.target != nil && !$0.id.hasPrefix("system.") }
                    let allOwners = Set(candidates.compactMap(\.target?.bundleIdentifier)).union(rendered.owners)
                    let owners = allOwners.filter(MenuBarVisibilityTransaction.mayHide).subtracting(pinnedThirdParty)
                    let systemOwners = allOwners.filter(SystemMenuVisibility.manages).subtracting(pinnedSystemOwners)
                    attempt["systemOwners"] = systemOwners.sorted(); attempt["pinnedKeys"] = pinnedKeys.sorted()
                    cache(candidates); let started = DispatchTime.now().uptimeNanoseconds
                    func elapsed() -> Double { Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000 }
                    mark("candidates")
                    let applications = MenuBarOwnerApplications()
                    let appPlan = try transaction.prepare(owners: Set(owners), excluded: pinnedThirdParty, rendered: rendered.owners, applicationIdentity: applications.identity)
                    mark("prepareApps")
                    attempt["supplementedOwners"] = appPlan.additions.keys.sorted()
                    let expected = appPlan.targetOwners.union(systemOwners); attempt["targetCount"] = expected.count
                    attempt["targetOwners"] = expected.sorted(); attempt["skippedOwners"] = appPlan.skippedOwners.sorted()
                    let systemPlan = try system.prepare(owners: Set(systemOwners)); let modulePlan = try MenuBarPrefs.prepareHide(excluding: pinnedModules)
                    mark("prepareSystemAndModules")
                    attempt["prepareMs"] = elapsed(); let submitStart = elapsed()
                    try MenuBarFoldBatch.run([
                        .init(stage: { try transaction.stage(appPlan) },
                              commit: { try transaction.commit(appPlan); attempt["appsSubmittedMs"] = elapsed(); mark("submitApps") },
                              verify: { try transaction.verify(appPlan) }),
                        .init(stage: { try system.stage(systemPlan) },
                              commit: { try system.commit(systemPlan); attempt["inputSearchSubmittedMs"] = elapsed(); mark("submitSystem") },
                              verify: { try system.verify(systemPlan) }),
                        .init(stage: { mark("stage") }, commit: { MenuBarPrefs.commitHide(modulePlan); attempt["modulesSubmittedMs"] = elapsed(); mark("submitModules") }, verify: {})
                    ]) { let submitted = attempt["modulesSubmittedMs"] as? Double ?? elapsed()
                        attempt["submitMs"] = submitted - submitStart; attempt["readbackMs"] = elapsed() - submitted
                        mark("readback")
                        let verifyStart = elapsed(); let deadline = Date().addingTimeInterval(3); var hidden: Bool?
                        var residual = Set<String>(), stableSince = verifyStart
                        repeat {
                            if let visible = MenuBarCensus.nativeRenderedOwners(strips: strips) {
                                let remaining = expected.intersection(visible)
                                if remaining != residual { residual = remaining; stableSince = elapsed() }
                                hidden = remaining.isEmpty; samples.append(["readable": true, "remainingOwners": remaining.sorted(), "elapsedMs": elapsed()])
                                if hidden == true { break } } else { hidden = nil; residual.removeAll(); samples.append(["readable": false, "elapsedMs": elapsed()]) }
                            // Keep the first AX read immediate. Poll less only while no target has moved.
                            Thread.sleep(forTimeInterval: Self.confirmationInterval(
                                elapsedMs: elapsed() - verifyStart, allStillVisible: hidden == false && residual == expected))
                        } while Date() < deadline; attempt["visualConfirmationMs"] = elapsed() - verifyStart
                        guard let hidden else { throw MenuBarVisibilityError.unreadableLayout }
                        if !hidden {
                            let before = rendered.owners
                            let skipped = try transaction.restoreResidualGroup(appPlan, expected: expected, before: before,
                                remaining: residual, stableMs: elapsed() - stableSince, applicationIdentity: applications.identity)
                            let eligible = expected.subtracting(skipped)
                            let restoreDeadline = Date().addingTimeInterval(3)
                            while true {
                                guard let visible = MenuBarCensus.nativeRenderedOwners(strips: strips) else {
                                    throw MenuBarVisibilityError.unreadableLayout }
                                guard visible.isDisjoint(with: eligible) else { throw MenuBarVisibilityError.layout }
                                if visible.intersection(skipped) == before.intersection(skipped) { break }
                                guard Date() < restoreDeadline else { throw MenuBarVisibilityError.layout }
                                Thread.sleep(forTimeInterval: 0.02)
                            }
                            fallbackSkippedOwners = skipped
                            attempt["fallbackSkippedOwners"] = skipped.sorted()
                            attempt["skippedOwners"] = appPlan.skippedOwners.union(skipped).sorted()
                            attempt["targetCount"] = eligible.count; attempt["targetOwners"] = eligible.sorted()
                        } }
                    mark("confirmLayout")
                    attempt["totalMs"] = elapsed()
                } else { try restoreAll(); cachedIcons.withLock { $0.removeAll() } }
            } catch {
                var failureError = error
                if folded { do { try restoreAll() } catch { failureError = MenuBarVisibilityError.rollback } }
                Self.log.error("Native menu operation failed: folded=\(folded, privacy: .public) reason=\(failureError.localizedDescription, privacy: .public)")
                let pending = (try? storage.journal().isEmpty) != true || (try? system.journal().isEmpty) != true
                if !pending { cachedIcons.withLock { $0.removeAll() } }
                let opensPermissions = (failureError as? MenuBarVisibilityError)?.opensPermissions == true
                failure = MenuBarLayoutFailure(failureError.localizedDescription, stillFolded: pending, opensPermissions: opensPermissions) }
            if folded { attempt["samples"] = samples; attempt["succeeded"] = failure == nil
                if let failure { attempt["failure"] = failure.message; attempt["recoveryPending"] = failure.stillFolded }
                storage.saveAttempt(attempt) }
            mark("finalize")
            timings.withLock { $0 = metrics }
            DispatchQueue.main.async { completion(failure) } } }
    /// Fold newly appeared icons on the same serial worker. Failed extensions preserve existing folds. The caller retries pending owners.
    @MainActor func extend(icons: [MenuBarIcon], pinnedKeys: Set<String> = [], completion: @escaping @MainActor @Sendable (Bool, Set<String>) -> Void) {
        let strips = MenuBarCensus.screenStrips()
        queue.async { [self] in
            do { let transaction = MenuBarVisibilityTransaction(storage: storage)
                let pinnedThirdParty = MenuBarPinKey.thirdPartyOwners(in: pinnedKeys).union(fallbackSkippedOwners)
                let candidates = icons.filter { $0.target != nil && !$0.id.hasPrefix("system.") }; let rendered = MenuBarCensus.nativeRenderedOwners(strips: strips) ?? []
                let owners = Set(candidates.compactMap(\.target?.bundleIdentifier)).union(rendered).filter(MenuBarVisibilityTransaction.mayHide).subtracting(pinnedThirdParty)
                guard !owners.isEmpty else { DispatchQueue.main.async { completion(true, []) }
                    return }
                let applications = MenuBarOwnerApplications()
                let outcome = try transaction.extend(owners: owners, excluded: pinnedThirdParty, rendered: rendered, applicationIdentity: applications.identity)
                if !outcome.hidden.isEmpty { cache(candidates) }; let skipped = outcome.skipped.sorted().joined(separator: ",")
                Self.log.info("Extended fold: hidden=\(outcome.hidden.count) pending=\(outcome.pending.count) skipped=\(skipped, privacy: .public)")
                DispatchQueue.main.async { completion(true, outcome.pending) } } catch {
                // Keep the existing fold untouched; report failure without reverting anything that was already hidden.
                Self.log.error("Extending the fold failed: reason=\(error.localizedDescription, privacy: .public)"); DispatchQueue.main.async { completion(false, []) } } } }
    @MainActor func updatePin(key: String, pinned: Bool, pinnedKeys: Set<String>, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        let strips = MenuBarCensus.screenStrips()
        queue.async { [self] in var ok = true
            do {
                if let module = MenuBarPinKey.systemModule(from: key) {
                    if pinned { MenuBarPrefs.restore(module: module) } else if !MenuBarPinKey.systemModules(in: pinnedKeys).contains(module) {
                        MenuBarPrefs.hide(module: module) }
                } else if let owner = MenuBarPinKey.ownerBundle(from: key) {
                    if SystemMenuVisibility.manages(owner) {
                        let items = Set(SystemMenuVisibility.Item.allCases.filter { $0.owners.contains(owner) }); let system = SystemMenuVisibility()
                        if pinned { try system.restore(items: items) }
                        else { try system.extend(owners: MenuBarPinKey.unpinnedSystemOwners(items, pinnedKeys: pinnedKeys)) }
                    } else if MenuBarVisibilityTransaction.mayHide(owner) {
                        let transaction = MenuBarVisibilityTransaction(storage: storage); let applications = MenuBarOwnerApplications()
                        if pinned { try transaction.restore(owners: [owner], applicationIdentity: applications.identity)
                        } else { let pinnedThirdParty = MenuBarPinKey.thirdPartyOwners(in: pinnedKeys).union(fallbackSkippedOwners)
                            _ = try transaction.extend(owners: [owner], excluded: pinnedThirdParty, rendered: MenuBarCensus.nativeRenderedOwners(strips: strips) ?? [], applicationIdentity: applications.identity) } } } } catch {
                Self.log.error("Updating pin failed: key=\(key, privacy: .public) pinned=\(pinned, privacy: .public) reason=\(error.localizedDescription, privacy: .public)")
                ok = false
            }
            DispatchQueue.main.async { completion(ok) } } }
    static func inspectConfiguration(itemOwners: Set<String> = []) -> [String: Any] { let storage = NativeMenuBarVisibilityStorage(); let pending = (try? storage.journal().count) ?? -1
        do { let records = try storage.load().parsed; var result: [String: Any] = ["configurationReady": true, "trackedApplicationCount": records.states.count,
                    "records": records.diagnosticRows, "pendingRestoreCount": pending, "nativeFoldInteractionVerified": false]
            result["pendingSystemRestoreCount"] = (try? SystemMenuVisibility().journal().count) ?? -1; result["transport"] = "explicit-controlcenter-container"
            if let attempt = storage.lastAttempt() { result["lastFoldAttempt"] = attempt }; let applications = MenuBarOwnerApplications()
            let mapping = records.resolve(itemOwners, applicationIdentity: applications.identity); result["controllingOwners"] = mapping.controls.sorted()
            result["skippedOwners"] = itemOwners.intersection(mapping.conflicts).sorted(); result["unmappedOwners"] = mapping.unmapped.sorted()
            result["ownerMappingReady"] = mapping.unmapped.isEmpty; return result } catch {
            return ["configurationReady": false, "reason": error.localizedDescription, "pendingRestoreCount": pending, "nativeFoldInteractionVerified": false] } }
}
