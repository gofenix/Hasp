import AppKit
import SwiftUI
/// Each child observes only its own audio state, so dragging the volume leaves the device rows alone.
struct SoundSection: View {
    let model: AppModel
    var initiallyExpanded = false
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionTitle(title: "声音")
            SoundVolumeSubSection(model: model)
            SoundOutputsSubSection(model: model, initiallyExpanded: initiallyExpanded)
            SoundInputSubSection(model: model) } } }
struct SoundVolumeSubSection: View {
    let model: AppModel
    var body: some View {
        if let volume = model.audioState.volume, volume.canAdjustVolume || volume.canMute {
            VolumeControlRow(volume: volume, onSetVolume: model.setOutputVolume, onToggleMute: model.toggleOutputMute)
                .padding(.bottom, 5) } } }
struct SoundInputSubSection: View {
    let model: AppModel
    var body: some View {
        let state = model.audioState
        if !state.audioInputs.isEmpty {
            Divider().opacity(0.55).padding(.vertical, 4)
            AudioInputRow(inputs: state.audioInputs, lockedUID: state.lockedInputUID, lockedName: state.lockedInputName,
                          onSelect: model.selectAudioInput, onToggleLock: model.toggleLockCurrentAudioInput)
            if state.inputLockPaused { panelSecondaryText("麦克风切换过于频繁，已暂停自动锁定").padding(.leading, PanelLayout.textInset) } } } }
struct SoundOutputsSubSection: View {
    let model: AppModel
    @State private var expanded: Bool
    init(model: AppModel, initiallyExpanded: Bool = false) {
        self.model = model; _expanded = State(initialValue: initiallyExpanded) }
    private var groups: (available: [OutputItem], featured: OutputItem?, more: [OutputItem]) {
        var available: [OutputItem] = [], paired: [OutputItem] = [], recentIndex = 0
        let recentID = model.audioState.recentHeadphoneID
        for item in model.audioState.outputs {
            if !item.isInPairedGroup { available.append(item); continue }
            if item.id == recentID { recentIndex = paired.count }
            paired.append(item) }
        let featured = paired.isEmpty ? nil : paired.remove(at: recentIndex)
        return (available, featured, paired) }
    var body: some View {
        let (available, featured, more) = groups
        if available.isEmpty { panelNote("没有可用的输出").padding(.vertical, 10) }
        ForEach(available, content: row)
        if let featured {
            row(featured)
            if !more.isEmpty {
                PanelDisclosure(title: "更多耳机 · \(more.count)", expanded: $expanded) { ForEach(more, content: row) } } } }
    private func row(_ item: OutputItem) -> some View {
        SoundOutputRow(item: item, onUse: { model.activateOutput(item) },
                       onDisconnect: { model.disconnectOutput(item) }) } }
private struct VolumeControlRow: View {
    let volume: OutputVolumeState
    let onSetVolume: (Float) -> Void, onToggleMute: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var symbol: String {
        if volume.muted || volume.volume <= 0.005 { return "speaker.slash.fill" }
        let waves = volume.volume < 0.34 ? 1 : (volume.volume < 0.67 ? 2 : 3)
        return "speaker.wave.\(waves).fill"
    }
    private var label: String { volume.muted ? "静音" : "\(Int((max(0, min(1, volume.volume)) * 100).rounded()))%" }
    var body: some View {
        HStack(spacing: 6) {
            VolumeScrubber(level: volume.volume, muted: volume.muted, label: label,
                           adjustable: volume.canAdjustVolume, onAdjust: onSetVolume)
                .overlay(alignment: .leading) {
                    Button(action: onToggleMute) {
                        Image(systemName: symbol).font(.system(size: 12, weight: .medium))
                            .foregroundStyle(volume.muted ? Color(nsColor: .secondaryLabelColor) : .black.opacity(0.75))
                            .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                            .animation(reduceMotion ? nil : .default, value: symbol)
                            .frame(width: 24, height: 24).contentShape(Circle())
                    }.buttonStyle(.plain).disabled(!volume.canMute)
                        .help(volume.muted ? "取消静音" : "静音")
                        .accessibilityLabel(volume.muted ? "取消静音" : "静音")
                }
            Text(label).font(.system(size: 11, weight: .medium)).monospacedDigit()
                .foregroundStyle(.primary.opacity(0.72)).frame(width: 32, alignment: .trailing)
                .accessibilityHidden(true)
        }.frame(height: 24)
    }
}
private struct VolumeScrubber: View {
    let level: Float, muted: Bool, label: String, adjustable: Bool
    let onAdjust: (Float) -> Void
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focused: Bool
    @State private var keyboardFocus = false
    private var dark: Bool { colorScheme == .dark }
    private let diameter: CGFloat = 24

