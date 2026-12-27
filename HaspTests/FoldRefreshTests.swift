import AppKit
import Foundation

@MainActor enum SettingsWindow { static func show(model: AppModel) {} }

/// Every scan, layout, transition and extension stays open until the test completes it.
@MainActor private final class FoldHarness {
    typealias LayoutReply = @MainActor @Sendable (MenuBarLayoutFailure?) -> Void
    typealias ExtendReply = @MainActor @Sendable (Bool, Set<String>) -> Void
    let suite = "app.hasp.fold-refresh.tests.\(UUID().uuidString)"
    let defaults: UserDefaults
    let store: SettingsStore
    private(set) var model: AppModel!
    private(set) var reads = 0
    private var scans: [CheckedContinuation<[MenuBarIcon], Never>] = []
    var layouts: [(folded: Bool, icons: [String], done: LayoutReply)] = []
    var transitions: [(folded: Bool, done: () -> Void)] = []
    var extends: [(icons: [String], pinned: Set<String>, done: ExtendReply)] = []
    var completesLayoutImmediately = false
    var locked = false

    /// `legacy` follows macOS 26: the transition does not wait for the layout and refreshes when it ends.
    init(legacy: Bool = false, saved: Bool = false, pinned: Set<String> = []) {
        defaults = UserDefaults(suiteName: suite)!
        store = SettingsStore(defaults: defaults)
        store.savedMenuBarFolded = saved
        store.pinnedMenuBarKeys = pinned
        let services = MenuBarServices(
            snapshot: { await self.read() },
            transition: { folded, done in
                if legacy { self.transitions.append((folded, done)) } else { done() }
            },
            extendWithPinned: { icons, pinned, done in self.extends.append((icons.map(\.id), pinned, done)) },
            isTrusted: { true }, requestAccess: { preconditionFailure("No permission prompts") },
            waitsForLayout: !legacy, refreshesAfterTransition: legacy)
        model = AppModel(store: store, menuServices: services)
        model.isSessionLocked = { self.locked }
        model.applyMenuBarLayout = { folded, done in
            self.layouts.append((folded, self.model.menuBarIcons.map(\.id), done))
            if self.completesLayoutImmediately { done(nil) }
        }
    }
    private func read() async -> [MenuBarIcon] {
        reads += 1
        return await withCheckedContinuation { scans.append($0) }
    }
    func answer(_ icons: [MenuBarIcon]) async {
        await FoldRefreshTests.wait("a scan to start") { !self.scans.isEmpty }
        scans.removeFirst().resume(returning: icons)
    }
    func finish() {
        scans.forEach { $0.resume(returning: []) }
        scans = []
        defaults.removePersistentDomain(forName: suite)
    }
    /// A folded macOS 27 bar with a warm list, and no scan so far.
    static func folded(_ icons: [MenuBarIcon], pinned: Set<String> = []) -> FoldHarness {
        let harness = FoldHarness(pinned: pinned)
        harness.model.menuBarIcons = icons
        harness.model.setMenuBarFolded(true)
        harness.layouts[0].done(nil)
        precondition(harness.reads == 0 && harness.model.menuBarFolded)
        return harness
    }
}

@main enum FoldRefreshTests {
    static let base = [MenuBarIcon(id: "magpie", name: "Magpie"), MenuBarIcon(id: "lark", name: "Lark")]
    static let grown = base + [MenuBarIcon(id: "newcomer", name: "Newcomer")]
    static let owner: Set<String> = ["com.example.newcomer"]

    @MainActor static func wait(_ what: String, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !condition() {
            precondition(Date() < deadline, "Timed out waiting for \(what)")
            try! await Task.sleep(for: .milliseconds(2))
        }
    }
    static func pause(_ milliseconds: Int) async { try! await Task.sleep(for: .milliseconds(milliseconds)) }
    @MainActor static func postLaunchEvent() {
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
    }

    @MainActor static func main() async {
        NSApplication.shared.setActivationPolicy(.accessory)
        await launchReusesScan()
        await emptyScanStillFolds()
        await manualToggleOverridesLaunch()
        await lockedSessionDefersLaunch()
        await slowScanDoesNotBlockLaunch()
        await quitCancelsLaunch()
        await eventDuringLaunchIsKept()
        await scheduledRetryReplacesScan()
        await finishedExtendStillRefreshes()
        await staleExtendIsIgnored()
        await busyScanKeepsRetryBudget()
        await busyLayoutKeepsEvent()
        await legacyRefreshFollowsLayout()
        await legacyImmediateLayoutWaitsForTransition()
        print("Fold refresh passed: launch reuses one scan; retries replace scans; busy work is kept and coalesced; stale callbacks are ignored")
    }

