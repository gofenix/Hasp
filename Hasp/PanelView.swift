import AppKit
import Combine
import SwiftUI
struct PanelView: View {
    @Environment(AppModel.self) private var model
    var maximumHeight: CGFloat?
    private let initiallyExpanded: Bool
    private let onHeightChange: (CGFloat) -> Void
    @State private var contentHeight: CGFloat = 500
    @State private var headerHeight: CGFloat = 28
    @State private var footerHeight = PanelLayout.footerHeight
    @State private var settingsHovered = false
    init(maximumHeight: CGFloat? = nil, initiallyExpanded: Bool = false, onHeightChange: @escaping (CGFloat) -> Void = { _ in }) {
        self.maximumHeight = maximumHeight; self.initiallyExpanded = initiallyExpanded
        self.onHeightChange = onHeightChange
    }
    private var scrollLimit: CGFloat {
        let chrome = PanelLayout.panelVerticalSpacing + headerHeight + footerHeight
        return max(0, (maximumHeight ?? model.settingsState.panelMaxHeight) - chrome) }
    var body: some View { VStack(spacing: PanelLayout.gap) {
            PanelHeader(state: model.screenLockState, keepAwake: model.keepAwakeState, lock: model.lockScreen,
                        onToggleKeepAwake: model.toggleKeepAwake, onSelectKeepAwakeDuration: model.startKeepAwake)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { headerHeight = $0 }
            ScrollView {
                panelContent
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { contentHeight = $0 }
                    .padding(.horizontal, 6)
            }.frame(width: PanelLayout.contentWidth + 12)
            .frame(height: min(ceil(contentHeight), scrollLimit)).padding(.horizontal, -6)
            // Overlay scrollers sit on the segmented control, checkmark and switches.
            .scrollIndicators(.never).scrollDisabled(contentHeight <= scrollLimit).layoutPriority(1)
            footer.layoutPriority(2)
                .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { footerHeight = $0 }
        }.frame(width: PanelLayout.contentWidth)
        .padding(.horizontal, PanelLayout.inset).padding(.vertical, PanelLayout.verticalInset)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: onHeightChange) }
    private var panelContent: some View {
        VStack(spacing: PanelLayout.gap) {
            AppearanceSection().padding(.horizontal, 4)
            PanelModule { SoundSection(model: model, initiallyExpanded: initiallyExpanded) }
            PanelModule { InputDeviceSection(initiallyExpanded: initiallyExpanded) }
            FoldedMenuSection(initiallyExpanded: initiallyExpanded).padding(.horizontal, 10)
        }
    }
    private var footer: some View { Button { model.openSettings() } label: {
            PanelRow(height: PanelLayout.footerHeight) {
                PanelIcon(symbol: "gearshape", symbolPointSize: 14, active: true); Text("设置").foregroundStyle(Color(nsColor: .labelColor))
                Spacer(minLength: 0)
                Text("⌘,").font(.system(size: 11, design: .monospaced)).foregroundStyle(Color(nsColor: .secondaryLabelColor))
                    .accessibilityHidden(true)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Color(nsColor: .secondaryLabelColor))
            }.padding(.horizontal, 10).contentShape(Rectangle())
                .background(.primary.opacity(settingsHovered ? 0.05 : 0), in: .rect(cornerRadius: 8))
        }.buttonStyle(.plain).accessibilityLabel("设置")
        .onHover { settingsHovered = $0 }
        .overlay(alignment: .top) {
            Rectangle().fill(.primary.opacity(0.14)).frame(height: 0.5).offset(y: -PanelLayout.gap / 2)
                .allowsHitTesting(false)
        } } }
private struct PanelSection<Content: View>: View {
    var title: String
    @ViewBuilder var content: () -> Content
    var body: some View { VStack(alignment: .leading, spacing: 0) {
            PanelSectionTitle(title: title)
            content()
        }.frame(maxWidth: .infinity, alignment: .leading) } }
