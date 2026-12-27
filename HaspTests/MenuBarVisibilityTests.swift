import Foundation

final class VisibilityFixture: MenuBarVisibilityStorage {
    var data: Data
    var originals: [String: Bool] = [:]
    var writes = 0
    var locations: [String: Data] = [:]
    var failWriteNumber: Int?
    var readDenied = false
    var saveDenied = false
    var writeFailures = 0
    var ignoreWrite = false
    var applyThenFailWrite = false
    var failAfterNextWrite = false
    init(_ data: Data) { self.data = data }
    func read() throws -> Data {
        if readDenied { throw MenuBarVisibilityError.access }
        return data
    }
    func write(_ records: Data) throws {
        writes += 1
        if writes == failWriteNumber { throw MenuBarVisibilityError.command }
        if writeFailures > 0 { writeFailures -= 1; throw MenuBarVisibilityError.command }
        if !ignoreWrite { data = records }
        if failAfterNextWrite { failAfterNextWrite = false; throw MenuBarVisibilityError.command }
        if applyThenFailWrite {
            applyThenFailWrite = false
            ignoreWrite = true
            throw MenuBarVisibilityError.command
        }
    }
    func journal() throws -> [String: Bool] { originals }
    func addedLocations() throws -> [String: Data] { locations }
    func stageLocations(_ additions: [String: Data], originals: [String: Bool]) throws {
        try saveJournal(originals)
        locations.merge(additions) { old, _ in old }
    }
    func saveJournal(_ value: [String: Bool]) throws {
        if saveDenied { throw MenuBarVisibilityError.save }
        originals = value
        locations = locations.filter { value[$0.key] != nil }
    }
    var states: [String: Bool] { try! MenuBarVisibilityRecords(data: data).states }
}

