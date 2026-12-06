import AppKit
import Carbon.HIToolbox
import Foundation
enum HotKeyAction: String, CaseIterable, Codable, Identifiable, Sendable {
    case togglePanel, toggleFold, toggleAppearance, toggleKeepAwake
    var id: String { rawValue }
    var title: String { switch self {
        case .togglePanel: "打开 Hasp 面板"; case .toggleFold: "折叠或展开状态栏"
        case .toggleAppearance: "切换深浅外观"; case .toggleKeepAwake: "切换防休眠" } }
    var carbonID: UInt32 { switch self { case .togglePanel: 1; case .toggleFold: 2; case .toggleAppearance: 3; case .toggleKeepAwake: 4 } }
    init?(carbonID: UInt32) {
        guard let action = Self.allCases.first(where: { $0.carbonID == carbonID }) else { return nil }
        self = action }
}
struct HotKeyCombo: Codable, Equatable, Hashable, Sendable {
    var keyCode: UInt32, carbonModifiers: UInt32
    private static let modifierKeyCodes = Set([
        kVK_Command, kVK_RightCommand, kVK_Shift, kVK_RightShift, kVK_CapsLock,
        kVK_Option, kVK_RightOption, kVK_Control, kVK_RightControl, kVK_Function].map { UInt32($0) })
    private static let modifiers: [(flag: NSEvent.ModifierFlags, bit: UInt32, symbol: String)] = [
        (.control, UInt32(controlKey), "⌃"), (.option, UInt32(optionKey), "⌥"), (.shift, UInt32(shiftKey), "⇧"), (.command, UInt32(cmdKey), "⌘")]
    var isValid: Bool { carbonModifiers & UInt32(cmdKey | controlKey | optionKey) != 0 && !Self.modifierKeyCodes.contains(keyCode) }
    init(keyCode: UInt32, carbonModifiers: UInt32) { self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers & UInt32(cmdKey | controlKey | optionKey | shiftKey) }
    init?(event: NSEvent) {
        guard event.type == .keyDown else { return nil }; let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let carbon = Self.modifiers.reduce(0) { flags.contains($1.flag) ? $0 | $1.bit : $0 }
        self.init(keyCode: UInt32(event.keyCode), carbonModifiers: carbon); guard isValid else { return nil } }
    var displayString: String { let prefix = Self.modifiers.filter { carbonModifiers & $0.bit != 0 }.map(\.symbol).joined()
        return prefix + (Self.fixedKeyLabels[keyCode] ?? Self.translateKeyCode(keyCode) ?? "Key \(keyCode)") }
    private static func translateKeyCode(_ keyCode: UInt32) -> String? {
        guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let layoutData = unsafeBitCast(raw, to: CFData.self); guard let bytes = CFDataGetBytePtr(layoutData) else { return nil }
        let keyboardLayout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self); var deadKeyState: UInt32 = 0
        var chars = [UniChar](repeating: 0, count: 4), length = 0
        let status = UCKeyTranslate(keyboardLayout, UInt16(keyCode), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeyState, chars.count, &length, &chars)
        guard status == noErr, length > 0 else { return nil }
        let string = String(utf16CodeUnits: chars, count: length).trimmingCharacters(in: .whitespacesAndNewlines)
        return string.isEmpty ? nil : string.uppercased() }
    private static let fixedKeyLabels: [UInt32: String] = { let special: [(Int, String)] = [
            (kVK_Return, "↩"), (kVK_Tab, "⇥"), (kVK_Space, "Space"), (kVK_Delete, "⌫"), (kVK_ForwardDelete, "⌦"),
            (kVK_Escape, "⎋"), (kVK_LeftArrow, "←"), (kVK_RightArrow, "→"), (kVK_DownArrow, "↓"), (kVK_UpArrow, "↑"),
            (kVK_Home, "↖"), (kVK_End, "↘"), (kVK_PageUp, "⇞"), (kVK_PageDown, "⇟")]
        let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12]; let ansi = [
            kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H,
            kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P,
            kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
            kVK_ANSI_Y, kVK_ANSI_Z, kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
            kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9, kVK_ANSI_Minus, kVK_ANSI_Equal, kVK_ANSI_LeftBracket,
            kVK_ANSI_RightBracket, kVK_ANSI_Backslash, kVK_ANSI_Semicolon, kVK_ANSI_Quote, kVK_ANSI_Comma,
            kVK_ANSI_Period, kVK_ANSI_Slash, kVK_ANSI_Grave]
        let labels = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-=[]\\;',./`").map(String.init); let functionLabels = (1...12).map { "F\($0)" }
        let pairs = special + Array(zip(functionKeys, functionLabels)) + Array(zip(ansi, labels))
        return Dictionary(uniqueKeysWithValues: pairs.map { (UInt32($0.0), $0.1) }) }()
}
@MainActor protocol HotKeyBackend: AnyObject { func register(id: UInt32, combo: HotKeyCombo) -> Bool
    func unregister(id: UInt32); func unregisterAll()
    var onTrigger: (@MainActor (UInt32) -> Void)? { get set }
}
@MainActor final class CarbonHotKeyBackend: HotKeyBackend { private static let signature: OSType = 0x48415350 // 'HASP'
    private var refs: [UInt32: EventHotKeyRef] = [:], handlerRef: EventHandlerRef?
    var onTrigger: (@MainActor (UInt32) -> Void)?
    private static let callback: EventHandlerUPP = { _, event, userData in
        guard let event, let userData else { return OSStatus(eventNotHandledErr) }
        var hotKeyID = EventHotKeyID(); let status = GetEventParameter(
            event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
            nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID)
        guard status == noErr, hotKeyID.signature == CarbonHotKeyBackend.signature else { return OSStatus(eventNotHandledErr) }
        let id = hotKeyID.id, backend = Unmanaged<CarbonHotKeyBackend>.fromOpaque(userData).takeUnretainedValue()
        MainActor.assumeIsolated { backend.onTrigger?(id) }; return noErr }
    private func installHandlerIfNeeded() -> Bool {
        guard handlerRef == nil else { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let status = InstallEventHandler(
            GetApplicationEventTarget(), Self.callback, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        return status == noErr }
    func register(id: UInt32, combo: HotKeyCombo) -> Bool {
        guard combo.isValid, installHandlerIfNeeded() else { return false }
        unregister(id: id); let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var ref: EventHotKeyRef?; let status = RegisterEventHotKey(
            combo.keyCode, combo.carbonModifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return false }
        refs[id] = ref; return true }
    func unregister(id: UInt32) {
        guard let ref = refs.removeValue(forKey: id) else { return }
        UnregisterEventHotKey(ref) }
    func unregisterAll() { refs.values.forEach { UnregisterEventHotKey($0) }; refs.removeAll() }
    isolated deinit { unregisterAll(); if let handlerRef { RemoveEventHandler(handlerRef) } }
}
@MainActor final class GlobalHotKeyCenter { private let backend: any HotKeyBackend
    private(set) var assignments: [HotKeyAction: HotKeyCombo] = [:]
    private(set) var suspended = false; var onAction: (@MainActor (HotKeyAction) -> Void)?
    init(backend: (any HotKeyBackend)? = nil) { self.backend = backend ?? CarbonHotKeyBackend(); self.backend.onTrigger = { [weak self] id in
            guard let self, !self.suspended, let action = HotKeyAction(carbonID: id) else { return }
            self.onAction?(action) } }
    @discardableResult func apply(_ map: [HotKeyAction: HotKeyCombo]) -> [HotKeyAction: Bool] { backend.unregisterAll()
        var accepted: [HotKeyAction: HotKeyCombo] = [:]; var results: [HotKeyAction: Bool] = [:]
        var usedCombos = Set<HotKeyCombo>()
        for action in HotKeyAction.allCases {
            guard let combo = map[action] else { continue }
            guard combo.isValid, usedCombos.insert(combo).inserted else { results[action] = false; continue }
            let ok = suspended || backend.register(id: action.carbonID, combo: combo); results[action] = ok
            if ok { accepted[action] = combo } }
        assignments = accepted; return results }
    @discardableResult func set(_ combo: HotKeyCombo?, for action: HotKeyAction) -> Bool {
        guard let combo else { backend.unregister(id: action.carbonID); assignments.removeValue(forKey: action); return true }
        guard combo.isValid else { return false }
        let previous = assignments[action]; if previous == combo { return true }
        let donor = assignments.first { $0.value == combo }?.key
        if !suspended {
            if let donor { backend.unregister(id: donor.carbonID) }
            if !backend.register(id: action.carbonID, combo: combo) {
                if let previous { _ = backend.register(id: action.carbonID, combo: previous) }
                if let donor { _ = backend.register(id: donor.carbonID, combo: combo) }; return false } }
        if let donor { assignments.removeValue(forKey: donor) }
        assignments[action] = combo; return true }
    func setSuspended(_ suspended: Bool) {
        guard self.suspended != suspended else { return }
        self.suspended = suspended
        if suspended { backend.unregisterAll() } else { apply(assignments) } }
    func unregisterAll() { backend.unregisterAll() }
}
