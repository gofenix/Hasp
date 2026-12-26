import AppKit
import Foundation

@MainActor enum SettingsWindow { static func show(model: AppModel) {} }

private final class MemorySystemPrefs: SystemMenuPreferenceStorage {
    var values: [SystemMenuVisibility.Item: NSNumber] = [.input: true]
    func value(_ item: SystemMenuVisibility.Item) -> Any? { values[item] }
    func write(_ item: SystemMenuVisibility.Item, _ value: Any?) throws {
        values[item] = value as? NSNumber
    }
}

private final class MemoryVisibilityStorage: MenuBarVisibilityStorage {
    var data: Data
    var originals: [String: Bool] = [:]
    init(_ data: Data) { self.data = data }
    func read() throws -> Data { data }
    func write(_ records: Data) throws { data = records }
    func journal() throws -> [String: Bool] { originals }
    func saveJournal(_ value: [String: Bool]) throws { originals = value }
    var states: [String: Bool] { try! MenuBarVisibilityRecords(data: data).states }
}

@main enum V02MenuBarFeaturesTests {
    static func pack(_ value: Any) throws -> Data {
        try PropertyListSerialization.data(fromPropertyList: value, format: .binary, options: 0)
    }

    static func key(_ owner: String) -> [String: Any] {
        ["bundle": ["_0": owner]]
    }

    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        // MenuBarAgent hosts several extras under the same PID. Resolve only the exact system identifier.
        for (id, module) in ["wifi": "WiFi", "battery": "Battery", "sound": "Sound", "focusmode": "FocusModes"] {
            precondition(MenuBarCensus.hostedModule(identifier: "com.apple.menuextra." + id) == module)
        }
        for id in ["com.apple.menuextra.wifi-settings", "org.example.wifi", "com.apple.menuextra.display"] {
            precondition(MenuBarCensus.hostedModule(identifier: id) == nil)
        }

        // 1. Stable pin keys, recency ordering, and search filtering.
        let lark = MenuBarIcon(id: "com.electron.lark.helper.pid.101.status.0", name: "飞书", status: "在线")
        let clash = MenuBarIcon(id: "com.follow.clash.pid.102.status.0", name: "Clash Verge", status: "Rule")
        let codex = MenuBarIcon(id: "com.openai.codex.pid.103.status.0", name: "ChatGPT")
        let wifi = MenuBarIcon(id: "system.WiFi", name: "Wi-Fi", status: "Office-5G")
        precondition(MenuBarPinKey.stableKey(for: lark) == "owner.com.electron.lark.helper")
        precondition(MenuBarPinKey.stableKey(for: wifi) == "system.WiFi")
        precondition(MenuBarPinKey.thirdPartyOwners(in: ["owner.com.electron.lark.helper", "system.WiFi", "owner.com.apple.TextInputMenuAgent"]) == ["com.electron.lark.helper"])
        precondition(MenuBarPinKey.systemModules(in: ["owner.com.electron.lark.helper", "system.WiFi"]) == ["WiFi"])
        precondition(MenuBarPinKey.systemVisibilityOwners(in: ["owner.com.apple.campo"]) == ["com.apple.campo", "com.apple.Spotlight"])

        let ordered = MenuBarSearch.ordered(
            [lark, clash, codex, wifi],
            pinnedKeys: ["owner.com.follow.clash"],
            recentKeys: ["system.WiFi", "owner.com.openai.codex"]
        )
        precondition(ordered.map(\.id) == [wifi.id, codex.id, lark.id], "Pinned excluded; recent moved first in order")
        precondition(MenuBarSearch.filter(ordered, query: "office").map(\.id) == [wifi.id])
        precondition(MenuBarSearch.filter(ordered, query: "openai").map(\.id) == [codex.id])
        precondition(MenuBarSearch.filter(ordered, query: "  ").count == 3)