private struct AppearanceSection: View {
    @Environment(AppModel.self) private var model
    var body: some View { VStack(alignment: .leading, spacing: 6) {
            AppearanceSelector(selection: model.appearanceChoice, onSelect: model.selectAppearance)
                .frame(maxWidth: .infinity).frame(height: 26).accessibilityLabel("外观模式")
            if model.scheduleMode != .off {
                HStack {
                    Text(model.isDark ? "当前深色" : "当前浅色").foregroundStyle(.secondary); Spacer()
                    Menu {
                        Button("随日出日落") { model.selectSchedule(.solar) }
                        Button("18:00 至次日 06:00") { model.selectSchedule(.fixed) }
                        Button("自定义日程…") { model.selectSchedule(.custom); model.openSettings() }
                    } label: {
                        PanelMenuLabel(title: model.scheduleMode == .solar ? "随日出日落" :
                                       model.scheduleMode == .fixed ? "18:00–06:00" : "自定义时段")
                    }.panelGlassMenu()
                }.font(PanelLayout.secondaryFont) }
            if let message = model.permissionMessage {
                panelWrappedText(message)
                HStack {
                    Button { model.selectAppearance(model.appearanceChoice) } label: { PanelActionPill(title: "重试") }
                        .buttonStyle(.plain)
                    Button("自动化设置…") { openPrivacySettings("Automation") }
                }.font(PanelLayout.secondaryFont) }
        }.frame(maxWidth: .infinity, alignment: .leading) } }
private struct InputDeviceSection: View {
    @Environment(AppModel.self) private var model
    @State private var otherDevicesExpanded: Bool
    init(initiallyExpanded: Bool) { _otherDevicesExpanded = State(initialValue: initiallyExpanded) }
    private var groups: (primary: [DeviceItem], other: [DeviceItem]) {
        var primary: [DeviceItem] = [], other: [DeviceItem] = []
        for item in model.inputs { if item.kind == .other { other.append(item) } else { primary.append(item) } }
        return (primary, other) }
    var body: some View { PanelSection(title: "键盘与鼠标") {
            if model.bluetoothGate == .ready {
                let (primary, other) = groups
                deviceSection(items: primary, empty: "没有已配对的键盘或鼠标")
                otherDevices(other)
            } else { bluetoothGate } } }
    private var bluetoothGate: some View { VStack(alignment: .leading, spacing: 8) {
            Text(model.bluetoothGate == .denied ? "需要允许使用蓝牙" : "尚未申请蓝牙权限").font(.system(size: 13)).foregroundStyle(.secondary)
            Button("查看权限与访问…") { model.openPermissions() }.buttonStyle(.plain)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, PanelLayout.textInset).padding(.vertical, 10) }
    @ViewBuilder private func otherDevices(_ items: [DeviceItem]) -> some View {
        if !items.isEmpty {
            PanelDisclosure(title: "其他已配对设备 · \(items.count)", expanded: $otherDevicesExpanded) {
                deviceSection(items: items, empty: "") } } }
    @ViewBuilder private func deviceSection(items: [DeviceItem], empty: String) -> some View {
        if items.isEmpty { panelNote(empty, font: .system(size: 13)).padding(.vertical, 10) }
        else { VStack(spacing: 0) { ForEach(items) { item in DeviceRow(item: item) { model.toggleDevice(item, on: $0) } } } }
    } }