    @MainActor static func launchReusesScan() async {
        let harness = FoldHarness(saved: true)
        harness.model.refreshMenuBarItems()
        harness.model.restoreSavedFoldOnLaunch()
        harness.model.restoreSavedFoldOnLaunch()
        await wait("the startup scan") { harness.reads == 1 }
        precondition(harness.layouts.isEmpty && !harness.model.menuBarFolded, "Launch must wait for the current scan")
        await harness.answer(base)
        await wait("the launch layout") { !harness.layouts.isEmpty }
        precondition(harness.layouts[0].folded && harness.layouts[0].icons == base.map(\.id), "The layout must receive the scanned icons")
        precondition(harness.model.menuBarFolded && harness.model.menuState.layoutPending, "Only the layout may confirm the fold")
        harness.layouts[0].done(nil)
        await pause(300)
        precondition(harness.reads == 1 && harness.layouts.count == 1 && harness.extends.isEmpty, "Launch must take exactly one scan")
        precondition(harness.model.menuBarFolded && harness.store.savedMenuBarFolded)
        harness.finish()
    }

    @MainActor static func emptyScanStillFolds() async {
        let harness = FoldHarness(saved: true)
        harness.model.refreshMenuBarItems()
        harness.model.restoreSavedFoldOnLaunch()
        await harness.answer([])
        await wait("a layout after an empty scan") { !harness.layouts.isEmpty }
        precondition(harness.layouts[0].folded && harness.layouts[0].icons.isEmpty && harness.reads == 1)
        harness.layouts[0].done(nil)
        await harness.answer(base)
        await wait("the list to fill") { harness.model.menuBarIcons == base }
        precondition(harness.reads == 2 && harness.layouts.count == 1)
        harness.finish()
    }

    @MainActor static func manualToggleOverridesLaunch() async {
        for requested in [true, false] {
            let harness = FoldHarness(saved: true)
            harness.model.launchRestoreWait = .milliseconds(60)
            harness.model.refreshMenuBarItems()
            harness.model.restoreSavedFoldOnLaunch()
            harness.model.setMenuBarFolded(requested)
            precondition(harness.layouts.map(\.folded) == [requested], "A manual toggle must not wait for the scan")
            await harness.answer([MenuBarIcon(id: "stale", name: "Stale")])
            await pause(120)
            precondition(harness.layouts.count == 1 && harness.model.menuBarIcons.isEmpty,
                         "Neither the old scan nor the old deadline may start another layout")
            harness.layouts[0].done(nil)
            await harness.answer(base)
            await wait("the replacement scan") { harness.model.menuBarIcons == base }
            await pause(30)
            precondition(harness.reads == 2 && harness.layouts.count == 1)
            precondition(harness.model.menuBarFolded == requested && harness.store.savedMenuBarFolded == requested)
            harness.finish()
        }
    }

    @MainActor static func lockedSessionDefersLaunch() async {
        // Locked at launch: unlocking folds at once, even though the scan is still running.
        let early = FoldHarness(saved: true)
        early.locked = true
        early.model.refreshMenuBarItems()
        early.model.restoreSavedFoldOnLaunch()
        early.model.handleSessionUnlocked()
        precondition(early.layouts.isEmpty, "A locked session must not fold")
        early.locked = false
        early.model.handleSessionUnlocked()
        precondition(early.layouts.map(\.folded) == [true], "Unlocking must fold without waiting for the scan")
        early.finish()

        // Locked while waiting: the finished scan must not fold behind the lock screen.
        let late = FoldHarness(saved: true)
        late.model.refreshMenuBarItems()
        late.model.restoreSavedFoldOnLaunch()
        late.locked = true
        await late.answer(base)
        await wait("the scan to be published") { late.model.menuBarIcons == base }
        precondition(late.layouts.isEmpty && !late.model.menuBarFolded && late.store.savedMenuBarFolded)
        late.locked = false
        late.model.handleSessionUnlocked()
        precondition(late.layouts.map(\.folded) == [true])
        late.finish()
    }