        // 2. Pin exclusion & partial restore in MenuBarVisibilityTransaction.
        let rows: [Any] = [
            key("com.example.codex"), ["isAllowed": true, "menuItemLocations": [key("com.example.codex"), key("app.fulmar.island")]],
            key("app.fulmar.island"), ["isAllowed": true, "menuItemLocations": [key("app.fulmar.island")]],
            key("com.example.lark"), ["isAllowed": true],
            key("com.example.magpie"), ["isAllowed": true]
        ]
        let visibilityStorage = MemoryVisibilityStorage(try pack(rows))
        let resolvedPinned = try MenuBarVisibilityRecords(data: visibilityStorage.data)
            .resolve(["com.example.codex", "com.example.lark", "com.example.magpie"], excluded: ["app.fulmar.island"])
        precondition(resolvedPinned.controls == ["com.example.lark", "com.example.magpie"],
                     "Shared switch overlapping a pinned sibling must be skipped")
        precondition(resolvedPinned.conflicts == ["com.example.codex"])

        let tx = MenuBarVisibilityTransaction(storage: visibilityStorage)
        let unpin = try tx.extend(owners: ["com.example.codex"],
                                  excluded: MenuBarPinKey.thirdPartyOwners(in: ["owner.app.fulmar.island"]))
        precondition(unpin.hidden.isEmpty && unpin.skipped == ["com.example.codex"])
        precondition(visibilityStorage.states["app.fulmar.island"] == true &&
                     visibilityStorage.states["com.example.codex"] == true)
        try tx.fold(owners: ["com.example.lark", "com.example.magpie"], confirm: { true })
        precondition(visibilityStorage.states["com.example.lark"] == false && visibilityStorage.states["com.example.magpie"] == false)
        try tx.restore(owners: ["com.example.lark"])
        precondition(visibilityStorage.states["com.example.lark"] == true && visibilityStorage.states["com.example.magpie"] == false)
        precondition(visibilityStorage.originals == ["com.example.magpie": true])
        try tx.restore()
        precondition(visibilityStorage.states["com.example.magpie"] == true && visibilityStorage.originals.isEmpty)