private struct FoldedMenuSection: View {
    private static let stripColumns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 8)
    @Environment(AppModel.self) private var model
    @State private var foldedAppsExpanded: Bool
    @FocusState private var searchFieldFocused: Bool
    init(initiallyExpanded: Bool) { _foldedAppsExpanded = State(initialValue: initiallyExpanded) }
    var body: some View {
        let orderedIcons = model.orderedFoldedMenuBarIcons
        let searching = model.menuState.searchActive || !model.menuState.searchQuery.isEmpty
        let matches = searching ? model.filteredFoldedMenuBarIcons : [], pinnedEntries = model.pinnedMenuBarEntries
        return VStack(spacing: 0) { PanelRow(height: PanelLayout.deviceRowHeight) {
                PanelIcon(symbol: "menubar.arrow.up.rectangle", symbolPointSize: 14, active: true); Text("折叠状态栏")
                Spacer(minLength: 4)
                if model.menuState.recoveryPending {
                    Button("恢复显示") { model.setMenuBarFolded(false) }
                        .buttonStyle(.glass).controlSize(.small).disabled(model.menuState.layoutPending)
                } else { MenuBarFoldSwitch(state: model.menuState) { model.setMenuBarFolded($0) } } }
            if model.menuState.layoutPending { panelNote(model.menuState.progressDescription) }
            if model.menuBarRevealed { panelNote("正在使用原菜单，关闭后恢复折叠").padding(.bottom, 6) }
            if let message = model.menuBarMessage {
                panelNote(message)
                if model.menuBarMessageOpensPermissions { panelLink("检查权限与访问…") { model.openPermissions() } } }
            if model.menuState.recoveryPending {
                panelSecondaryText("显示状态尚未恢复，恢复前不会显示折叠成功。").padding(.leading, PanelLayout.textInset) }
            if model.menuBarFolded && model.menuBarNeedsAccess {
                panelNote("列出 magpie、飞书这些应用需要允许辅助功能。").padding(.bottom, 2)
                panelLink("打开辅助功能设置") { openPrivacySettings("Accessibility") }.padding(.bottom, 4) }
            // Keep the scroll tree and row identities alive across folds.
            // Avoid recreating every button/context menu on each ON/OFF.
            Group {
                if model.menuBarIcons.isEmpty {
                    panelNote(model.menuState.refreshing ? "正在读取状态栏" : "没有可收起的图标", font: .system(size: 13))
                        .padding(.vertical, 6)
                } else {
                    HStack(spacing: 4) {
                        PanelSectionTitle(title: "已收起的图标")
                        Button {
                            if searching { model.clearMenuBarSearch() } else { model.menuState.searchActive = true }
                        } label: {
                            Image(systemName: "magnifyingglass").font(.system(size: 11, weight: .medium))
                                .foregroundStyle(searching ? .primary : .secondary).frame(width: 22, height: 20)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).help("搜索已收起的图标 · ⌘F").accessibilityLabel("搜索已收起的图标")
                    }.padding(.top, 8)
                    if searching {
                        menuBarSearchField
                        if matches.isEmpty { panelNote("没有匹配的图标", font: .system(size: 12)).padding(.vertical, 8) } else {
                            let selected = max(0, min(model.menuState.searchSelection, matches.count - 1))
                            VStack(spacing: 0) {
                                ForEach(Array(matches.enumerated()), id: \.element.id) { index, icon in
                                    menuBarNameRow(icon, highlighted: index == selected) } } }
                    } else {
                        if orderedIcons.isEmpty {
                            panelNote("已收起列表为空，其余图标已固定显示", font: .system(size: 12)).padding(.vertical, 6)
                        } else { foldedIconStrip(orderedIcons) }
                        if !orderedIcons.isEmpty || !pinnedEntries.isEmpty {
                            PanelDisclosure(title: "全部 · \(orderedIcons.count)", expanded: $foldedAppsExpanded) {
                                foldedGroups(orderedIcons, pinned: pinnedEntries) } } } }
            }.frame(height: model.menuBarFolded ? nil : 0).clipped().opacity(model.menuBarFolded ? 1 : 0)
            .allowsHitTesting(model.menuBarFolded).accessibilityHidden(!model.menuBarFolded)
        }.onChange(of: model.menuState.searchActive) { _, active in searchFieldFocused = active } }
    private var menuBarSearchField: some View { HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 11)).foregroundStyle(.secondary)
            TextField("搜索已收起的图标", text: Binding(get: { model.menuState.searchQuery }, set: {
                    model.menuState.searchQuery = $0; model.menuState.searchSelection = 0
                })).textFieldStyle(.plain).font(.system(size: 12))
            .focused($searchFieldFocused).onAppear { searchFieldFocused = model.menuState.searchActive }
            .onSubmit { if let selected = model.selectedSearchMenuBarIcon { model.openMenuBarItem(selected) } }
            if !model.menuState.searchQuery.isEmpty {
                Button { model.clearMenuBarSearch() } label: {
                    Image(systemName: "xmark.circle.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                }.buttonStyle(.plain).accessibilityLabel("清除搜索") }
        }.padding(.horizontal, 8)
        .padding(.vertical, 5).glassEffect(.regular, in: .capsule)
        .padding(.bottom, 4) }
    private func foldedIconStrip(_ icons: [MenuBarIcon]) -> some View {
        GlassEffectContainer(spacing: 4) {
            LazyVGrid(columns: Self.stripColumns, spacing: 4) {
                ForEach(icons.prefix(8)) { icon in
                    iconButton(icon, allowsUnpinning: false) {
                        PanelIcon(symbol: icon.symbol, image: icon.image, active: true)
                            .frame(width: 31, height: 31).contentShape(.rect(cornerRadius: 9))
                            .glassEffect(.clear.interactive(!model.menuBarOpening), in: .rect(cornerRadius: 9))
                    }
                }
            }
        }.padding(.bottom, 2)
    }
    private func foldedGroups(_ icons: [MenuBarIcon], pinned: [AppModel.PinnedMenuBarEntry]) -> some View {
        let apps = icons.filter { !$0.id.hasPrefix("system.") }, modules = icons.filter { $0.id.hasPrefix("system.") }
        return VStack(spacing: 0) {
            foldedGroup("应用", items: apps, gap: 0) { menuBarNameRow($0) }
            foldedGroup("系统", items: modules, gap: apps.isEmpty ? 0 : 6) { menuBarNameRow($0) }
            foldedGroup("始终显示", items: pinned, gap: icons.isEmpty ? 0 : 6) { pinnedEntryRow($0) } } }
    @ViewBuilder private func foldedGroup<Item: Identifiable, Row: View>(
        _ title: String, items: [Item], gap: CGFloat, row: @escaping (Item) -> Row) -> some View {
        if !items.isEmpty {
            panelNote(title).padding(.top, 4).padding(.bottom, 2).padding(.top, gap); ForEach(items, content: row) } }
    private func pinnedEntryRow(_ entry: AppModel.PinnedMenuBarEntry) -> some View {
        PanelRow(height: PanelLayout.deviceRowHeight) {
            PanelIcon(symbol: entry.icon?.symbol ?? "pin.fill", image: entry.icon?.image, symbolPointSize: 13)
            Text(entry.name).lineLimit(1); Spacer(minLength: 4)
            Button("允许折叠") { model.unpinMenuBarKey(entry.key) }.buttonStyle(.plain).font(PanelLayout.secondaryFont)
                .foregroundStyle(.primary)
        }.contextMenu {
            Button("允许折叠") { model.unpinMenuBarKey(entry.key) }
            if let icon = entry.icon { openApplicationAction(icon) } } }
    private func menuBarNameRow(_ icon: MenuBarIcon, highlighted: Bool = false) -> some View {
        iconButton(icon, allowsUnpinning: true) {
            PanelRow(height: PanelLayout.deviceRowHeight) {
                PanelIcon(symbol: icon.symbol, image: icon.image, active: highlighted); Text(icon.name).lineLimit(1)
                Spacer(minLength: 0)
                if let status = icon.status { panelSecondaryText(status).lineLimit(1) }
            }.background {
                if highlighted { RoundedRectangle(cornerRadius: 10).fill(.primary.opacity(0.08)) }
            }
                .overlay(alignment: .leading) {
                    if highlighted {
                        Capsule().fill(.primary.opacity(0.55)).frame(width: 2, height: 14).allowsHitTesting(false)
                    }
                }
        }.accessibilityValue(icon.status ?? "") }
    private func iconButton<Label: View>(
        _ icon: MenuBarIcon, allowsUnpinning: Bool, label: () -> Label
    ) -> some View {
        Button(action: { model.openMenuBarItem(icon) }, label: label).buttonStyle(.plain).disabled(model.menuBarOpening)
            .accessibilityLabel(icon.name).accessibilityHint("打开原状态栏菜单")
            .help(icon.status.map { "\(icon.name)：\($0)" } ?? "打开\(icon.name)原菜单")
            .contextMenu { iconActions(icon, allowsUnpinning: allowsUnpinning) } }
    @ViewBuilder private func iconActions(_ icon: MenuBarIcon, allowsUnpinning: Bool) -> some View {
        if model.canPinMenuBarIcon(icon) {
            let pinned = allowsUnpinning && model.isMenuBarIconPinned(icon)
            Button(pinned ? "允许折叠" : "始终显示在菜单栏") {
                model.setMenuBarIconPinned(icon, pinned: !(allowsUnpinning && model.isMenuBarIconPinned(icon))) } }
        openApplicationAction(icon) }
    @ViewBuilder private func openApplicationAction(_ icon: MenuBarIcon) -> some View {
        if icon.target != nil && !icon.id.hasPrefix("system.") { Button("打开应用主窗口") { model.openMenuBarApplication(icon) } } } }
