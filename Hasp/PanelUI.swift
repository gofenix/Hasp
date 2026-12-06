import AppKit
import SwiftUI
struct SoundSection: View {
    let model: AppModel
    private var state: AudioState
    @State private var expanded: Bool
    init(model: AppModel, initiallyExpanded: Bool = false) {
        self.model = model; state = model.audioState
        _expanded = State(initialValue: initiallyExpanded) }
    var body: some View {
        let available = state.outputs.filter { !$0.isInPairedGroup }, paired = state.outputs.filter(\.isInPairedGroup)
        let featured = paired.first { $0.id == state.recentHeadphoneID } ?? paired.first
        VStack(alignment: .leading, spacing: 0) {
            PanelSectionTitle(title: "声音输出")
            if let volume = state.volume, volume.canAdjustVolume || volume.canMute {
                VolumeControlRow(volume: volume, onSetVolume: model.setOutputVolume, onToggleMute: model.toggleOutputMute) }
            if available.isEmpty { panelNote("没有可用的输出").padding(.vertical, 10) }
            ForEach(available, content: row)
            if let featured {
                let title = paired.contains(where: \.connected) ? "已配对耳机" : "未连接的耳机"
                PanelSectionTitle(title: title).padding(.top, 12); row(featured)
                let more = paired.filter { $0.id != featured.id }
                if !more.isEmpty {
                    PanelDisclosure(title: "更多未连接耳机 · \(more.count)", expanded: $expanded) { ForEach(more, content: row) } } }
            if !state.audioInputs.isEmpty {
                AudioInputRow(inputs: state.audioInputs, lockedUID: state.lockedInputUID, lockedName: state.lockedInputName,
                              onSelect: model.selectAudioInput, onToggleLock: model.toggleLockCurrentAudioInput).padding(.top, 6)
                if state.inputLockPaused { panelSecondaryText("麦克风切换过于频繁，已暂停自动锁定").padding(.leading, PanelLayout.textInset) }
            } } }
    private func row(_ item: OutputItem) -> some View {
        SoundOutputRow(item: item, onUse: { model.activateOutput(item) },
                       onDisconnect: { model.disconnectOutput(item) }) } }
private struct VolumeControlRow: View {
    let volume: OutputVolumeState
    let onSetVolume: (Float) -> Void, onToggleMute: () -> Void
    private var symbol: String {
        if volume.muted || volume.volume <= 0.005 { return "speaker.slash.fill" }
        let waves = volume.volume < 0.34 ? 1 : (volume.volume < 0.67 ? 2 : 3)
        return "speaker.wave.\(waves).fill" }
    private var label: String { volume.muted ? "静音" : "\(Int((max(0, min(1, volume.volume)) * 100).rounded()))%" }
    var body: some View { PanelRow(height: 28) {
            Button(action: onToggleMute) {
                Image(systemName: symbol).font(.system(size: 13, weight: .medium))
                    .foregroundStyle(volume.muted ? .secondary : .primary)
                    .frame(width: PanelLayout.iconSize, height: PanelLayout.iconSize)
            }.buttonStyle(PanelActionStyle()).disabled(!volume.canMute).help(volume.muted ? "取消静音" : "静音")
            .accessibilityLabel(volume.muted ? "取消静音" : "静音")
            Slider(value: Binding(get: { Double(volume.muted ? 0 : volume.volume) },
                                  set: { onSetVolume(Float($0)) }), in: 0...1).controlSize(.small)
            .disabled(!volume.canAdjustVolume).accessibilityLabel("输出音量").accessibilityValue(label)
            panelBatteryText(label)
        }.padding(.bottom, 2) } }
