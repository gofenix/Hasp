import Foundation

@main
enum PreferenceStoreTests {
    static func main() {
        let store = PreferenceStore(domain: "app.hasp.tests.\(UUID().uuidString)")
        defer {
            store.apply([:], removing: ["sound", "keep", "NowPlaying", "Display", "Bluetooth"], currentHost: true)
            store.apply([:], removing: ["sound", "keep"], currentHost: false)
        }
        store.apply(["sound": 18, "keep": 42])
        store.apply(["sound": 8])
        expect(store.integer("sound") == 8, "batch updates the intended current-host key")
        expect(store.integer("keep") == 42, "batch preserves unrelated preferences")
        store.apply(["sound": 99], currentHost: false)
        expect(store.integer("sound") == 8, "any-host writes must not overwrite current-host values")
        expect(store.integer("sound", currentHost: false) == 99, "any-host domain is addressed correctly")
        store.apply([:], removing: ["sound"])
        expect(store.integer("sound") == nil, "removal restores an absent current-host key")

        let version27 = MenuBarPrefs.capture(preservingActiveDefaults: true) { key in
            switch key {
            case "Display": return 2
            case "NowPlaying", "Bluetooth": return nil
            default: return 8
            }
        }
        store.apply(["Display": 2])
        version27.hideModules(using: store)
        expect(store.integer("NowPlaying") == 8 && store.integer("Display") == 8,
               "fold hides both an active-by-default and an explicitly configured control")
        expect(store.integer("Bluetooth") == nil && store.integer("keep") == 42,
               "fold does not change unrelated or already hidden controls")
        version27.restoreModules(using: store)
        expect(store.integer("NowPlaying") == nil && store.integer("Display") == 2,
               "unfold removes the override for the absent key and restores explicit values")
        let bothUnset = MenuBarPrefs.capture(preservingActiveDefaults: true) { _ in nil }
        expect(bothUnset.unsetOnRestore == ["NowPlaying", "Display"], "both active defaults are eligible to fold")
        let legacy = MenuBarPrefs.capture(preservingActiveDefaults: false) { _ in nil }
        expect(legacy.unsetOnRestore == nil, "the macOS 26 policy is unchanged")
        let oldBackup = try! JSONDecoder().decode(MenuBarPrefs.Backup.self,
            from: Data(#"{"restore":{"Display":2},"bentoVisible":true}"#.utf8))
        expect(oldBackup.unsetOnRestore == nil && oldBackup.restore == ["Display": 2], "existing restore journals remain readable")

        let controlCenter = PreferenceStore(domain: "com.apple.controlcenter")
        let keys = ["WiFi", "Battery", "Sound", "FocusModes", "Bluetooth", "AirDrop", "ScreenMirroring", "Display", "NowPlaying"]
        var times: [Double] = []
        for _ in 0..<3 {
            let start = ProcessInfo.processInfo.systemUptime
            controlCenter.refresh()
            for key in keys { _ = controlCenter.integer(key) }
            times.append((ProcessInfo.processInfo.systemUptime - start) * 1000)
        }
        print("Preference batch tests passed. Nine read-only CF preference lookups (ms): \(times)")
    }

    private static func expect(_ condition: Bool, _ message: String) {
        if !condition { fputs("FAIL: \(message)\n", stderr); exit(1) }
    }
}