    var body: some View {
        GeometryReader { geometry in
            let travel = max(0, geometry.size.width - diameter)
            let fillWidth = diameter + CGFloat(max(0, min(1, level))) * travel
            ZStack(alignment: .leading) {
                Capsule().fill(dark ? .white.opacity(0.18) : .black.opacity(0.12))
                Capsule().fill(.white.opacity(muted ? 0.25 : (dark ? 0.88 : 0.96)))
                    .frame(width: fillWidth)
                    .shadow(color: .black.opacity(dark ? 0.18 : 0.10), radius: 1.5, y: 0.5)
            }
            .overlay {
                if focused && keyboardFocus { Capsule().strokeBorder(Color.accentColor.opacity(0.65), lineWidth: 1) }
            }
            .contentShape(Capsule())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard adjustable, travel > 0 else { return }
                keyboardFocus = false
                focused = true
                setLevel(Float((value.location.x - diameter) / travel))
            })
        }.frame(height: diameter)
        .focusable(adjustable, interactions: .edit).focused($focused).focusEffectDisabled()
        .onChange(of: focused) { _, active in keyboardFocus = active && NSApp.currentEvent?.type == .keyDown }
        .onKeyPress(keys: [.leftArrow, .downArrow, .rightArrow, .upArrow]) { press in
            guard adjustable else { return .ignored }
            keyboardFocus = true
            step(press.key == .leftArrow || press.key == .downArrow ? -0.05 : 0.05)
            return .handled
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("输出音量").accessibilityValue(label)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(0.05)
            case .decrement: step(-0.05)
            @unknown default: break
            }
        }
        .disabled(!adjustable)
    }

    private func step(_ delta: Float) { setLevel(level + delta) }
    private func setLevel(_ value: Float) {
        let next = max(0, min(1, value))
        if adjustable && (next != level || (muted && next > 0)) { onAdjust(next) }
    }
}
private struct AudioInputRow: View {
    let inputs: [ListedInput]
    let lockedUID: String?, lockedName: String?
    let onSelect: (ListedInput) -> Void, onToggleLock: () -> Void
    private var isLocked: Bool { lockedUID != nil }
    private var inputName: String {
        if let lockedUID { return inputs.first { $0.uid == lockedUID }?.name ?? "等待 \(lockedName ?? "已锁定麦克风")" }
        return (inputs.first(where: \.isCurrent) ?? inputs.first)?.name ?? "默认输入" }
    var body: some View { PanelRow(height: 34) {
            PanelIcon(symbol: isLocked ? "mic.fill" : "mic", symbolPointSize: 14, active: isLocked)
            VStack(alignment: .leading, spacing: 1) {
                Text(inputName).lineLimit(1)
                HStack(spacing: 4) {
                    panelSecondaryText("麦克风")
                    if isLocked {
                        Label("已锁定", systemImage: "lock.fill").font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.primary.opacity(0.8))
                    } } }
            Spacer(minLength: 4)
            Menu {
                ForEach(inputs) { input in checkedMenuButton(input.name, checked: input.isCurrent) { onSelect(input) } }
                Divider(); Button(isLocked ? "取消锁定麦克风" : "锁定当前麦克风（防蓝牙降音质）", action: onToggleLock)
            } label: {
                PanelMenuLabel(title: "切换")
            }.panelGlassMenu().help("选择或锁定默认麦克风").accessibilityLabel("麦克风输入") } } }