struct DeviceRow: View {
    let item: DeviceItem
    let onToggle: @MainActor (Bool) -> Void
    private var inlineBattery: String? {
        guard item.connected, !item.pending, let battery = item.battery, !battery.isEmpty else { return nil }
        return battery }
    var body: some View { PanelRow(height: PanelLayout.deviceRowHeight) {
            PanelIcon(symbol: item.symbolName, active: item.connected)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1).truncationMode(.tail)
                if item.pending || item.failed { panelSecondaryText(item.subtitle).lineLimit(1) }
                else if !item.connected && item.kind == .other { panelSecondaryText("未连接") } }
            Spacer(minLength: 0)
            if let inlineBattery {
                let low = panelBatteryEmphasis(inlineBattery)
                Text(inlineBattery)
                    .font(.system(size: 11.5, weight: low ? .semibold : .medium))
                    .monospacedDigit().lineLimit(1)
                    .foregroundStyle(.primary.opacity(low ? 1 : 0.72))
                    .frame(maxWidth: 68, alignment: .trailing).layoutPriority(1)
                    .padding(.trailing, 12 - PanelLayout.gap)
            }
            PanelToggle(title: "连接\(item.name)", isOn: Binding(get: { item.switchOn }, set: { onToggle($0) }))
        }.help("\(item.name)\n\(item.subtitle)") } }
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var hotKeyCapture = HotKeyCapture()
    @State private var updates: UpdateChecker
    @Environment(\.openURL) private var openURL
    init(updates: UpdateChecker = UpdateChecker()) {
        _updates = State(initialValue: updates)
    }
    var body: some View {
        SettingsLayout(selection: Binding(get: { model.settingsState.selectedTab }, set: { model.settingsState.selectedTab = $0 })) {
            switch model.settingsState.selectedTab {
            case .general: general
            case .permissions: PermissionSettingsView(center: model.permissions)
            }
        }.onChange(of: model.settingsState.selectedTab) { _, tab in if tab != .general { stopCapture() } }
        .onDisappear(perform: stopCapture) }
    private func stopCapture() { hotKeyCapture.stop(onSuspend: model.suspendHotKeys) }
    private var updateStatus: String? {
        switch updates.state {
        case .idle, .checking: nil
        case .current: "已是最新版本"
        case .available(let version): "发现新版本 \(version)"
        case .failed(let message): message
        }
    }
    private var updateRow: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Hasp \(updates.currentVersion)").font(.body).foregroundStyle(.primary)
                if let updateStatus {
                    Text(updateStatus).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if updates.state == .checking {
                ProgressView().controlSize(.small).accessibilityLabel("正在检查更新")
            }
            if case .available = updates.state, let url = updates.releaseURL {
                Button("重新检查") { Task { await updates.check() } }
                Button("查看新版") { openURL(url) }
            } else {
                Button(checkButtonTitle) { Task { await updates.check() } }
                    .disabled(updates.state == .checking)
            }
        }.buttonStyle(.bordered).controlSize(.regular)
    }
    private var checkButtonTitle: String {
        if case .failed = updates.state { return "重试" }
        return "检查更新"
    }
    private var general: some View { Form {
            Section("软件更新") { updateRow }
            Section("自动外观") {
                Picker("日程", selection: Binding(get: { model.scheduleMode }, set: { model.selectSchedule($0) })) {
                    Text("关闭自动切换").tag(ScheduleMode.off); Text("随日出日落").tag(ScheduleMode.solar)
                    Text("18:00 至次日 06:00").tag(ScheduleMode.fixed); Text("自定义时段").tag(ScheduleMode.custom) }
                if model.scheduleMode == .custom {
                    DatePicker("深色开始", selection: scheduleDate({ model.customStart }, set: model.setCustomStart), displayedComponents: .hourAndMinute)
                    DatePicker("深色结束", selection: scheduleDate({ model.customEnd }, set: model.setCustomEnd), displayedComponents: .hourAndMinute)
                    if model.customStart == model.customEnd { Text("开始与结束相同：不启用深色").font(.caption).foregroundStyle(.secondary) }
                } else if model.scheduleMode == .solar {
                    Text("日落后切换为深色，日出后恢复浅色").font(.caption).foregroundStyle(.secondary) } }
            Section("菜单栏") {
                Toggle("启动时恢复折叠状态", isOn: Binding(
                    get: { model.settingsState.rememberMenuBarFold }, set: model.setRememberMenuBarFold))
                ForEach(model.pinnedMenuBarEntries) { entry in
                    HStack {
                        Text(entry.name); Spacer()
                        Button("取消固定") { model.unpinMenuBarKey(entry.key) }.controlSize(.small) } } }
            Section("声音") {
                Toggle("列出显示器和虚拟音频设备", isOn: Binding(
                    get: { model.settingsState.showAllAudioOutputs }, set: model.setShowAllAudioOutputs))
                if let uid = model.audioState.lockedInputUID {
                    HStack {
                        Text("已锁定麦克风：\(model.audioState.lockedInputName ?? uid)").lineLimit(1); Spacer()
                        Button("取消锁定") { model.setLockedAudioInput(uid: nil, name: nil) }.controlSize(.small) } } }
            Section("快捷键") { ForEach(HotKeyAction.allCases, content: hotKeyRow) }
            Section("通用") { Toggle("登录时打开", isOn: Binding(get: { model.launchAtLogin }, set: model.setLaunchAtLogin)) }
            Section { Button("退出 Hasp") { NSApp.terminate(nil) } }
        }.formStyle(.grouped).scrollContentBackground(.hidden) }
    private func hotKeyRow(_ action: HotKeyAction) -> some View {
        let recording = hotKeyCapture.recordingAction == action, combo = model.settingsState.hotKeys[action]
        return VStack(alignment: .leading, spacing: 4) { HStack(spacing: 8) {
                Text(action.title); Spacer()
                if recording { Button("按组合键…（⎋取消）", action: stopCapture).controlSize(.small) } else {
                    if let combo {
                        Text(combo.displayString).font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(Color(nsColor: .labelColor)).padding(.horizontal, 6).padding(.vertical, 3)
                            .glassEffect(.clear, in: .rect(cornerRadius: 6))
                    } else { Text("未设置").font(.caption).foregroundStyle(.secondary) }
                    Button(combo == nil ? "录制" : "更改") {
                        hotKeyCapture.start(action: action, onSuspend: { model.suspendHotKeys($0) },
                            onCapture: { targetAction, newCombo in model.setHotKey(newCombo, for: targetAction) })
                    }.controlSize(.small)
                    if combo != nil {
                        Button("清除") {
                            hotKeyCapture.clearError(); _ = model.setHotKey(nil, for: action)
                        }.controlSize(.small) } } }
            if hotKeyCapture.errorAction == action, let message = hotKeyCapture.errorMessage {
                Text(message).font(.caption).foregroundStyle(.secondary) } } }
    private static let gregorian = Calendar(identifier: .gregorian)
    private func scheduleDate(_ get: @escaping () -> Int, set: @escaping (Int) -> Void) -> Binding<Date> {
        Binding(get: {
            var calendar = Self.gregorian
            if calendar.timeZone != .current { calendar.timeZone = .current }
            return calendar.startOfDay(for: Date()).addingTimeInterval(TimeInterval(get() * 60))
        }, set: { set(Solar.minuteOfDay($0, timeZone: .current)) }) } }