private struct AudioInputRow: View {
    let inputs: [ListedInput]
    let lockedUID: String?, lockedName: String?
    let onSelect: (ListedInput) -> Void, onToggleLock: () -> Void
    private var isLocked: Bool { lockedUID != nil }
    private var subtitle: String {
        if let lockedUID { return inputs.first { $0.uid == lockedUID }?.name ?? "等待 \(lockedName ?? "已锁定麦克风")" }
        return (inputs.first(where: \.isCurrent) ?? inputs.first)?.name ?? "默认输入" }
    var body: some View { PanelRow(height: 34) {
            PanelIcon(symbol: isLocked ? "mic.fill" : "mic", symbolPointSize: 14)
            VStack(alignment: .leading, spacing: 1) { HStack(spacing: 4) {
                    Text("麦克风")
                    if isLocked { Text("已锁定").font(.system(size: 10, weight: .medium)).foregroundStyle(.blue) } }
                panelSecondaryText(subtitle).lineLimit(1) }
            Spacer(minLength: 4)
            Menu {
                ForEach(inputs) { input in checkedMenuButton(input.name, checked: input.isCurrent) { onSelect(input) } }
                Divider(); Button(isLocked ? "取消锁定麦克风" : "锁定当前麦克风（防蓝牙降音质）", action: onToggleLock)
            } label: {
                HStack(spacing: 3) {
                    Text("切换"); Image(systemName: "chevron.up.chevron.down").font(.system(size: 9))
                }.font(PanelLayout.secondaryFont).foregroundStyle(.secondary)
            }.menuStyle(.borderlessButton).controlSize(.small).fixedSize().help("选择或锁定默认麦克风").accessibilityLabel("麦克风输入") } } }
struct PanelDisclosure<Content: View>: View {
    let title: String
    @Binding var expanded: Bool
    @ViewBuilder let content: () -> Content
    var body: some View { VStack(spacing: 0) {
            Button { expanded.toggle() } label: { PanelRow(height: 28) {
                    Image(systemName: expanded ? "chevron.down" : "chevron.right").font(.system(size: 10, weight: .medium))
                        .frame(width: PanelLayout.iconSize)
                    Text(title).font(PanelLayout.secondaryFont); Spacer(minLength: 0)
                }.foregroundStyle(.secondary)
            }.buttonStyle(PanelActionStyle()).accessibilityValue(expanded ? "已展开" : "已收起")
            if expanded { VStack(spacing: 0, content: content) } } } }
struct SoundOutputRow: View {
    let item: OutputItem
    let onUse: () -> Void, onDisconnect: () -> Void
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
        if item.isCurrent { return "当前输出 · " + (item.bluetoothAddress != nil ? "蓝牙" : item.kind.label) + battery }
        if item.bluetoothAddress != nil { return item.connected ? "蓝牙 · 已连接" + battery : "未连接" }
        return item.kind.label }
    @ViewBuilder private var trailing: some View {
        if item.pending { ProgressView().controlSize(.small) }
        else if item.failure == .disconnection { actionChip("重试断开") }
        else if item.failure != nil || item.failed { actionChip("重试") }
        else if item.isCurrent {
            Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold)).foregroundStyle(.primary)
                .frame(width: PanelLayout.accessoryWidth)
        } else if item.bluetoothAddress != nil && !item.connected { actionChip("连接") } }
    private func actionChip(_ title: String) -> some View {
        Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.primary).padding(.horizontal, 8)
            .padding(.vertical, 2).overlay {
                Capsule().strokeBorder(Color.primary.opacity(0.28), lineWidth: 1)
            }.padding(.trailing, 2) }
    var body: some View { PanelHoverRow {
            PanelRow {
                Button(action: onUse) { PanelRow {
                        PanelIcon(symbol: item.symbolName)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).fontWeight(item.isCurrent ? .medium : .regular).lineLimit(1)
                            panelSecondaryText(status.isEmpty ? "输出" : status).lineLimit(1) }
                        Spacer(minLength: 4); trailing
                    }
                }.buttonStyle(.plain).disabled(item.pending).help("\(item.name)\n\(item.subtitle)")
                .accessibilityLabel("\(item.name)，\(item.subtitle)")
                .accessibilityValue(item.isCurrent ? "当前声音输出" : item.failure == .disconnection ? "重试断开" : item.actionTitle)
                if canDisconnect { PanelMoreMenu {
                        Button(item.failure == .disconnection ? "重试断开蓝牙连接" : "断开蓝牙连接", action: onDisconnect)
                            .disabled(item.pending)
                    }.help("\(item.name)的连接操作").accessibilityLabel("\(item.name)的连接操作") } }
        }.contextMenu { if canDisconnect { Button("断开蓝牙连接", action: onDisconnect).disabled(item.pending) } } } }
struct PanelHeader: View {
    var state: ScreenLockState
    var keepAwake: KeepAwakeState = KeepAwakeState()
    var lock: () -> Void
    var onToggleKeepAwake: () -> Void = {}
    var onSelectKeepAwakeDuration: (KeepAwakeDuration) -> Void = { _ in }
    var body: some View { VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("Hasp").font(.system(size: 12, weight: .semibold)); Spacer(minLength: 8)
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
            if keepAwake.active { HStack(spacing: 6) {
                    Text(keepAwake.summary).foregroundStyle(.secondary); Spacer(minLength: 4)
                    Button("关闭", action: onToggleKeepAwake).buttonStyle(.plain).foregroundStyle(.blue)
                }.font(PanelLayout.secondaryFont) }
            messageText(keepAwake.message); messageText(state.message) } }
    @ViewBuilder private func messageText(_ message: String?) -> some View { if let message { panelWrappedText(message) } } }