struct PanelMenuLabel: View {
    let title: String
    var body: some View {
        Text(title)
            .font(PanelLayout.secondaryFont)
            .foregroundStyle(Color(nsColor: .labelColor))
    }
}
struct PanelActionPill: View {
    let title: String
    var body: some View {
        Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(Color(nsColor: .labelColor))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .glassEffect(.regular.interactive(), in: .capsule)
    }
}
extension Menu {
    func panelGlassMenu() -> some View {
        menuStyle(.borderlessButton).menuIndicator(.visible).controlSize(.small).fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 3).glassEffect(.regular.interactive(), in: .capsule)
    }
}
struct PanelDisclosure<Content: View>: View {
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder let content: () -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View { VStack(spacing: 0) {
            Button { expanded.toggle() } label: { PanelRow(height: 28) {
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: expanded)
                        .frame(width: PanelLayout.iconSize)
                    Text(title).font(PanelLayout.secondaryFont); Spacer(minLength: 0)
                }.foregroundStyle(.primary.opacity(0.72))
            }.buttonStyle(.plain).accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded { VStack(spacing: 0, content: content) } } } }
struct SoundOutputRow: View {
    let item: OutputItem
    let onUse: () -> Void, onDisconnect: () -> Void
    @State private var hovered = false
    private var canDisconnect: Bool { item.bluetoothAddress != nil && item.connected }
    private var status: String {
        if let failure = item.failure {
            return switch failure {
            case .connection: "连接失败"
            case .routing: item.connected ? "已连接，声音切换失败" : "声音切换失败"
            case .disconnection: "断开失败"
            } }
        if item.pending { return item.subtitle }
        let battery = item.battery.map { " · \($0)" } ?? ""
        if item.isCurrent { return (item.bluetoothAddress != nil ? "蓝牙" : item.kind.label) + battery }
        if item.bluetoothAddress != nil { return item.connected ? "蓝牙 · 已连接" + battery : (item.failed ? "连接失败" : "") }
        return item.kind.label }
    @ViewBuilder private var trailing: some View {
        if item.pending { ProgressView().controlSize(.small) }
        else if item.failure == .disconnection { actionChip("重试断开") }
        else if item.failure != nil || item.failed { actionChip("重试") }
        else if item.isCurrent {
            Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
                .frame(width: PanelLayout.accessoryWidth)
        } else if item.bluetoothAddress != nil && !item.connected { actionChip("连接") } }
    private func actionChip(_ title: String) -> some View { PanelActionPill(title: title) }
    var body: some View {
            PanelRow {
                Button(action: onUse) { PanelRow {
                        PanelIcon(symbol: item.symbolName, active: item.isCurrent || item.connected)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).foregroundStyle(.primary).fontWeight(item.isCurrent ? .medium : .regular).lineLimit(1)
                            if !status.isEmpty { panelSecondaryText(status).lineLimit(1) } }
                        Spacer(minLength: 4); trailing
                    }
                }.buttonStyle(.plain).disabled(item.pending).help("\(item.name)\n\(item.subtitle)")
                .accessibilityLabel("\(item.name)，\(item.subtitle)")
                .accessibilityValue(item.isCurrent ? "当前声音输出" : item.failure == .disconnection ? "重试断开" : item.actionTitle)
                if canDisconnect { PanelMoreMenu {
                        Button(item.failure == .disconnection ? "重试断开蓝牙连接" : "断开蓝牙连接", action: onDisconnect)
                            .disabled(item.pending)
                    }.help("\(item.name)的连接操作").accessibilityLabel("\(item.name)的连接操作") } }
        .background {
            if hovered && !item.pending { RoundedRectangle(cornerRadius: 10).fill(.primary.opacity(0.05)) }
        }
        .onHover { hovered = $0 }
        .contextMenu { if canDisconnect { Button("断开蓝牙连接", action: onDisconnect).disabled(item.pending) } } } }