struct SettingsLayout<Content: View>: View {
    @Binding var selection: SettingsTab
    @ViewBuilder let content: () -> Content
    @Namespace private var tabGlass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View { VStack(spacing: 0) {
            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 2) {
                    tab(.general, title: "通用")
                    tab(.permissions, title: "权限")
                }
            }.padding(3).glassEffect(.clear, in: .capsule)
                .accessibilityElement(children: .contain).accessibilityLabel("设置分类")
                .frame(maxWidth: .infinity).frame(height: 48)
            Divider()
            content().frame(maxWidth: .infinity, maxHeight: .infinity)
        }.background(.ultraThinMaterial)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 460, idealHeight: 540) }

    private func tab(_ tab: SettingsTab, title: String) -> some View {
        let selected = selection == tab
        return Button {
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { selection = tab }
        } label: {
            let label = Text(title).font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color(nsColor: selected ? .labelColor : .secondaryLabelColor))
                .frame(width: 86, height: 24).contentShape(Capsule())
            if selected {
                label.glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("settingsTab", in: tabGlass)
            } else { label }
        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
@MainActor @Observable private final class HotKeyCapture {
    var recordingAction: HotKeyAction?
    var errorAction: HotKeyAction?
    var errorMessage: String?
    private var monitor: Any?
    func clearError() { errorAction = nil; errorMessage = nil }
    func start(action: HotKeyAction, onSuspend: @escaping @MainActor (Bool) -> Void,
        onCapture: @escaping @MainActor (HotKeyAction, HotKeyCombo) -> Bool) {
        stop(onSuspend: onSuspend)
        recordingAction = action; clearError(); onSuspend(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self, self.recordingAction == action,
                      event.window?.identifier?.rawValue == "hasp.settings" else { return false }
                if event.keyCode == 53 { self.stop(onSuspend: onSuspend); return true }
                guard let combo = HotKeyCombo(event: event) else { NSSound.beep(); return true }
                self.stop(onSuspend: onSuspend)
                if !onCapture(action, combo) {
                    self.errorAction = action
                    self.errorMessage = "该快捷键可能已被系统或其他应用占用。"
                }
                return true }
            return consumed ? nil : event } }
    func stop(onSuspend: @escaping @MainActor (Bool) -> Void) {
        if let monitor { NSEvent.removeMonitor(monitor); self.monitor = nil }
        if recordingAction != nil { recordingAction = nil; onSuspend(false) } } }