private struct HeaderIconButton: View {
    var symbol: String, pointSize: CGFloat, label: String, identifier: String, help: String
    var accessibilityValue: String? = nil
    var highlighted = false, enabled = true
    var action: () -> Void
    @State private var hovering = false
    var body: some View {
        NativeHeaderIconButton(config: self).frame(width: 28, height: 28)
            .background(background, in: .rect(cornerRadius: 8)).onHover { hovering = $0 } }
    private var background: Color {
        highlighted ? Color.accentColor.opacity(hovering ? 0.2 : 0.14) : Color.primary.opacity(hovering && enabled ? 0.055 : 0)
    } }
private struct NativeHeaderIconButton: NSViewRepresentable {
    let config: HeaderIconButton
    func makeCoordinator() -> Coordinator { Coordinator(config.action) }
    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(image: image, target: context.coordinator, action: #selector(Coordinator.press))
        button.bezelStyle = .inline; button.isBordered = false
        button.setButtonType(.momentaryPushIn); button.setAccessibilityLabel(config.label)
        button.setAccessibilityIdentifier(config.identifier); return button }
    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.action = config.action; button.image = image; button.isEnabled = config.enabled
        button.contentTintColor = config.highlighted ? .controlAccentColor : nil; button.toolTip = config.help
        if let value = config.accessibilityValue { button.setAccessibilityValue(value) } }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSButton, context: Context) -> CGSize? { .init(width: 28, height: 28) }
    private var image: NSImage {
        NSImage(systemSymbolName: config.symbol, accessibilityDescription: nil)!
            .withSymbolConfiguration(.init(pointSize: config.pointSize, weight: .medium))! }
    @MainActor final class Coordinator: NSObject {
        var action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        @objc func press() { action() } } }
struct AppearanceSelector: NSViewRepresentable {
    @Binding var selection: AppearanceChoice
    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }
    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = NSSegmentedControl(labels: AppearanceChoice.allCases.map(\.rawValue),
            trackingMode: .selectOne, target: context.coordinator, action: #selector(Coordinator.changed(_:)))
        control.segmentDistribution = .fillEqually; control.segmentStyle = .rounded; control.controlSize = .small
        control.font = .systemFont(ofSize: 12); control.focusRingType = .none
        // Keep system gray on the selected segment even when the popover is key.
        control.selectedSegmentBezelColor = .unemphasizedSelectedContentBackgroundColor
        control.setAccessibilityLabel("外观模式"); return control }
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegment = AppearanceChoice.allCases.firstIndex(of: selection) ?? 0 }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSSegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? PanelLayout.contentWidth, height: 24) }
    @MainActor final class Coordinator: NSObject {
        var selection: Binding<AppearanceChoice>
        init(selection: Binding<AppearanceChoice>) { self.selection = selection }
        @objc func changed(_ sender: NSSegmentedControl) {
            guard AppearanceChoice.allCases.indices.contains(sender.selectedSegment) else { return }
            selection.wrappedValue = AppearanceChoice.allCases[sender.selectedSegment]
        } } }
struct MenuBarFoldSwitch: View {
    var state: MenuBarState
    var request: @MainActor (Bool) -> Void
    var body: some View { PanelToggle(title: "折叠状态栏", isOn: Binding(get: { state.switchOn }, set: request))
        .disabled(state.layoutPending).accessibilityHint(state.layoutPending ? state.progressDescription : "") } }
enum PanelAppearance {
    @MainActor static func apply(dark: Bool, to popover: NSPopover) {
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        popover.appearance = appearance; popover.contentViewController?.view.appearance = appearance } }
enum PanelLayout {
    static let width: CGFloat = 320, inset: CGFloat = 16
    static let verticalInset: CGFloat = 10, iconSize: CGFloat = 28
    static let gap: CGFloat = 8, rowHeight: CGFloat = 44
    static let deviceRowHeight: CGFloat = 36, footerHeight: CGFloat = 30
    static let accessoryWidth: CGFloat = 22, batteryWidth: CGFloat = 32
    static let contentWidth = width - 2 * inset, textInset = iconSize + gap
    static let footerChrome = 2 * verticalInset + 2 * gap + 1 + footerHeight
    static let secondaryFont = Font.system(size: 11) }