struct PanelHeader: View {
    var state: ScreenLockState
    var keepAwake: KeepAwakeState = KeepAwakeState()
    var lock: () -> Void
    var onToggleKeepAwake: () -> Void = {}
    var onSelectKeepAwakeDuration: (KeepAwakeDuration) -> Void = { _ in }
    var body: some View { VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(nsImage: HaspGlyph.menuBarImage).resizable().renderingMode(.template)
                    .frame(width: 14, height: 14).foregroundStyle(.primary).accessibilityHidden(true)
                Text("Hasp").font(.system(size: 13, weight: .medium)).tracking(-0.2); Spacer(minLength: 8)
                if keepAwake.active {
                    Button(action: onToggleKeepAwake) {
                        Text(keepAwake.remainingMinutes == nil ? "防休眠中" : keepAwake.summary)
                            .font(.system(size: 11, weight: .medium)).monospacedDigit().lineLimit(1)
                            .frame(height: 28).contentShape(Rectangle())
                    }.buttonStyle(.plain).help("关闭防休眠")
                        .accessibilityLabel("关闭防休眠").accessibilityValue(keepAwake.summary) }
                HStack(spacing: 4) {
                HeaderIconButton(symbol: keepAwake.active ? "cup.and.saucer.fill" : "cup.and.saucer", pointSize: 13,
                                 label: "防休眠", identifier: "hasp.keep-awake",
                                 help: (keepAwake.active ? keepAwake.summary : "保持唤醒") + " · 右键选择时长",
                                 accessibilityValue: keepAwake.active ? keepAwake.summary : "已关闭",
                                 highlighted: keepAwake.active, action: onToggleKeepAwake).contextMenu {
                        ForEach(KeepAwakeDuration.presets, id: \.self) { preset in
                            checkedMenuButton(preset.label, checked: keepAwake.active && keepAwake.duration == preset) {
                                onSelectKeepAwakeDuration(preset) } }
                        if keepAwake.active { Divider(); Button("关闭防休眠", action: onToggleKeepAwake) } }
                HeaderIconButton(symbol: "lock", pointSize: 14, label: "锁定屏幕", identifier: "hasp.lock-screen",
                                 help: "锁定屏幕 · ⌃⌘Q", enabled: !state.pending, action: lock) }
                    .glassEffect(.clear.interactive(), in: .capsule) }
            messageText(keepAwake.message); messageText(state.message) } }
    @ViewBuilder private func messageText(_ message: String?) -> some View { if let message { panelWrappedText(message) } } }
private struct HeaderIconButton: View {
    var symbol: String, pointSize: CGFloat, label: String, identifier: String, help: String
    var accessibilityValue: String? = nil
    var highlighted = false, enabled = true
    var action: () -> Void
    var body: some View {
        NativeHeaderIconButton(config: self).frame(width: 28, height: 28) } }
private struct NativeHeaderIconButton: NSViewRepresentable {
    let config: HeaderIconButton
    func makeCoordinator() -> Coordinator { Coordinator(config.action) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(image: image, target: context.coordinator, action: #selector(Coordinator.press))
        button.bezelStyle = .inline; button.isBordered = false
        button.setButtonType(.momentaryPushIn); button.setAccessibilityLabel(config.label)
        button.setAccessibilityIdentifier(config.identifier); return button }
    func updateNSView(_ button: NSButton, context: Context) {
        let old = context.coordinator.applied
        context.coordinator.action = config.action; context.coordinator.applied = config
        if old?.symbol != config.symbol || old?.pointSize != config.pointSize { button.image = image }
        if old?.enabled != config.enabled { button.isEnabled = config.enabled }
        if old?.highlighted != config.highlighted { button.contentTintColor = config.highlighted ? .labelColor : .secondaryLabelColor }
        if old?.help != config.help { button.toolTip = config.help }
        if let value = config.accessibilityValue, old?.accessibilityValue != value { button.setAccessibilityValue(value) } }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? { .init(width: 28, height: 28) }
    private struct SymbolKey: Hashable { var name: String, pointSize: CGFloat }
    private static var symbols: [SymbolKey: NSImage] = [:]
    private var image: NSImage {
        let key = SymbolKey(name: config.symbol, pointSize: config.pointSize)
        if let cached = Self.symbols[key] { return cached }
        let image = NSImage(systemSymbolName: config.symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: config.pointSize, weight: .medium))!
        Self.symbols[key] = image; return image }
    @MainActor final class Coordinator: NSObject {
        var applied: HeaderIconButton?
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func press() { action() } } }
struct AppearanceSelector: NSViewRepresentable {
    // SwiftUI can evaluate representable bindings off the main actor.
    let selection: AppearanceChoice
    let onSelect: @MainActor (AppearanceChoice) -> Void
    func makeCoordinator() -> Coordinator { Coordinator(onSelect: onSelect) }
    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: AppearanceChoice.allCases.map(\.rawValue),
            trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        control.segmentDistribution = .fillEqually; control.segmentStyle = .rounded; control.controlSize = .regular
        control.font = .systemFont(ofSize: 12)
        control.selectedSegmentBezelColor = .controlBackgroundColor
        control.setAccessibilityLabel("外观模式"); return control }
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.onSelect = onSelect
        let index = AppearanceChoice.allCases.firstIndex(of: selection) ?? 0
        if control.selectedSegment != index { control.selectedSegment = index } }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? PanelLayout.contentWidth, height: 26) }
    @MainActor final class Coordinator: NSObject {
        var onSelect: @MainActor (AppearanceChoice) -> Void
        init(onSelect: @escaping @MainActor (AppearanceChoice) -> Void) { self.onSelect = onSelect }
        @objc func changed(_ sender: NSSegmentedControl) {
            guard AppearanceChoice.allCases.indices.contains(sender.selectedSegment) else { return }
            onSelect(AppearanceChoice.allCases[sender.selectedSegment])
        } } }