    @MainActor static func slowScanDoesNotBlockLaunch() async {
        let harness = FoldHarness(saved: true)
        harness.model.launchRestoreWait = .milliseconds(30)
        harness.model.refreshMenuBarItems()
        harness.model.restoreSavedFoldOnLaunch()
        await wait("the launch deadline") { !harness.layouts.isEmpty }
        precondition(harness.layouts[0].folded && harness.reads == 1)
        harness.layouts[0].done(nil)
        await harness.answer([MenuBarIcon(id: "stale", name: "Stale")])
        await harness.answer(base)
        await wait("the replacement scan") { harness.model.menuBarIcons == base }
        precondition(harness.layouts.count == 1 && harness.reads == 2 && harness.model.menuBarFolded)
        harness.finish()
    }

    @MainActor static func quitCancelsLaunch() async {
        let harness = FoldHarness(saved: true)
        harness.model.launchRestoreWait = .milliseconds(40)
        harness.model.refreshMenuBarItems()
        harness.model.restoreSavedFoldOnLaunch()
        harness.model.restoreMenuBarFold()
        await harness.answer(base)
        await pause(100)
        precondition(harness.layouts.map(\.folded) == [false] && !harness.model.menuBarFolded, "Quitting must cancel the launch fold")
        precondition(harness.store.savedMenuBarFolded, "Quitting must keep the saved fold")
        harness.finish()
    }

    @MainActor static func eventDuringLaunchIsKept() async {
        let harness = FoldHarness(saved: true)
        harness.model.observeMenuBarEnvironment()
        harness.model.refreshMenuBarItems()
        harness.model.restoreSavedFoldOnLaunch()
        await wait("the startup scan") { harness.reads == 1 }
        postLaunchEvent()
        await pause(40)
        await harness.answer(base)
        await wait("the launch layout") { !harness.layouts.isEmpty }
        await pause(250)
        precondition(harness.reads == 1, "The layout must finish before the event is handled")
        harness.layouts[0].done(nil)
        await harness.answer(grown)
        await wait("the new icon") { !harness.extends.isEmpty }
        precondition(harness.extends[0].icons == ["newcomer"] && harness.layouts.count == 1)
        harness.finish()
    }

    @MainActor static func scheduledRetryReplacesScan() async {
        let pinned = MenuBarIcon(id: "pinned", name: "Pinned")
        let keys: Set<String> = [MenuBarPinKey.stableKey(for: pinned)]
        let harness = FoldHarness.folded(base, pinned: keys)
        harness.model.refreshMenuBarItems()
        await harness.answer(grown + [pinned])
        await wait("the first extension") { harness.extends.count == 1 }
        precondition(harness.extends[0].icons == ["newcomer"], "A pinned newcomer must stay in the menu bar")
        for attempt in 1...3 {
            harness.extends[attempt - 1].done(true, owner)
            await pause(50)
            precondition(harness.reads == attempt, "A scheduled retry must replace the immediate scan")
            await harness.answer(grown + [pinned])
            await wait("retry \(attempt)") { harness.extends.count == attempt + 1 }
            precondition(harness.extends[attempt].icons.isEmpty)
        }
        precondition(harness.extends.allSatisfy { $0.pinned == keys }, "Every retry must keep pinned icons excluded")
        // The retry budget is spent, so the list is refreshed once and nothing else runs.
        harness.extends[3].done(true, owner)
        await wait("the final refresh") { harness.reads == 5 }
        await harness.answer(grown + [pinned])
        await pause(700)
        precondition(harness.reads == 5 && harness.extends.count == 4 && harness.layouts.count == 1)
        harness.finish()
    }

    @MainActor static func finishedExtendStillRefreshes() async {
        for succeeded in [true, false] {
            let harness = FoldHarness.folded(base)
            harness.model.refreshMenuBarItems()
            await harness.answer(grown)
            await wait("the extension") { harness.extends.count == 1 }
            harness.extends[0].done(succeeded, [])
            precondition(harness.model.menuBarScanPending, "Success without pending owners and failure must both refresh now")
            await harness.answer(grown)
            await pause(250)
            precondition(harness.reads == 2 && harness.extends.count == 1)
            harness.finish()
        }
    }