struct PermissionSettingsView: View {
    var center: PermissionCenter
    private let bundleURL: URL
    @State private var appeared = false
    @State private var helpExpanded: Bool
    init(center: PermissionCenter, initiallyExpanded: Bool = false, bundleURL: URL = Bundle.main.bundleURL) {
        self.center = center; self.bundleURL = bundleURL
        _helpExpanded = State(initialValue: initiallyExpanded) }
    private static var bundleIcons: [String: NSImage] = [:]
    private static func bundleIcon(at path: String) -> NSImage {
        if let cached = bundleIcons[path] { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path); bundleIcons[path] = icon; return icon }
    var body: some View { VStack(spacing: 0) {
            ScrollView { VStack(alignment: .leading, spacing: 18) {
                    PanelModule {
                        GlassEffectContainer(spacing: 6) {
                            VStack(spacing: 0) {
                                ForEach(Array(HaspPermission.usedPermissions.enumerated()), id: \.element.id) { index, permission in
                                    if index > 0 { Divider().padding(.leading, 40) }
                                    permissionRow(permission)
                                }
                            }
                        }
                    }
                    DisclosureGroup(isExpanded: $helpExpanded) { authorizationHelp.padding(.top, 10) } label: {
                        Text("如何授权").font(.system(size: 12))
                    }.tint(.secondary).accessibilityIdentifier("permission-help")
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading) }
            Divider()
            HStack(spacing: 8) {
                panelSecondaryText("查看状态不会弹出授权提示"); Spacer(minLength: 8)
                ZStack { Color.clear; if center.refreshing { ProgressView().controlSize(.mini) } }
                    .frame(width: 14, height: 14).accessibilityHidden(!center.refreshing)
                permissionButton("重新检查") { Task { await center.refresh(manual: true) } }.disabled(center.refreshing)
                    .help("检查当前状态，不会申请权限").accessibilityIdentifier("permission-refresh")
            }.padding(.horizontal, 24).frame(height: 44)
        }.task {
            appeared = true; await center.refresh()
        }.onDisappear { appeared = false }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshIfVisible() }
    }
    private func permissionRow(_ permission: HaspPermission) -> some View { HStack(alignment: .center, spacing: 12) {
            Image(systemName: permission.symbol).font(.system(size: 15, weight: .medium)).foregroundStyle(.primary)
                .frame(width: 28, height: 28)
                .glassEffect(.clear, in: .rect(cornerRadius: 8)).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) { HStack(spacing: 6) {
                    Text(permission.settingsTitle).font(.system(size: 13, weight: .medium))
                    if permission == .location { Text("可选").font(.system(size: 10)).foregroundStyle(.secondary) } }
                panelWrappedText(permission.settingsSummary)
                if let feedback = center.feedback[permission] { panelWrappedText(feedback).padding(.top, 3) }
            }.frame(maxWidth: .infinity, alignment: .leading)
            permissionControl(permission).frame(width: 104, alignment: .trailing)
        }.padding(.vertical, 10).frame(minHeight: 56).accessibilityElement(children: .contain) }
    private func permissionControl(_ permission: HaspPermission) -> some View {
        let status = center.status(permission), pending = center.pending.contains(permission)
        return VStack(alignment: .trailing, spacing: 5) { HStack(spacing: 5) {
                if status.granted {
                    Circle().fill(Color(red: 0.34, green: 0.53, blue: 0.40)).frame(width: 6, height: 6).accessibilityHidden(true)
                }
                Text(status.label).foregroundStyle(.secondary)
            }.font(.system(size: 11)).fixedSize()
            if let action = status.action(for: permission) {
                permissionButton(action) { Task { await center.performAction(permission) } }
                    .disabled(pending).accessibilityLabel("\(permission.title)：\(action)")
                if pending {
                    Text("等待系统响应…").font(.system(size: 10)).foregroundStyle(.secondary)
                } else if action == "申请授权", center.feedback[permission] != nil {
                    permissionButton("打开设置") { center.openSettings(permission) }
                        .accessibilityLabel("\(permission.title)：打开设置") } } } }
    private var authorizationHelp: some View { VStack(alignment: .leading, spacing: 12) {
            Text("点击对应权限的「申请授权」或「打开设置」。系统列表中没有 Hasp 时，可将下方图标拖入列表，或点「+」添加。")
            HStack(spacing: 10) {
                Label { Text("Hasp.app").fontWeight(.medium) } icon: {
                    Image(nsImage: Self.bundleIcon(at: bundleURL.path)).resizable().frame(width: 28, height: 28)
                }.onDrag { NSItemProvider(object: bundleURL as NSURL) }
                .help("将 Hasp 拖入辅助功能或完全磁盘访问列表").accessibilityHint("可拖入系统设置的权限列表")
                Spacer(minLength: 8)
                permissionButton("在访达中显示") { NSWorkspace.shared.activateFileViewerSelecting([bundleURL]) }
                permissionButton("复制路径") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(bundleURL.path, forType: .string) }
            }
            Text("定位仅用于日出日落，固定时段无需定位。菜单栏配置访问仅用于 macOS 27 的状态栏折叠，外观、声音和蓝牙无需此访问。")
            Text("菜单栏配置状态表示实际读取能力，不代表完整磁盘访问的全部授权状态。授权由 macOS 确认；若系统提示重新打开 Hasp，请按提示操作。")
        }.font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    private func permissionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).foregroundStyle(Color(nsColor: .labelColor)) }
            .buttonStyle(.glass).controlSize(.small)
    }
    private func refreshIfVisible() {
        guard appeared, NSApp.windows.contains(where: { $0.identifier?.rawValue == "hasp.settings" && $0.isVisible }) else { return }
        Task { await center.refreshAfterChange() } } }
@MainActor private func openPrivacySettings(_ pane: String) {
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_\(pane)") {
        NSWorkspace.shared.open(url) } }