        // 3. Partial restore / extend in SystemMenuVisibility & MenuBarPrefs exclusion.
        let folder = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString)
        let sysPrefs = MemorySystemPrefs()
        let sysVis = SystemMenuVisibility(folder: folder, preferences: sysPrefs)
        try sysVis.fold(owners: ["com.apple.TextInputMenuAgent", "com.apple.campo"])
        precondition(sysPrefs.values[.input] == false && sysPrefs.values[.search] == true)
        try sysVis.restore(items: [.input])
        precondition(sysPrefs.values[.input] == true && sysPrefs.values[.search] == true)
        let remainingItems = try sysVis.journal().map(\.item)
        precondition(remainingItems == [.search])
        try sysVis.extend(owners: ["com.apple.TextInputMenuAgent"])
        precondition(sysPrefs.values[.input] == false && sysPrefs.values[.search] == true)
        try sysVis.restore()
        let emptyJournal = try sysVis.journal().isEmpty
        precondition(sysPrefs.values[.input] == true && sysPrefs.values[.search] == nil && emptyJournal)

        let systemUnpin = MenuBarPinKey.unpinnedSystemOwners([.search], pinnedKeys: ["owner.com.apple.Spotlight"])
        try sysVis.extend(owners: systemUnpin)
        precondition(systemUnpin.isEmpty && sysPrefs.values[.search] == nil,
                     "Unpinning Campo must keep Spotlight visible while its alias remains pinned")

        let excludedBackup = MenuBarPrefs.capture(preservingActiveDefaults: true, excluding: ["WiFi", "NowPlaying"]) { key in
            switch key {
            case "WiFi", "Sound": return 18
            case "Battery", "FocusModes": return 8
            default: return nil
            }
        }
        precondition(excludedBackup.restore == ["Sound": 18] && excludedBackup.unsetOnRestore == ["Display"])

        // 4. Fold state persistence, launch recovery, live pinning, and recency on AppModel.
        let suite = "app.hasp.v02.menubar.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var pinUpdates: [(String, Bool, Set<String>)] = []
        var layoutCalls: [Bool] = []
        let icons = [lark, clash, codex, wifi]
        func makeModel(trusted: Bool = true) -> AppModel {
            let services = MenuBarServices(
                snapshot: { icons },
                transition: { _, done in done() },
                updatePin: { key, pinned, keys, done in pinUpdates.append((key, pinned, keys)); done(true) },
                isTrusted: { trusted },
                requestAccess: {},
                waitsForLayout: true,
                refreshesAfterTransition: false
            )
            let m = AppModel(store: SettingsStore(defaults: defaults), menuServices: services)
            m.applyMenuBarLayout = { on, done in layoutCalls.append(on); done(nil) }
            m.isSessionLocked = { false }
            m.menuBarIcons = icons
            return m
        }

        let model = makeModel()
        model.menuState.searchActive = true // Magnifier pressed, editor not yet attached.
        for character in "flclash" {
            precondition(model.editMenuBarSearchWithoutFieldEditor(characters: String(character), backspace: false))
        }
        precondition(model.menuState.searchQuery == "flclash")
        precondition(model.editMenuBarSearchWithoutFieldEditor(characters: nil, backspace: true))
        precondition(model.menuState.searchQuery == "flclas")
        model.clearMenuBarSearch()
        precondition(!model.editMenuBarSearchWithoutFieldEditor(characters: nil, backspace: true))
        precondition(model.editMenuBarSearchWithoutFieldEditor(characters: "cl", backspace: false))
        precondition(model.menuState.searchActive && model.menuState.searchQuery == "cl")
        model.clearMenuBarSearch()

        precondition(model.settingsState.rememberMenuBarFold && !SettingsStore(defaults: defaults).savedMenuBarFolded)
        model.setMenuBarFolded(true)
        precondition(model.menuBarFolded && SettingsStore(defaults: defaults).savedMenuBarFolded)

        model.setMenuBarIconPinned(clash, pinned: true)
        precondition(model.isMenuBarIconPinned(clash))
        precondition(pinUpdates.count == 1 && pinUpdates[0].0 == "owner.com.follow.clash" && pinUpdates[0].1)
        precondition(!model.orderedFoldedMenuBarIcons.contains(where: { $0.id == clash.id }))

        model.setMenuBarIconPinned(lark, pinned: true)
        model.unpinMenuBarKey(MenuBarPinKey.stableKey(for: lark))
        precondition(pinUpdates.last?.1 == false && pinUpdates.last?.2 == [MenuBarPinKey.stableKey(for: clash)])

        model.openMenuBarItem(codex)
        precondition(model.menuState.recentKeys.first == MenuBarPinKey.stableKey(for: codex))
        precondition(model.orderedFoldedMenuBarIcons.first?.id == codex.id)

        // Quit cleanup unfolds the bar without erasing savedMenuBarFolded.
        model.restoreMenuBarFold()
        precondition(!model.menuBarFolded && SettingsStore(defaults: defaults).savedMenuBarFolded)

        // Relaunch restores the saved fold and remembers pinned items.
        let relaunched = makeModel()
        precondition(relaunched.menuState.pinnedKeys == ["owner.com.follow.clash"])
        precondition(relaunched.menuState.recentKeys.first == MenuBarPinKey.stableKey(for: codex))
        relaunched.restoreSavedFoldOnLaunch()
        precondition(relaunched.menuBarFolded)

        // Turning off rememberMenuBarFold skips auto-fold on next launch.
        relaunched.setRememberMenuBarFold(false)
        let disabledAuto = makeModel()
        disabledAuto.restoreSavedFoldOnLaunch()
        precondition(!disabledAuto.menuBarFolded)

        // Untrusted accessibility skips auto-fold without crashing.
        relaunched.setRememberMenuBarFold(true)
        let untrusted = makeModel(trusted: false)
        untrusted.restoreSavedFoldOnLaunch()
        precondition(!untrusted.menuBarFolded)

        // Locked session defers launch fold until unlock without clearing saved intent.
        var locked = true
        let lockDeferred = makeModel()
        lockDeferred.isSessionLocked = { locked }
        lockDeferred.restoreSavedFoldOnLaunch()
        precondition(!lockDeferred.menuBarFolded && SettingsStore(defaults: defaults).savedMenuBarFolded)
        locked = false
        lockDeferred.handleSessionUnlocked()
        precondition(lockDeferred.menuBarFolded)

        // Explicit unfold clears savedMenuBarFolded.
        relaunched.setMenuBarFolded(false)
        precondition(!SettingsStore(defaults: defaults).savedMenuBarFolded)
        relaunched.unpinMenuBarKey("owner.com.follow.clash")
        precondition(relaunched.menuState.pinnedKeys.isEmpty)

        print("PASS: v0.2 menu-bar persistence, pinning exclusion, partial restore, recency, and search passed")
    }
}