@main enum MenuBarVisibilityTests {
    static func pack(_ value: Any) throws -> Data { try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0) }
    static func key(_ owner: String) -> [String: Any] { ["bundle": ["_0": owner]] }
    static func fails(_ body: () throws -> Void, _ error: MenuBarVisibilityError) {
        do { try body(); preconditionFailure("Expected \(error)") }
        catch let actual as MenuBarVisibilityError { precondition(String(describing: actual) == String(describing: error)) }
        catch { preconditionFailure("Unexpected \(error)") }
    }
    static func testParentLocation(_ folder: URL) throws {
        let parent = "org.example.parent", child = "org.example.helper"
        let location: [String: Any] = ["bundle": ["_0": parent], "opaque": 17]
        let config = folder.appendingPathComponent("app.hasp.location-test.plist")
        let support = folder.appendingPathComponent("location-support")
        func storage() -> NativeMenuBarVisibilityStorage {
            NativeMenuBarVisibilityStorage(configuration: config, folder: support, transport: .command)
        }
        func records(_ items: [[String: Any]], allowed: Bool = true) throws -> Data {
            try pack([key(parent), ["isAllowed": allowed, "location": location, "menuItemLocations": items] as [String: Any]])
        }
        let initial = try records([key(child)])
        try pack(["trackedApplications": initial]).write(to: config)
        let store = storage(), transaction = MenuBarVisibilityTransaction(storage: store)
        let owners: Set<String> = [parent, child]
        func plan(_ requested: Set<String>, _ visible: Set<String>) throws -> MenuBarVisibilityTransaction.PreparedFold {
            try transaction.prepare(owners: requested, rendered: visible, applicationIdentity: { _ in "one.app" })
        }
        precondition(try! plan([child], owners).additions.isEmpty)
        precondition(try! plan(owners, [child]).additions.isEmpty)
        precondition(try! transaction.prepare(owners: owners, rendered: owners, applicationIdentity: { $0 }).additions.isEmpty)
        precondition(try! transaction.prepare(owners: owners, excluded: [child], rendered: owners, applicationIdentity: { _ in "one.app" }).additions.isEmpty)
        let fold = try plan(owners, owners)
        precondition(Set(fold.additions.keys) == [parent])
        try transaction.stage(fold)
        precondition(try! storage().addedLocations() == fold.additions)
        try transaction.commit(fold); try transaction.verify(fold)
        func rows(_ data: Data) throws -> NSArray {
            try PropertyListSerialization.propertyList(from: data, format: nil) as! NSArray
        }
        precondition(try! rows(store.read()) == rows(records([key(child), location], allowed: false)))
        // An incremental fold can introduce both a new switch and its missing parent.
        let previous = "org.previous"
        let incremental = VisibilityFixture(try pack([key(previous), ["isAllowed": true]] + (try rows(initial) as! [Any])))
        let incrementalEngine = MenuBarVisibilityTransaction(storage: incremental)
        try incrementalEngine.fold(owners: [previous], confirm: { true })
        let priorRows = try rows(incremental.data)
        func grow() throws -> MenuBarVisibilityTransaction.ExtendOutcome {
            try incrementalEngine.extend(owners: owners, rendered: owners, applicationIdentity: { _ in "same.app" })
        }
        incremental.failAfterNextWrite = true
        fails({ _ = try grow() }, .command)
        precondition(try! rows(incremental.data) == priorRows)
        precondition(incremental.originals == [previous: true] && incremental.locations.isEmpty)
        precondition(try! grow().hidden == [parent])
        precondition(incremental.locations == fold.additions && incremental.states[parent] == false)
        let unchanged = incremental.writes
        precondition(try! grow().hidden.isEmpty && incremental.writes == unchanged)
        try incrementalEngine.restore()
        precondition(incremental.states.values.allSatisfy { $0 } && incremental.locations.isEmpty)
        // Fail the cleanup write. The first write must already show the parent and child.
        let interrupted = VisibilityFixture(initial)
        var waited = false
        let engine = MenuBarVisibilityTransaction(storage: interrupted) { targets in
            precondition(targets == [parent] && interrupted.states[parent] == true)
            precondition(interrupted.locations == fold.additions && !interrupted.originals.isEmpty)
            waited = true
        }
        try engine.stage(fold); try engine.commit(fold)
        interrupted.failWriteNumber = interrupted.writes + 2
        fails({ try engine.restore() }, .command)
        precondition(waited)
        precondition(try! rows(interrupted.data) == rows(records([key(child), location])))
        precondition(interrupted.originals == [parent: true] && interrupted.locations == fold.additions)
        try MenuBarVisibilityTransaction(storage: interrupted).restore()
        precondition(try! rows(interrupted.data) == rows(initial))
        precondition(interrupted.originals.isEmpty && interrupted.locations.isEmpty)
        // Restart after an unrelated item joined the same switch. Only our exact insertion should disappear.
        let other = key("org.example.another")
        try store.write(records([key(child), location, other], allowed: false))
        try MenuBarVisibilityTransaction(storage: storage()).restore()
        precondition(try! rows(store.read()) == rows(records([key(child), other])))
        precondition(try! store.journal().isEmpty && store.addedLocations().isEmpty)
        try store.write(records([key(child), location]))
        let complete = try plan(owners, owners)
        precondition(complete.additions.isEmpty)
        try transaction.stage(complete); try transaction.commit(complete); try transaction.restore()
        precondition(try! rows(store.read()) == rows(records([key(child), location])))
    }
    static func testResidualGroup() throws {
        let fixture = VisibilityFixture(try pack([
            key("example.host"), ["isAllowed": true, "menuItemLocations": [key("example.child")]],
            key("example.child"), ["isAllowed": true], key("example.other"), ["isAllowed": true],
            key("example.userHidden"), ["isAllowed": false]
        ]))
        let transaction = MenuBarVisibilityTransaction(storage: fixture)
        let apps: Set<String> = ["example.host", "example.child", "example.alias", "example.other"]
        let expected = apps.union(["com.apple.campo"])
        func identity(_ name: String) -> String? { name == "example.alias" || name == "example.child" ? "shared" : nil }
        let plan = try transaction.prepare(owners: apps, applicationIdentity: identity)
        try transaction.stage(plan); try transaction.commit(plan); try transaction.verify(plan)
        func recover(_ remaining: Set<String>, _ stableMs: Double = 500, before: Set<String>? = nil) throws -> Set<String> {
            try transaction.restoreResidualGroup(plan, expected: expected, before: before ?? expected,
                                                 remaining: remaining, stableMs: stableMs, applicationIdentity: identity)
        }
        fails({ _ = try recover(["example.host"], 10) }, .layout)
        fails({ _ = try recover(["com.apple.campo"]) }, .layout)
        fails({ _ = try recover(apps) }, .layout)
        fails({ _ = try recover(["example.host"], before: ["example.host", "example.child", "example.alias"]) }, .layout)
        precondition(fixture.writes == 1)
        fixture.ignoreWrite = true
        fails({ _ = try recover(["example.host"]) }, .rollback)
        precondition(fixture.originals == plan.originals)
        fixture.ignoreWrite = false
        let skipped = try recover(["example.host"])
        precondition(skipped == ["example.host", "example.child", "example.alias"])
        precondition(fixture.originals == ["example.other": true] && fixture.states["example.other"] == false)
        precondition(fixture.states["example.host"] == true && fixture.states["example.child"] == true)
        let writes = fixture.writes
        _ = try transaction.extend(owners: apps, excluded: skipped, applicationIdentity: identity)
        precondition(fixture.writes == writes)
        try transaction.restore()
        precondition(fixture.states == plan.records.states && fixture.originals.isEmpty)
    }
    static func testColdMenu() throws {
        let partial = MenuBarCensus.NativeRenderedMenu(owners: ["a"], renderedPIDs: [1])
        let full = MenuBarCensus.NativeRenderedMenu(owners: ["a", "b"], renderedPIDs: [1, 2])
        var samples: [MenuBarCensus.NativeRenderedMenu?] = [nil, partial, nil, partial, full, full]
        let result = try ModernMenuBarFold.stableMenu(read: { samples.removeFirst() }, wait: {})
        precondition(result.owners == full.owners && samples.isEmpty)
        fails({ _ = try ModernMenuBarFold.stableMenu(read: { nil }, wait: {}) }, .unreadableLayout)
        var toggle = false
        fails({ _ = try ModernMenuBarFold.stableMenu(read: {
            toggle.toggle(); return toggle ? partial : full
        }, wait: {}) }, .unreadableLayout)
    }
    static func testVisibilityGate() {
        typealias Sample = MenuBarCensus.NativeRenderedMenu
        let helper = Sample(owners: ["helper"], renderedPIDs: [2])
        let parent = Sample(owners: ["parent", "helper"], renderedPIDs: [1, 2])
        let restarted = Sample(owners: parent.owners, renderedPIDs: [3, 2])
        func run(_ samples: [Sample?], required: Set<String> = ["parent"], early: Bool) -> Double {
            var clock = 0.0, index = 0
            let ok = NativeMenuBarVisibilityStorage.waitForVisibility(required, read: {
                defer { index += 1 }
                return samples[min(index, samples.count - 1)]
            }, now: { clock }, sleep: { clock += $0 })
            precondition(ok == early)
            precondition(early ? (0.12..<1.3).contains(clock) : clock >= 1.3)
            return clock
        }
        _ = run([helper], early: false)
        _ = run([parent], required: ["parent", "other"], early: false)
        _ = run([parent, parent, nil], early: false)
        precondition(run([parent, parent, nil, parent], early: true) >= 0.24)
        precondition(run([parent, nil, nil, parent], early: true) >= 0.24)
        var elapsed = 0.0, reads = 0
        let visible = NativeMenuBarVisibilityStorage.waitForVisibility(["parent"], read: {
            reads += 1
            return nil
        }, now: { elapsed }, sleep: { elapsed += $0 })
        precondition(!visible && elapsed == 1.3 && (32...33).contains(reads))
        precondition(ModernMenuBarFold.confirmationInterval(elapsedMs: 80, allStillVisible: true) == 0.05)
        precondition(ModernMenuBarFold.confirmationInterval(elapsedMs: 80, allStillVisible: false) == 0.005)
        precondition(ModernMenuBarFold.confirmationInterval(elapsedMs: 500, allStillVisible: true) == 0.02)
        _ = run([parent, helper], early: false)
        _ = run([parent], early: true)
        precondition(run([parent, parent, restarted, helper, parent], early: true) >= 0.28)
        precondition(run([parent, parent, restarted], early: true) >= 0.20)
    }
    static func main() throws {
        testVisibilityGate()
        try testColdMenu()
        try testResidualGroup()
        let rows: [Any] = [key("com.example.magpie"), ["isAllowed": true, "location": ["unknown": 6], "extra": "preserve"],
                           key("com.example.lark"), ["isAllowed": true],
                           key("com.example.user-hidden"), ["isAllowed": false],
                           ["future-kind": "opaque"], ["private-field": Data([1, 2, 3])]]
        let initial = try pack(rows)
        let codec = try MenuBarVisibilityRecords(data: initial)
        precondition(codec.states.count == 3 && codec.states["com.example.user-hidden"] == false)
        let changed = try codec.changing(["com.example.magpie": false, "com.example.new": false])
        let decoded = try PropertyListSerialization.propertyList(from: changed, format: nil) as! [Any]
        precondition((decoded[1] as! [String: Any])["extra"] as? String == "preserve")
        precondition((decoded[1] as! [String: Any])["location"] as! NSDictionary == ["unknown": 6] as NSDictionary)
        precondition(decoded[6] as! NSDictionary == rows[6] as! NSDictionary && decoded[7] as! NSDictionary == rows[7] as! NSDictionary)
        let changedStates = try MenuBarVisibilityRecords(data: changed).states
        precondition(changedStates["com.example.new"] == false)
        fails({ _ = try MenuBarVisibilityRecords(data: pack([key("x")])) }, .format)
        fails({ _ = try MenuBarVisibilityRecords(data: pack([key("x"), ["isAllowed": 1]])) }, .format)
        fails({ _ = try MenuBarVisibilityRecords(data: pack([key("x"), ["isAllowed": true], key("x"), ["isAllowed": false]])) }, .format)
        fails({ _ = try MenuBarVisibilityRecords(data: pack([key("x"), ["future": true]])) }, .format)

        let fixture = VisibilityFixture(initial)
        let engine = MenuBarVisibilityTransaction(storage: fixture)
        let owners: Set<String> = ["com.example.magpie", "com.example.lark", "com.example.user-hidden", "app.hasp.menu", "com.apple.controlcenter"]
        try engine.fold(owners: owners) {
            precondition(fixture.originals == ["com.example.magpie": true, "com.example.lark": true], "Save original state before hiding")
            precondition(fixture.states["com.example.magpie"] == false && fixture.states["com.example.lark"] == false)
            return true
        }
        precondition(fixture.writes == 1)
        try engine.fold(owners: owners, confirm: { true })
        precondition(fixture.writes == 1, "An unchanged fold must not rewrite native settings")
        // A concurrent unrelated native preference edit must survive restoration.
        fixture.data = try MenuBarVisibilityRecords(data: fixture.data).changing(["com.example.other": false])
        try MenuBarVisibilityTransaction(storage: fixture).restore() // Simulate relaunch/crash recovery.
        precondition(fixture.originals.isEmpty && fixture.states["com.example.magpie"] == true && fixture.states["com.example.lark"] == true)
        precondition(fixture.states["com.example.user-hidden"] == false && fixture.states["com.example.other"] == false)

        fixture.readDenied = true
        let writes = fixture.writes
        try engine.restore() // Nothing owned: OFF requires no protected read.
        fails({ try engine.fold(owners: owners, confirm: { preconditionFailure("Cannot confirm without access") }) }, .access)
        precondition(fixture.writes == writes && fixture.originals.isEmpty)
        fixture.readDenied = false; fixture.saveDenied = true
        fails({ try engine.fold(owners: owners, confirm: { true }) }, .save)
        precondition(fixture.writes == writes)
        fixture.saveDenied = false; fixture.writeFailures = 1
        fails({ try engine.fold(owners: owners, confirm: { true }) }, .command)
        precondition(fixture.originals.isEmpty && fixture.states["com.example.magpie"] == true)
        fixture.ignoreWrite = true
        fails({ try engine.fold(owners: owners, confirm: { preconditionFailure("Readback must precede AX confirmation") }) }, .confirmation)
        precondition(fixture.originals.isEmpty)
        fixture.ignoreWrite = false
        fails({ try engine.fold(owners: owners, confirm: { false }) }, .layout)
        precondition(fixture.states["com.example.magpie"] == true && fixture.originals.isEmpty)
        fails({ try engine.fold(owners: owners, confirm: { nil }) }, .unreadableLayout)
        precondition(fixture.states["com.example.lark"] == true && fixture.originals.isEmpty)

        fails({ try engine.fold(owners: owners, confirm: {
            fixture.writeFailures = 1
            return false
        }) }, .rollback)
        precondition(!fixture.originals.isEmpty && fixture.states["com.example.magpie"] == false, "Do not delete recovery records when restoring fails")
        try engine.restore()
        precondition(fixture.originals.isEmpty && fixture.states["com.example.magpie"] == true)
        let unknownWrites = fixture.writes
        fails({ try engine.fold(owners: ["com.example.untracked"], confirm: { preconditionFailure() }) }, .unmappedOwner)
        precondition(fixture.writes == unknownWrites && fixture.originals.isEmpty, "Do not invent untracked switches")
        fixture.data = try MenuBarVisibilityRecords(data: fixture.data).changing(["com.example.new": true])
        try engine.fold(owners: ["com.example.new"], confirm: { true })
        precondition(fixture.states["com.example.new"] == false)
        try engine.restore()
        precondition(fixture.states["com.example.new"] == true)
        let before = fixture.writes
        try engine.fold(owners: ["app.hasp.menu", "app.hasp.menu.helper", "com.apple.inputmethod"], confirm: { preconditionFailure() })
        precondition(fixture.writes == before && fixture.originals.isEmpty)

        // Real-device relationships: AX item owner != native preference key.
        // The old backend appended helper records, leaving these main switches
        // enabled. Its all-item confirmation then rolled the whole fold back.
        let pairs = [("com.electron.lark", "com.electron.lark.helper"),
                     ("com.microsoft.wdav", "com.microsoft.wdav.tray"),
                     ("com.work.pc.doubao", "com.work.pc.doubao.browser")]
        var helperRows: [Any] = []
        for (parent, helper) in pairs {
            helperRows += [key(parent), ["isAllowed": true, "location": key(parent), "menuItemLocations": [key(helper)], "opaque": "preserved"]]
            // Preserve and include duplicate references left by earlier versions.
            helperRows += [key(helper), ["isAllowed": true, "menuItemLocations": [key(helper)]]]
        }
        helperRows += [key("com.example.hidden"), ["isAllowed": false, "menuItemLocations": [key("com.example.hidden.helper")]]]
        let helperFixture = VisibilityFixture(try pack(helperRows))
        let helperEngine = MenuBarVisibilityTransaction(storage: helperFixture)
        let helperOwners = Set(pairs.map { $0.1 }).union(["com.example.hidden.helper"])
        let expectedControls = Set(pairs.flatMap { [$0.0, $0.1] }).union(["com.example.hidden"])
        let mapped = try MenuBarVisibilityRecords(data: helperFixture.data).resolve(helperOwners)
        precondition(mapped.controls == expectedControls && mapped.unmapped.isEmpty && mapped.conflicts.isEmpty)
        try helperEngine.fold(owners: helperOwners) {
            precondition(pairs.allSatisfy { helperFixture.states[$0.0] == false && helperFixture.states[$0.1] == false })
            precondition(helperFixture.originals.count == 6 && helperFixture.originals["com.example.hidden"] == nil)
            return true
        }
        precondition(helperFixture.states.count == 7, "Resolution must not append new native records")
        try helperEngine.restore()
        precondition(pairs.allSatisfy { helperFixture.states[$0.0] == true && helperFixture.states[$0.1] == true })
        precondition(helperFixture.states["com.example.hidden"] == false && helperFixture.originals.isEmpty)
        let protected = VisibilityFixture(try pack([key("ai.example.launcher"), ["isAllowed": true,
            "menuItemLocations": [key("app.hasp.menu"), key("com.example.helper")]]]))
        try MenuBarVisibilityTransaction(storage: protected).fold(owners: ["com.example.helper"], confirm: { preconditionFailure("Nothing eligible to confirm") })
        precondition(protected.writes == 0 && protected.originals.isEmpty, "A parent must never hide Hasp indirectly")
        // A stale or unobserved third-party member does not make its native
        // shared switch unsafe. Both records can affect the visible item.
        let staleSibling = VisibilityFixture(try pack([
            key("com.openai.codex"), ["isAllowed": true, "menuItemLocations": [key("com.openai.codex"), key("app.fulmar.island")]],
            key("app.fulmar.island"), ["isAllowed": true, "menuItemLocations": [key("app.fulmar.island")]],
        ]))
        let staleEngine = MenuBarVisibilityTransaction(storage: staleSibling)
        let expectedGroup: Set<String> = ["com.openai.codex", "app.fulmar.island"]
        let sharedPlan = try staleEngine.prepare(owners: ["com.openai.codex"])
        precondition(sharedPlan.controls == expectedGroup && sharedPlan.skippedOwners.isEmpty,
                     "The third-party shared switch and its overlapping record must fold together")
        try staleEngine.fold(owners: ["com.openai.codex"]) {
            precondition(staleSibling.states.values.allSatisfy { !$0 })
            return true
        }
        try staleEngine.restore()
        precondition(staleSibling.states.values.allSatisfy { $0 })
        let staleOutcome = try staleEngine.extend(owners: ["com.openai.codex"])
        precondition(staleOutcome.hidden == expectedGroup && staleOutcome.pending.isEmpty && staleOutcome.skipped.isEmpty)
        try staleEngine.restore()
        let shared = VisibilityFixture(try pack([key("com.example.parent"), ["isAllowed": true,
            "menuItemLocations": [key("com.example.a"), key("com.example.b")]]]))
        try MenuBarVisibilityTransaction(storage: shared).fold(owners: ["com.example.a"], confirm: { true })
        precondition(shared.originals == ["com.example.parent": true])
        try MenuBarVisibilityTransaction(storage: shared).restore()
        try MenuBarVisibilityTransaction(storage: shared).fold(owners: ["com.example.a", "com.example.b"], confirm: { true })
        precondition(shared.originals == ["com.example.parent": true])
        try MenuBarVisibilityTransaction(storage: shared).restore()
        // macOS can retain both parent and helper locations while AX reports
        // just one. Reproduce all three real-device rows from the failure.
        var mixedRows: [Any] = []
        var applications: [String: String] = [:]
        for (parent, helper) in pairs {
            mixedRows += [key(parent), ["isAllowed": true, "menuItemLocations": [key(helper), key(parent)], "extra": "keep"]]
            mixedRows += [key(helper), ["isAllowed": true, "menuItemLocations": [key(helper)]]]
            applications[parent] = "/Applications/\(parent).app"
            applications[helper] = applications[parent]
        }
        mixedRows += [key("app.hasp.menu"), ["isAllowed": true], key("com.example.unrelated"), ["isAllowed": true]]
        let mixed = VisibilityFixture(try pack(mixedRows))
        let mixedEngine = MenuBarVisibilityTransaction(storage: mixed)
        let onePerApplication: Set<String> = [pairs[0].1, pairs[1].1, pairs[2].0]
        let fromNative = try MenuBarVisibilityRecords(data: mixed.data).resolve(onePerApplication)
        precondition(fromNative.conflicts.isEmpty && fromNative.controls == Set(pairs.flatMap { [$0.0, $0.1] }))
        try mixedEngine.fold(owners: onePerApplication, applicationIdentity: { applications[$0] }) {
            precondition(pairs.allSatisfy { mixed.states[$0.0] == false && mixed.states[$0.1] == false })
            precondition(mixed.states["app.hasp.menu"] == true && mixed.states["com.example.unrelated"] == true)
            return true
        }
        precondition(mixed.originals.count == 6)
        try mixedEngine.restore()
        precondition(mixed.states.values.allSatisfy { $0 } && mixed.originals.isEmpty)
        let preserved = try PropertyListSerialization.propertyList(from: mixed.data, format: nil) as! [Any]
        precondition((preserved[1] as! [String: Any])["extra"] as? String == "keep")
        // Native membership is sufficient even if the bundles are unrelated.
        let independent: [String: String] = ["com.example.parent": "/Applications/A.app", "com.example.a": "/Applications/A.app",
                                            "com.example.b": "/Applications/B.app"]
        try MenuBarVisibilityTransaction(storage: shared).fold(owners: ["com.example.a"], applicationIdentity: { independent[$0] }, confirm: { true })
        precondition(shared.originals == ["com.example.parent": true])
        try MenuBarVisibilityTransaction(storage: shared).restore()
        try MenuBarVisibilityTransaction(storage: protected).fold(owners: ["com.example.helper"], applicationIdentity: { _ in "/Applications/Launcher.app" }, confirm: { preconditionFailure() })
        precondition(protected.writes == 0 && protected.originals.isEmpty)
        let inconsistent = VisibilityFixture(try pack([key("com.example.a"), ["isAllowed": false]]))
        fails({ try MenuBarVisibilityTransaction(storage: inconsistent).fold(owners: ["com.example.a"], confirm: { false }) }, .layout)
        precondition(inconsistent.writes == 0 && inconsistent.originals.isEmpty, "Disabled flags alone cannot prove hiding")

        // An app that appears after the fold is extended without re-planning
        // the owners already hidden. Folding it through the full ON path would
        // restore the entire bar whenever its native record is missing.
        let growRows: [Any] = [key("com.example.one"), ["isAllowed": true],
                               key("app.hasp.menu"), ["isAllowed": true]]
        let growing = VisibilityFixture(try pack(growRows))
        let growingEngine = MenuBarVisibilityTransaction(storage: growing)
        try growingEngine.fold(owners: ["com.example.one"], confirm: { true })
        precondition(growing.states["com.example.one"] == false && growing.states["app.hasp.menu"] == true)
        let foldWrites = growing.writes
        // No native record yet: report pending, write nothing, keep the fold.
        var outcome = try growingEngine.extend(owners: ["com.example.two"])
        precondition(outcome.hidden.isEmpty && outcome.pending == ["com.example.two"])
        precondition(growing.writes == foldWrites && growing.states["com.example.one"] == false)
        // Once Control Center records the app, the same call folds it alone.
        growing.data = try MenuBarVisibilityRecords(data: growing.data).changing(["com.example.two": true])
        outcome = try growingEngine.extend(owners: ["com.example.two"])
        precondition(outcome.hidden == ["com.example.two"] && outcome.pending.isEmpty)
        precondition(growing.states["com.example.two"] == false && growing.states["com.example.one"] == false)
        precondition(growing.states["app.hasp.menu"] == true, "Extending must not touch protected rows")
        precondition(growing.originals == ["com.example.one": true, "com.example.two": true])
        // A repeat extend of an already folded owner is a no-op.
        let extendedWrites = growing.writes
        outcome = try growingEngine.extend(owners: ["com.example.two"])
        precondition(outcome.hidden.isEmpty && growing.writes == extendedWrites)
        // Restore returns every owner the journal recorded, including the
        // owners added by an extend.
        try MenuBarVisibilityTransaction(storage: growing).restore()
        precondition(growing.states["com.example.one"] == true && growing.states["com.example.two"] == true)
        precondition(growing.states["app.hasp.menu"] == true && growing.originals.isEmpty)
        // One shared record must not block independent new owners, and the
        // original fold must survive untouched.
        let extensionTarget = VisibilityFixture(try pack([key("com.example.a"), ["isAllowed": true]]))
        let extensionEngine = MenuBarVisibilityTransaction(storage: extensionTarget)
        try extensionEngine.fold(owners: ["com.example.a"], confirm: { true })
        // Control Center later writes one switch that also covers a new app.
        extensionTarget.data = try pack([key("com.example.a"), ["isAllowed": false],
                                         key("com.example.parent"), ["isAllowed": true,
                                             "menuItemLocations": [key("com.example.a"), key("com.example.b")]],
                                         key("com.example.b"), ["isAllowed": true],
                                         key("com.example.safe"), ["isAllowed": true]])
        let sharedBefore = extensionTarget.writes
        outcome = try extensionEngine.extend(owners: ["com.example.b", "com.example.safe", "com.example.late"])
        precondition(outcome.hidden == ["com.example.parent", "com.example.b", "com.example.safe"]
                     && outcome.pending == ["com.example.late"] && outcome.skipped.isEmpty)
        precondition(extensionTarget.writes == sharedBefore + 1 && extensionTarget.states["com.example.a"] == false)
        precondition(extensionTarget.states["com.example.parent"] == false && extensionTarget.states["com.example.b"] == false)
        precondition(extensionTarget.originals.count == 4)
        try extensionEngine.restore()
        precondition(extensionTarget.states.values.allSatisfy { $0 } && extensionTarget.originals.isEmpty)
        // Initial fold follows every switch that can render the shared group.
        let partial = try extensionEngine.prepare(owners: ["com.example.b", "com.example.safe"])
        precondition(partial.targetOwners == ["com.example.b", "com.example.safe"] && partial.skippedOwners.isEmpty)
        try extensionEngine.fold(owners: ["com.example.b", "com.example.safe"]) {
            precondition(extensionTarget.states.values.allSatisfy { !$0 })
            return true
        }
        precondition(extensionTarget.originals.count == 4)
        try extensionEngine.restore()
        precondition(extensionTarget.states.values.allSatisfy { $0 } && extensionTarget.originals.isEmpty)
        // The first row overlaps a later row whose owner is connected to
        // Hasp. Neither row may change, regardless of their order.
        let overlapping = try MenuBarVisibilityRecords(data: pack([
            key("com.example.link"), ["isAllowed": true, "menuItemLocations": [key("com.example.c"), key("com.example.d")]],
            key("com.example.d"), ["isAllowed": true, "menuItemLocations": [key("com.example.d"), key("com.example.b")]],
            key("com.example.protected"), ["isAllowed": true, "menuItemLocations": [key("com.example.b"), key("app.hasp.menu")]],
            key("com.example.safe"), ["isAllowed": true],
        ])).resolve(["com.example.b", "com.example.c", "com.example.d", "com.example.safe"])
        precondition(overlapping.controls == ["com.example.safe"] && overlapping.matched == ["com.example.safe"])
        precondition(overlapping.conflicts == ["com.example.b", "com.example.c", "com.example.d"] && overlapping.unmapped.isEmpty)
        // A failing write during extend rolls back only the new owner.
        let failingRows: [Any] = [key("com.example.kept"), ["isAllowed": true],
                                  key("com.example.added"), ["isAllowed": true]]
        let failing = VisibilityFixture(try pack(failingRows))
        let failingEngine = MenuBarVisibilityTransaction(storage: failing)
        try failingEngine.fold(owners: ["com.example.kept"], confirm: { true })
        let keptJournal = failing.originals
        failing.writeFailures = 1
        fails({ _ = try failingEngine.extend(owners: ["com.example.added"]) }, .command)
        precondition(failing.states["com.example.kept"] == false, "An extend failure must not restore the earlier fold")
        precondition(failing.states["com.example.added"] == true)
        precondition(failing.originals == keptJournal, "The recovery journal must return to the earlier fold")
        // A successful write return alone does not prove rollback.
        failing.applyThenFailWrite = true
        fails({ _ = try failingEngine.extend(owners: ["com.example.added"]) }, .rollback)
        precondition(failing.states["com.example.added"] == false)
        precondition(failing.originals == ["com.example.kept": true, "com.example.added": true],
                     "Keep both recovery records when an acknowledged undo fails readback")
        failing.ignoreWrite = false
        try failingEngine.restore()
        precondition(failing.states.values.allSatisfy { $0 } && failing.originals.isEmpty)
        precondition(try! MenuBarVisibilityRecords(data: failing.data).resolve(["com.example.added"]).matched == ["com.example.added"],
                     "A failed write must leave the native record readable for the retry")
        failing.writeFailures = 0
        _ = try failingEngine.extend(owners: ["com.example.added"])
        precondition(failing.states["com.example.added"] == false)
        try failingEngine.restore()
        precondition(failing.states["com.example.kept"] == true && failing.states["com.example.added"] == true)

        // Exercise the real defaults transport only in an isolated task-local
        // domain. Importing one key must merge rather than clear other keys.
        let transportFolder = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "verification/menu-visibility-transport", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: transportFolder, withIntermediateDirectories: true)
        try testParentLocation(transportFolder)
        let config = transportFolder.appendingPathComponent("app.hasp.transport-test.plist")
        let untouched: [String: Any] = ["opaque": ["nested": [1, 2, 3]], "anotherKey": "preserve"]
        var outer = untouched
        outer["trackedApplications"] = initial
        try pack(outer).write(to: config)
        let transport = NativeMenuBarVisibilityStorage(configuration: config, folder: transportFolder.appendingPathComponent("support"), transport: .command)
        let transportBefore = try transport.read()
        let transportAfter = try MenuBarVisibilityRecords(data: transportBefore).changing(["com.example.magpie": false])
        try transport.write(transportAfter)
        let imported = try transport.read()
        precondition(try! MenuBarVisibilityRecords(data: imported).states["com.example.magpie"] == false)
        let output = try PropertyListSerialization.propertyList(from: Data(contentsOf: config), format: nil) as! [String: Any]
        precondition(output["opaque"] as! NSDictionary == untouched["opaque"] as! NSDictionary)
        precondition(output["anotherKey"] as? String == "preserve")
        let files = try FileManager.default.contentsOfDirectory(atPath: transportFolder.appendingPathComponent("support").path)
        precondition(files.isEmpty, "Temporary import/export files must be cleaned")
        let direct = NativeMenuBarVisibilityStorage(configuration: config, folder: transportFolder.appendingPathComponent("direct-support"), transport: .direct)
        let directBefore = try MenuBarVisibilityRecords(data: direct.read())
        precondition(directBefore.states["com.example.magpie"] == false)
        try direct.write(directBefore.changing(["com.example.magpie": true]))
        let directAfter = try MenuBarVisibilityRecords(data: direct.read())
        precondition(directAfter.states["com.example.magpie"] == true)
        let final = try PropertyListSerialization.propertyList(from: Data(contentsOf: config), format: nil) as! [String: Any]
        precondition(final["opaque"] as! NSDictionary == untouched["opaque"] as! NSDictionary)
        precondition(final["anotherKey"] as? String == "preserve")
        precondition(MenuBarVisibilityError.access.opensPermissions
                     && MenuBarVisibilityError.unreadableLayout.opensPermissions
                     && MenuBarVisibilityError.rollback.opensPermissions)
        precondition(!MenuBarVisibilityError.unmappedOwner.opensPermissions
                     && !MenuBarVisibilityError.layout.opensPermissions)
        print("PASS: isolated defaults import/readback preserves unrelated keys; helper-to-parent and duplicate ownership; protected/shared groups; unknown owners; codec, user choices, recovery and failure rollback")
    }
}