struct MenuBarFoldSwitch: View {
    var state: MenuBarState
    var request: @MainActor (Bool) -> Void
    var body: some View { PanelToggle(title: "折叠状态栏", isOn: Binding(get: { state.switchOn }, set: request))
        .disabled(state.layoutPending).accessibilityHint(state.layoutPending ? state.progressDescription : "") } }
enum PanelAppearance {
    @MainActor static func apply(dark: Bool, to popover: NSPopover) {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        popover.appearance = appearance; popover.contentViewController?.view.appearance = appearance }
    @MainActor static func apply(dark: Bool, to panel: NSPanel) {
        panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    }
}
struct PanelModule<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        content().frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 7)
            .background { PanelSurface(radius: 14) }
    }
}
private struct PanelSurface: View {
    let radius: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let dark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let rim: [Color] = dark ? [.white.opacity(0.19), .white.opacity(0.055), .black.opacity(0.09)]
                                : [.white.opacity(0.72), .white.opacity(0.22), .black.opacity(0.055)]
        shape.fill(Color.black.opacity(dark ? 0.27 : 0.038))
            .overlay {
                if !dark { shape.fill(LinearGradient(colors: [.white.opacity(0.20), .clear], startPoint: .top, endPoint: .bottom)) }
            }
            .overlay { shape.strokeBorder(LinearGradient(colors: rim, startPoint: .top, endPoint: .bottom), lineWidth: 0.5) }
            .allowsHitTesting(false)
    }
}
enum PanelLayout {
    static let width: CGFloat = 320, inset: CGFloat = 10
    static let verticalInset: CGFloat = 10, iconSize: CGFloat = 28
    static let gap: CGFloat = 8, rowHeight: CGFloat = 44
    static let deviceRowHeight: CGFloat = 36, footerHeight: CGFloat = 30
    static let accessoryWidth: CGFloat = 22, batteryWidth: CGFloat = 32
    static let contentWidth = width - 2 * inset, textInset = iconSize + gap
    static let panelVerticalSpacing = 2 * verticalInset + 2 * gap
    static let secondaryFont = Font.system(size: 11) }
struct PanelRow<Content: View>: View {
    var height: CGFloat = PanelLayout.rowHeight
    @ViewBuilder let content: () -> Content
    var body: some View { HStack(spacing: PanelLayout.gap, content: content).font(.system(size: 13))
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: height).contentShape(Rectangle()) } }
struct PanelSectionTitle: View {
    let title: String
    var secondary = false
    var body: some View {
        Text(title)
            .font(.system(size: secondary ? 11 : 12, weight: .medium))
            .foregroundStyle(.primary.opacity(secondary ? 0.74 : 0.82))
            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 4) } }
struct PanelToggle: View {
    let title: String
    @Binding var isOn: Bool
    var body: some View {
        Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini).fixedSize() } }
