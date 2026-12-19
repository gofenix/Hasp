import AppKit
import Carbon.HIToolbox
import CoreAudio
import Foundation
import SwiftUI

@MainActor enum SettingsWindow { static func show(model: AppModel) {} }

private final class FakeKeepAwakeBackend: KeepAwakeBackend {
    var nextID: UInt32 = 1
    var activeTokens: Set<UInt32> = []
    var activations = 0
    var deactivations = 0
    var shouldFail = false

    func activate() throws -> KeepAwakeToken {
        if shouldFail { throw KeepAwakeError.failed(-1) }
        activations += 1
        let id = nextID
        nextID += 1
        activeTokens.insert(id)
        return KeepAwakeToken(rawValue: id)
    }

    func deactivate(_ token: KeepAwakeToken) {
        deactivations += 1
        activeTokens.remove(token.rawValue)
    }
}

private final class FakeHotKeyBackend: HotKeyBackend {
    var registered: [UInt32: HotKeyCombo] = [:]
    var unregisterAllCalls = 0
    var failNext = false
    var onTrigger: (@MainActor (UInt32) -> Void)?

    func register(id: UInt32, combo: HotKeyCombo) -> Bool {
        unregister(id: id)
        if failNext { failNext = false; return false }
        registered[id] = combo
        return true
    }

    func unregister(id: UInt32) {
        registered.removeValue(forKey: id)
    }

    func unregisterAll() {
        unregisterAllCalls += 1
        registered.removeAll()
    }
}

private actor FakeAudioRig {
    var volumeCommands: [VolumeCommand] = []
    var volumeWrite: CheckedContinuation<Void, Never>?
    var snapshotRead: CheckedContinuation<Void, Never>?
    var holdNextVolumeWrite = false
    var holdNextSnapshot = false
    var keepsTakingInput = false
    var muteWrites: [Bool] = []
    var inputSelections: [String] = []
    var includeHiddenLog: [Bool] = []
    var failInputUID: String?

    var inputs: [ListedInput] = [
        ListedInput(uid: "built-in-mic", name: "MacBook Pro 麦克风", transport: kAudioDeviceTransportTypeBuiltIn, isCurrent: true),
        ListedInput(uid: "usb-mic", name: "Studio Mic", transport: kAudioDeviceTransportTypeUSB, isCurrent: false)
    ]
    var volume = OutputVolumeState(deviceUID: "mac", volume: 0.6, muted: false, canAdjustVolume: true, canMute: true)

    func snapshot(includeHidden: Bool) async -> HardwareSnapshot {
        includeHiddenLog.append(includeHidden)
        var outputs = [
            ListedOutput(uid: "mac", name: "MacBook Pro 扬声器", transport: kAudioDeviceTransportTypeBuiltIn, isCurrent: true)
        ]
        if includeHidden {
            outputs.append(ListedOutput(uid: "hdmi-1", name: "Studio Display", transport: kAudioDeviceTransportTypeDisplayPort, isCurrent: false))
        }
        let captured = HardwareSnapshot(outputs: outputs, devices: [], batteries: [:], volume: volume, inputs: inputs)
        if holdNextSnapshot {
            holdNextSnapshot = false
            await withCheckedContinuation { snapshotRead = $0 }
        }
        return captured
    }

    func applyVolume(_ command: VolumeCommand) async -> Bool {
        volumeCommands.append(command)
        if holdNextVolumeWrite {
            holdNextVolumeWrite = false
            await withCheckedContinuation { volumeWrite = $0 }
        }
        guard command.deviceUID == volume.deviceUID else { return false }
        if let scalar = command.scalar { volume.volume = scalar }
        if let muted = command.muted {
            muteWrites.append(muted)
            volume.muted = muted
        }
        return true
    }

    func delaySnapshot() { holdNextSnapshot = true }
    func delayVolume() { holdNextVolumeWrite = true }
    func releaseSnapshot() {
        snapshotRead?.resume()
        snapshotRead = nil
    }
    func releaseVolume() {
        volumeWrite?.resume()
        volumeWrite = nil
    }

    func selectInput(_ uid: String) -> Bool {
        inputSelections.append(uid)
        if failInputUID == uid { return false }
        if keepsTakingInput {
            simulateHeadsetHijack()
        } else {
            for index in inputs.indices { inputs[index].isCurrent = inputs[index].uid == uid }
        }
        return true
    }

    func simulateHeadsetHijack() {
        inputs = [
            ListedInput(uid: "built-in-mic", name: "MacBook Pro 麦克风", transport: kAudioDeviceTransportTypeBuiltIn, isCurrent: false),
            ListedInput(uid: "bt-hfp", name: "AirPods Hands-Free", transport: kAudioDeviceTransportTypeBluetooth, isCurrent: true),
            ListedInput(uid: "usb-mic", name: "Studio Mic", transport: kAudioDeviceTransportTypeUSB, isCurrent: false)
        ]
    }

    func setFailInput(_ uid: String?) { failInputUID = uid }
    func removeBuiltInMic() { inputs.removeAll { $0.uid == "built-in-mic" } }
    func forceRepeatedTakeovers() { keepsTakingInput = true; simulateHeadsetHijack() }
    func endRepeatedTakeovers() { keepsTakingInput = false }
}