struct PanelRow<Content: View>: View {
    var height: CGFloat = PanelLayout.rowHeight
    @ViewBuilder let content: () -> Content
    var body: some View { HStack(spacing: PanelLayout.gap, content: content).font(.system(size: 13))
            .frame(maxWidth: .infinity, alignment: .leading).frame(height: height).contentShape(Rectangle()) } }
struct PanelSectionTitle: View {
    let title: String
    var body: some View { Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 4) } }
struct PanelToggle: View {
    let title: String
    @Binding var isOn: Bool
    var body: some View {
        Toggle(title, isOn: $isOn).labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(.blue).fixedSize() } }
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
    var body: some View { Group {
            if let image { Image(nsImage: image).resizable().interpolation(.high).scaledToFit().frame(width: 24, height: 24) }
            else {
                Image(systemName: symbol).font(.system(size: symbolPointSize, weight: symbolWeight))
                    .symbolRenderingMode(.monochrome).foregroundStyle(.primary)
                    .frame(width: PanelLayout.iconSize, height: PanelLayout.iconSize) }
        }.frame(width: PanelLayout.iconSize, height: PanelLayout.iconSize).accessibilityHidden(true) } }
struct PanelHoverRow<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content().padding(.horizontal, 6).modifier(PanelHoverSurface()).padding(.horizontal, -6) } }
struct PanelActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.modifier(PanelHoverSurface(pressed: configuration.isPressed)) } }
private struct PanelHoverSurface: ViewModifier {
    var pressed: Bool? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false
    func body(content: Content) -> some View {
        let opacity = pressed != nil && !isEnabled ? 0 : (pressed == true ? 0.1 : (hovering ? 0.055 : 0))
        return content.background(Color.primary.opacity(opacity), in: .rect(cornerRadius: 8))
            .onHover { hovering = $0 }.animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering) } }
enum HaspGlyph {
    static var path: CGPath {
        let path = CGMutablePath()
        path.addRoundedRect(in: CGRect(x: 1, y: 3, width: 14, height: 2), cornerWidth: 1, cornerHeight: 1)
        path.addEllipse(in: CGRect(x: 2, y: 1, width: 6, height: 6))
        path.addRoundedRect(in: CGRect(x: 1, y: 11, width: 14, height: 2), cornerWidth: 1, cornerHeight: 1)
        path.addEllipse(in: CGRect(x: 8, y: 9, width: 6, height: 6))
        return path }
    static var menuBarImage: NSImage { menuBarImage(activeBadge: false) }
    static func menuBarImage(activeBadge: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState(); context.translateBy(x: 1, y: 1)
            context.addPath(path); context.setFillColor(NSColor.black.cgColor)
            context.fillPath(); context.restoreGState()
            if activeBadge {
                context.setFillColor(NSColor.black.cgColor)
                context.fillEllipse(in: CGRect(x: 13.5, y: 13.5, width: 3.5, height: 3.5)) }
            return true }
        image.isTemplate = true; image.accessibilityDescription = "Hasp"; return image } }
@MainActor func panelNote(_ text: String, font: Font = PanelLayout.secondaryFont) -> some View {
    panelSecondaryText(text, font: font).modifier(PanelTextInset()) }
@MainActor func panelLink(_ title: String, action: @escaping () -> Void) -> some View {
    Button(title, action: action).buttonStyle(.plain).font(PanelLayout.secondaryFont).foregroundStyle(.blue)
        .modifier(PanelTextInset()) }
@MainActor func panelSecondaryText(_ text: String, font: Font = PanelLayout.secondaryFont) -> some View {
    Text(text).font(font).foregroundStyle(.secondary) }
@MainActor func panelWrappedText(_ text: String) -> some View {
    panelSecondaryText(text).fixedSize(horizontal: false, vertical: true) }
@MainActor func panelBatteryText(_ text: String) -> some View {
    panelSecondaryText(text).monospacedDigit().frame(width: PanelLayout.batteryWidth, alignment: .trailing) }
private struct PanelTextInset: ViewModifier {
    func body(content: Content) -> some View {
        content.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, PanelLayout.textInset) } }
@MainActor private func checkedMenuButton(_ title: String, checked: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) { if checked { Label(title, systemImage: "checkmark") } else { Text(title) } } }