struct PanelMoreMenu<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { Menu(content: content) {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
                .frame(width: PanelLayout.accessoryWidth, height: PanelLayout.iconSize)
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .frame(width: PanelLayout.accessoryWidth, height: PanelLayout.iconSize) } }
struct PanelIcon: View {
    let symbol: String
    var image: NSImage? = nil, symbolPointSize: CGFloat = 15, symbolWeight: Font.Weight = .regular
    var active = false
    var body: some View { Group {
            if let image { Image(nsImage: image).resizable().interpolation(.high).scaledToFit().frame(width: 22, height: 22)
                    .shadow(color: .black.opacity(0.14), radius: 1, y: 1) }
            else {
                Image(systemName: symbol).font(.system(size: symbolPointSize, weight: active ? .medium : symbolWeight))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(Color(nsColor: active ? .labelColor : .secondaryLabelColor))
                    .frame(width: PanelLayout.iconSize, height: PanelLayout.iconSize) }
        }.frame(width: PanelLayout.iconSize, height: PanelLayout.iconSize).accessibilityHidden(true) } }
enum HaspGlyph {
    static var path: CGPath { cachedPath }
    // An immutable copy, safe to read from any thread. Image drawing handlers are not tied to the main actor.
    private nonisolated(unsafe) static let cachedPath: CGPath = {
        let path = CGMutablePath()
        path.addRoundedRect(in: CGRect(x: 1, y: 3, width: 14, height: 2), cornerWidth: 1, cornerHeight: 1)
        path.addEllipse(in: CGRect(x: 2, y: 1, width: 6, height: 6))
        path.addRoundedRect(in: CGRect(x: 1, y: 11, width: 14, height: 2), cornerWidth: 1, cornerHeight: 1)
        path.addEllipse(in: CGRect(x: 8, y: 9, width: 6, height: 6))
        return path.copy()! }()
    private static let plainMenuBarImage = makeMenuBarImage(activeBadge: false)
    private static let badgedMenuBarImage = makeMenuBarImage(activeBadge: true)
    static var menuBarImage: NSImage { plainMenuBarImage }
    static func menuBarImage(activeBadge: Bool) -> NSImage { activeBadge ? badgedMenuBarImage : plainMenuBarImage }
    private static func makeMenuBarImage(activeBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState(); context.translateBy(x: 1, y: 1)
            context.addPath(path); context.setFillColor(NSColor.black.cgColor)
            context.fillPath(); context.restoreGState()
            if activeBadge {
                let dot = CGRect(x: 13.5, y: 13.5, width: 3.5, height: 3.5)
                context.saveGState(); context.setBlendMode(.clear)
                context.fillEllipse(in: dot.insetBy(dx: -1, dy: -1)); context.restoreGState()
                context.setFillColor(NSColor.black.cgColor)
                context.fillEllipse(in: dot) }
            return true }
        image.isTemplate = true; image.accessibilityDescription = "Hasp"; return image } }
@MainActor func panelNote(_ text: String, font: Font = PanelLayout.secondaryFont) -> some View {
    panelSecondaryText(text, font: font).modifier(PanelTextInset()) }
@MainActor func panelLink(_ title: String, action: @escaping () -> Void) -> some View {
    Button(title, action: action).buttonStyle(.plain).font(PanelLayout.secondaryFont).foregroundStyle(.primary)
        .modifier(PanelTextInset()) }
@MainActor func panelSecondaryText(_ text: String, font: Font = PanelLayout.secondaryFont) -> some View {
    Text(text).font(font).foregroundStyle(.primary.opacity(0.72)) }
@MainActor func panelWrappedText(_ text: String) -> some View {
    panelSecondaryText(text).fixedSize(horizontal: false, vertical: true) }
@MainActor func panelBatteryText(_ text: String) -> some View {
    panelSecondaryText(text).monospacedDigit().frame(width: PanelLayout.batteryWidth, alignment: .trailing) }
@MainActor func panelBatteryEmphasis(_ text: String) -> Bool {
    let digits = text.filter(\.isNumber)
    guard let value = Int(digits), (0...100).contains(value) else { return false }
    return value <= 20 }
private struct PanelTextInset: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, PanelLayout.textInset) } }
@MainActor private func checkedMenuButton(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) { if checked { Label(title, systemImage: "checkmark") } else { Text(title) } } }