    @MainActor static func staleExtendIsIgnored() async {
        let harness = FoldHarness.folded(base)
        harness.model.refreshMenuBarItems()
        await harness.answer(grown)
        await wait("the extension") { harness.extends.count == 1 }
        harness.model.setMenuBarFolded(false)
        harness.layouts[1].done(nil)
        harness.extends[0].done(true, owner)
        harness.extends[0].done(false, [])
        await pause(300)
        precondition(harness.reads == 1 && !harness.model.menuBarFolded, "A callback from an older fold must not scan or retry")
        harness.finish()
    }

    @MainActor static func busyScanKeepsRetryBudget() async {
        let harness = FoldHarness.folded(base)
        harness.model.refreshMenuBarItems()
        await harness.answer(grown)
        await wait("the extension") { harness.extends.count == 1 }
        harness.extends[0].done(true, owner)
        harness.model.refreshMenuBarItems()
        await wait("the blocking scan") { harness.reads == 2 }
        await pause(300) // The retry comes due while this scan is still running.
        precondition(harness.reads == 2 && harness.extends.count == 1)
        await harness.answer(grown)
        for attempt in 1...3 {
            await harness.answer(grown)
            await wait("retry \(attempt)") { harness.extends.count == attempt + 1 }
            harness.extends[attempt].done(true, owner)
        }
        await wait("the final refresh") { harness.reads == 6 }
        await harness.answer(grown)
        await pause(700)
        precondition(harness.extends.count == 4 && harness.reads == 6, "The blocked attempt must not use up a retry or add one")
        harness.finish()
    }

    @MainActor static func busyLayoutKeepsEvent() async {
        let harness = FoldHarness()
        harness.model.menuBarIcons = base
        harness.model.observeMenuBarEnvironment()
        harness.model.setMenuBarFolded(true)
        postLaunchEvent()
        await pause(400)
        precondition(harness.reads == 0, "No scan may run during the layout")
        harness.layouts[0].done(nil)
        await harness.answer(grown)
        await wait("the new icon") { !harness.extends.isEmpty }
        precondition(harness.extends[0].icons == ["newcomer"] && harness.reads == 1, "The event must cause one scan after the layout")
        harness.finish()
    }

    @MainActor static func legacyRefreshFollowsLayout() async {
        for transitionFirst in [true, false] {
            let harness = FoldHarness(legacy: true)
            harness.model.menuBarIcons = base
            harness.model.setMenuBarFolded(true)
            precondition(harness.layouts.count == 1 && harness.transitions.count == 1)
            harness.model.refreshMenuBarItems()
            harness.model.refreshMenuBarItems()
            if transitionFirst { harness.transitions[0].done() } else { harness.layouts[0].done(nil) }
            await pause(30)
            precondition(harness.reads == 0, "Both the layout and the transition must end before a scan")
            precondition(harness.model.menuState.layoutPending == transitionFirst)
            if transitionFirst { harness.layouts[0].done(nil) } else { harness.transitions[0].done() }
            await harness.answer(grown)
            await wait("the refreshed list") { harness.model.menuBarIcons == grown }
            await pause(50)
            precondition(harness.reads == 1 && harness.model.menuBarFolded, "All waiting refreshes must share one scan")
            // Callbacks from the replaced fold must not release the newer one.
            harness.model.setMenuBarFolded(false)
            harness.layouts[0].done("过期的失败")
            harness.transitions[0].done()
            await pause(30)
            precondition(harness.reads == 1 && harness.model.menuState.layoutPending && harness.model.menuBarMessage == nil)
            harness.finish()
        }
    }

    @MainActor static func legacyImmediateLayoutWaitsForTransition() async {
        let harness = FoldHarness(legacy: true)
        harness.model.menuBarIcons = base
        harness.model.setMenuBarFolded(true)
        harness.transitions[0].done() // Leaves a refresh waiting for the layout.
        harness.completesLayoutImmediately = true
        harness.model.setMenuBarFolded(false)
        harness.layouts[0].done(nil) // The replaced layout reports late.
        await pause(30)
        precondition(harness.reads == 0 && harness.transitions.count == 2, "An immediate layout must not scan before its transition")
        harness.transitions[1].done()
        await harness.answer(base)
        await wait("the scan to end") { !harness.model.menuBarScanPending }
        await pause(30)
        precondition(harness.reads == 1 && !harness.model.menuBarFolded, "The waiting refreshes must share one scan")
        harness.finish()
    }
}