@main enum V02AudioKeepAwakeHotKeyTests {
    @MainActor static func wait(_ predicate: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(3)
        while !(await predicate()) {
            precondition(Date() < deadline, "Timed out waiting for async condition")
            try! await Task.sleep(for: .milliseconds(2))
        }
    }

    @MainActor static func main() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)

        // 1. Battery case formatting and IOKit MAC property parsing.
        let withCase = BatteryReader.Levels(single: nil, left: 85, right: 90, casePercent: 70)
        precondition(withCase.subtitle == "L 85% · R 90% · 盒 70%")
        let withoutCase = BatteryReader.Levels(single: nil, left: 85, right: 90, casePercent: nil)
        precondition(withoutCase.subtitle == "L 85% · R 90%")
        precondition(SystemBluetoothCatalog.normalize(property: "04-b5-b2-7b-86-a1") == "04b5b27b86a1")
        precondition(SystemBluetoothCatalog.normalize(property: Data([0x04, 0xb5, 0xb2, 0x7b, 0x86, 0xa1])) == "04b5b27b86a1")
        precondition(SystemBluetoothCatalog.normalize(property: "not-a-mac") == nil)

        // 2. KeepAwakeController lifecycle, reuse, expiry, failure, and deinit cleanup.
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let awakeBackend = FakeKeepAwakeBackend()
        var awake: KeepAwakeController? = KeepAwakeController(backend: awakeBackend, now: { clock })
        awake!.start(duration: .minutes(30))
        precondition(awake!.state.active && awakeBackend.activations == 1 && awakeBackend.activeTokens.count == 1)
        precondition(awake!.state.remainingMinutes == 30 && awake!.state.summary == "防休眠中 · 剩余 30 分钟")
        awake!.start(duration: .minutes(60))
        precondition(awakeBackend.activations == 1, "Updating duration must reuse existing assertion")
        precondition(awake!.state.remainingMinutes == 60)
        clock = clock.addingTimeInterval(61 * 60)
        awake!.refreshRemaining()
        precondition(!awake!.state.active && awakeBackend.activeTokens.isEmpty && awakeBackend.deactivations == 1)
        awakeBackend.shouldFail = true
        awake!.start(duration: .indefinite)
        precondition(!awake!.state.active && awake!.state.message != nil)
        awakeBackend.shouldFail = false
        awake!.toggle()
        precondition(awake!.state.active && awakeBackend.activeTokens.count == 1)
        awake = nil
        precondition(awakeBackend.activeTokens.isEmpty, "Deinit must release any active power assertion")

        // 3. HotKeyCombo validation & GlobalHotKeyCenter.
        precondition(!HotKeyCombo(keyCode: UInt32(kVK_ANSI_A), carbonModifiers: 0).isValid)
        precondition(!HotKeyCombo(keyCode: UInt32(kVK_Command), carbonModifiers: UInt32(cmdKey)).isValid)
        let comboA = HotKeyCombo(keyCode: UInt32(kVK_ANSI_H), carbonModifiers: UInt32(cmdKey | optionKey))
        let comboB = HotKeyCombo(keyCode: UInt32(kVK_ANSI_K), carbonModifiers: UInt32(cmdKey | controlKey))
        precondition(comboA.isValid && comboA.displayString == "⌥⌘H")

        // 4. AppModel audio volume, mute, hidden outputs, mic lock, and hotkey integration.
        let suite = "app.hasp.v02.audio.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let rig = FakeAudioRig()
        let hotKeyBackend = FakeHotKeyBackend()
        let model = AppModel(
            services: SwitchServices(
                appearance: { _ in true },
                audio: { _ in true },
                device: { _, _ in true },
                snapshot: { _ in await rig.snapshot(includeHidden: false) },
                snapshotWithHiddenAudio: { _, hidden in await rig.snapshot(includeHidden: hidden) },
                applyVolume: { await rig.applyVolume($0) },
                selectInput: { await rig.selectInput($0) }
            ),
            store: SettingsStore(defaults: defaults),
            hotKeyBackend: hotKeyBackend
        )
        model.requestHardwareRefresh(includeBattery: false)
        await model.finishHardwareRefresh()
        precondition(model.audioState.volume?.volume == 0.6 && model.audioState.audioInputs.count == 2)
        precondition(model.outputs.count == 1)

        model.setShowAllAudioOutputs(true)
        await model.finishHardwareRefresh()
        let hiddenLog = await rig.includeHiddenLog
        precondition(model.outputs.count == 2 && hiddenLog.last == true)

        model.toggleOutputMute()
        await wait { await rig.muteWrites == [true] }
        model.setOutputVolume(0.35)
        await wait { await rig.volumeCommands.last?.scalar == 0.35 }
        await model.finishHardwareRefresh()
        precondition(model.audioState.volume?.muted == false && model.audioState.volume?.volume == 0.35)

        // Capture an old hardware snapshot and hold the slider write while
        // clicking mute. Only the serialized command may apply the newer mute.
        await rig.delaySnapshot()
        model.requestHardwareRefresh(includeBattery: false)
        await wait { await rig.snapshotRead != nil }
        await rig.delayVolume()
        model.setOutputVolume(0.8)
        await wait { await rig.volumeWrite != nil }
        let writesBeforeMute = await rig.volumeCommands.count
        model.toggleOutputMute()
        precondition(model.audioState.volume?.muted == true)
        try await Task.sleep(for: .milliseconds(30))
        let writesWhileBlocked = await rig.volumeCommands.count
        precondition(writesWhileBlocked == writesBeforeMute, "Mute must wait for the previous volume write")
        await rig.releaseVolume()
        await wait { await rig.volume.muted }
        await rig.delaySnapshot()
        await rig.releaseSnapshot()
        await wait { await rig.snapshotRead != nil }
        precondition(model.audioState.volume?.muted == true && model.audioState.volume?.volume == 0.8,
                     "A delayed pre-command snapshot must not replace post-command state")
        await rig.releaseSnapshot()
        await model.finishHardwareRefresh()
        let writtenVolume = await rig.volume
        precondition(writtenVolume.deviceUID == "mac" && writtenVolume.muted && writtenVolume.volume == 0.8)

        // Lock built-in mic, then simulate headset hijack.
        model.toggleLockCurrentAudioInput()
        precondition(model.audioState.lockedInputUID == "built-in-mic")
        await rig.simulateHeadsetHijack()
        model.requestHardwareRefresh(includeBattery: false)
        await wait { await rig.inputSelections == ["built-in-mic"] }
        await model.finishHardwareRefresh()
        precondition(model.audioState.audioInputs.first(where: \.isCurrent)?.uid == "built-in-mic")

        // Two consecutive failures pause enforcement. A disappearing
        // locked device clears the pause and a reconnect can be restored.
        await rig.simulateHeadsetHijack()
        await rig.setFailInput("built-in-mic")
        model.requestHardwareRefresh(includeBattery: false)
        await wait { model.audioState.inputLockPaused }
        let afterFailures = await rig.inputSelections.count
        precondition(afterFailures == 3, "One successful restore and two failures before pausing")
        for _ in 0..<2 {
            model.requestHardwareRefresh(includeBattery: false)
            await model.finishHardwareRefresh()
        }
        let pausedSelections = await rig.inputSelections.count
        precondition(pausedSelections == afterFailures)

        await rig.removeBuiltInMic()
        model.requestHardwareRefresh(includeBattery: false)
        await model.finishHardwareRefresh()
        precondition(!model.audioState.audioInputs.contains { $0.uid == "built-in-mic" } && !model.audioState.inputLockPaused)
        await rig.setFailInput(nil)
        await rig.simulateHeadsetHijack()
        model.requestHardwareRefresh(includeBattery: false)
        await wait { model.audioState.audioInputs.first(where: \.isCurrent)?.uid == "built-in-mic" }
        let afterReconnect = await rig.inputSelections.count
        precondition(afterReconnect == afterFailures + 1)

        // A headset can keep taking over even when each restore succeeds.
        model.toggleLockCurrentAudioInput()
        model.toggleLockCurrentAudioInput()
        await rig.forceRepeatedTakeovers()
        model.requestHardwareRefresh(includeBattery: false)
        await wait { model.audioState.inputLockPaused }
        let afterTakeovers = await rig.inputSelections.count
        precondition(afterTakeovers == afterReconnect + 3, "Successful restores also count toward the retry budget")

        // Manual input selection clears the pause and updates the lock.
        await rig.endRepeatedTakeovers()
        let usb = model.audioState.audioInputs.first(where: { $0.uid == "usb-mic" })!
        model.selectAudioInput(usb)
        await wait { await rig.inputSelections.last == "usb-mic" }
        precondition(model.audioState.lockedInputUID == "usb-mic" && !model.audioState.inputLockPaused)

        // GlobalHotKeyCenter wiring.
        var triggered: [HotKeyAction] = []
        model.hotKeys.onAction = { triggered.append($0) }
        precondition(model.setHotKey(comboA, for: .toggleKeepAwake))
        precondition(hotKeyBackend.registered[HotKeyAction.toggleKeepAwake.carbonID] == comboA)
        precondition(model.setHotKey(comboA, for: .toggleFold), "Reassigning combo moves it without conflict")
        precondition(model.settingsState.hotKeys[.toggleKeepAwake] == nil)
        precondition(model.settingsState.hotKeys[.toggleFold] == comboA)
        precondition(model.setHotKey(comboB, for: .togglePanel))
        let unavailable = HotKeyCombo(keyCode: UInt32(kVK_ANSI_U), carbonModifiers: UInt32(cmdKey | optionKey))
        hotKeyBackend.failNext = true
        precondition(!model.setHotKey(unavailable, for: .togglePanel))
        hotKeyBackend.failNext = true
        precondition(!model.setHotKey(comboA, for: .togglePanel), "Failed move restores the donor binding")
        precondition(hotKeyBackend.registered == [
            HotKeyAction.togglePanel.carbonID: comboB, HotKeyAction.toggleFold.carbonID: comboA
        ])
        precondition(model.settingsState.hotKeys == [.togglePanel: comboB, .toggleFold: comboA])
        precondition(SettingsStore(defaults: defaults).hotKeys == model.settingsState.hotKeys)
        hotKeyBackend.onTrigger?(HotKeyAction.toggleFold.carbonID)
        precondition(triggered == [.toggleFold])
        model.suspendHotKeys(true)
        hotKeyBackend.onTrigger?(HotKeyAction.togglePanel.carbonID)
        precondition(triggered == [.toggleFold], "Suspended hotkeys must ignore triggers during recording")
        model.suspendHotKeys(false)
        hotKeyBackend.onTrigger?(HotKeyAction.togglePanel.carbonID)
        precondition(triggered == [.toggleFold, .togglePanel])

        // 5. Render PanelView & SettingsView offscreen without breaking NSSwitch or sizing.
        let artifactDir = CommandLine.arguments.dropFirst().first.map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let artifactDir {
            try FileManager.default.createDirectory(at: artifactDir, withIntermediateDirectories: true)
        }
        model.startKeepAwake(.minutes(45))
        model.menuBarIcons = [
            MenuBarIcon(id: "com.electron.lark.pid.1.status.0", name: "飞书", status: "在线"),
            MenuBarIcon(id: "com.openai.codex.pid.2.status.0", name: "ChatGPT"),
            MenuBarIcon(id: "system.WiFi", name: "Wi-Fi", status: "Office-5G")
        ]
        model.menuBarFolded = false
        renderOffscreenViews(model: model, artifactDir: artifactDir)

        print("PASS: v0.2 audio volume/mute, mic lock, battery case, keep-awake, global hotkeys, and offscreen panel/settings checks passed")
    }

    @MainActor static func writePNG(_ view: NSView, to url: URL?) {
        guard let url, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        try? bitmap.representation(using: .png, properties: [:])?.write(to: url)
    }

    @MainActor static func renderOffscreenViews(model: AppModel, artifactDir: URL?) {
        for dark in [false, true] {
            model.menuBarFolded = false
            let host = NSHostingView(rootView: PanelView(maximumHeight: 640).environment(model)
                .environment(\.colorScheme, dark ? .dark : .light)
                .background(dark ? Color(white: 0.13) : Color(white: 0.96)))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 800),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.contentView = host
            for _ in 0..<4 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                host.layoutSubtreeIfNeeded()
                window.setContentSize(host.fittingSize)
            }
            precondition(!window.isVisible)
            precondition(abs(host.fittingSize.width - 320) < 1 && host.fittingSize.height <= 640)
            func firstSwitch(_ view: NSView) -> NSSwitch? {
                if let control = view as? NSSwitch { return control }
                return view.subviews.lazy.compactMap(firstSwitch).first
            }
            let foldSwitch = firstSwitch(host)!
            precondition(foldSwitch.state == .off, "Header/Sound additions must not introduce an NSSwitch ahead of MenuBarFoldSwitch")

            model.menuBarFolded = true
            for _ in 0..<4 {
                RunLoop.main.run(until: Date().addingTimeInterval(0.02))
                host.layoutSubtreeIfNeeded()
                window.setContentSize(host.fittingSize)
            }
            precondition(!window.isVisible && abs(host.fittingSize.width - 320) < 1 && host.fittingSize.height <= 640)
            writePNG(host, to: artifactDir?.appendingPathComponent("v02-panel-\(dark ? "dark" : "light").png"))
        }
        model.menuBarFolded = false

        let settingsHost = NSHostingView(rootView: SettingsView().environment(model))
        let settingsWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 560, height: 540),
                                      styleMask: [.borderless], backing: .buffered, defer: false)
        settingsWindow.appearance = NSAppearance(named: .aqua)
        settingsWindow.contentView = settingsHost
        settingsWindow.setContentSize(NSSize(width: 560, height: 540))
        for _ in 0..<4 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
            settingsHost.layoutSubtreeIfNeeded()
        }
        precondition(!settingsWindow.isVisible && abs(settingsHost.bounds.width - 560) < 1)
        writePNG(settingsHost, to: artifactDir?.appendingPathComponent("v02-settings-light.png"))
    }
}
