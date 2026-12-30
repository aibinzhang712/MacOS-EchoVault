import AppKit
import SwiftUI

enum SettingsPage: String, CaseIterable, Identifiable, Hashable {
    case general
    case recording
    case alertsAndSounds
    case storage
    case categoriesAndCustomers
    case shortcuts
    case about

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return "通用"
        case .recording: return "录音"
        case .alertsAndSounds: return "提醒与声音"
        case .storage: return "存储"
        case .categoriesAndCustomers: return "分类与客户"
        case .shortcuts: return "快捷键"
        case .about: return "关于"
        }
    }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .recording: return "waveform"
        case .alertsAndSounds: return "bell"
        case .storage: return "folder"
        case .categoriesAndCustomers: return "tag"
        case .shortcuts: return "keyboard"
        case .about: return "info.circle"
        }
    }
}

struct SettingsRootView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: RecordingCoordinator
    let hotKeyManager: HotKeyManager

    @State private var selection: SettingsPage = .general

    var body: some View {
        NavigationSplitView {
            List(SettingsPage.allCases, selection: $selection) { page in
                Label(page.title, systemImage: page.symbol)
                    .tag(page)
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 170, ideal: 190, max: 220)
        } detail: {
            detailView
                .navigationTitle(selection.title)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var detailView: some View {
        switch selection {
        case .general:
            GeneralSettingsPane(appState: appState)
        case .recording:
            RecordingSettingsPane(appState: appState, coordinator: coordinator)
        case .alertsAndSounds:
            AlertsSoundsSettingsPane(appState: appState)
        case .storage:
            StorageSettingsPane(appState: appState)
        case .categoriesAndCustomers:
            CategoriesCustomersSettingsPane(appState: appState)
        case .shortcuts:
            ShortcutsSettingsPane(appState: appState, hotKeyManager: hotKeyManager, monitor: hotKeyManager.singleKeys)
        case .about:
            AboutSettingsPane(appState: appState)
        }
    }

    #if DEBUG
    @ViewBuilder
    static func debugDetailView(
        for page: SettingsPage,
        appState: AppState,
        coordinator: RecordingCoordinator,
        hotKeyManager: HotKeyManager
    ) -> some View {
        switch page {
        case .general:
            GeneralSettingsPane(appState: appState)
        case .recording:
            RecordingSettingsPane(appState: appState, coordinator: coordinator)
        case .alertsAndSounds:
            AlertsSoundsSettingsPane(appState: appState)
        case .storage:
            StorageSettingsPane(appState: appState)
        case .categoriesAndCustomers:
            CategoriesCustomersSettingsPane(appState: appState)
        case .shortcuts:
            ShortcutsSettingsPane(appState: appState, hotKeyManager: hotKeyManager, monitor: hotKeyManager.singleKeys)
        case .about:
            AboutSettingsPane(appState: appState)
        }
    }
    #endif
}

// MARK: - General

private struct GeneralSettingsPane: View {
    @ObservedObject var appState: AppState

    var body: some View {
        Form {
            Section("菜单栏") {
                Picker("菜单栏图标", selection: $appState.menuBarIconStyle) {
                    ForEach(MenuBarIconStyle.allCases) { style in
                        Image(systemName: style.symbolName)
                            .tag(style)
                            .help(style.title)
                    }
                }
                .pickerStyle(.segmented)

                Toggle("悬停自动展开面板", isOn: $appState.hoverToOpen)

                if appState.hoverToOpen {
                    Picker("停留时长", selection: $appState.hoverOpenDelay) {
                        Text("0.3 秒").tag(0.3)
                        Text("0.6 秒").tag(0.6)
                        Text("1.0 秒").tag(1.0)
                        Text("1.5 秒").tag(1.5)
                    }
                }
            }
            .animation(EchoMotion.present, value: appState.hoverToOpen)

            Section("启动") {
                Toggle("登录时自动启动", isOn: Binding(
                    get: { appState.launchAtLogin },
                    set: { appState.setLaunchAtLogin($0) }
                ))
            }
            Section {
                Toggle("启用系统兼容模式", isOn: $appState.disablePrivateAPIs)
            } footer: {
                Text("关闭私有权限查询和跨全屏空间的增强显示。系统音频权限将在启动采集时确认，切换桌面时灵动岛可能短暂隐藏。")
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Recording

private struct RecordingSettingsPane: View {
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: RecordingCoordinator

    @State private var isVerifyingDiscardToggle = false
    @State private var discardToggleError: String?

    var body: some View {
        Form {
            Section {
                Picker("录音格式", selection: $appState.outputSpec) {
                    ForEach(OutputSpec.allCases) { spec in
                        Text(spec.title).tag(spec)
                    }
                }
                .disabled(appState.phase.isRecording || appState.isStartingRecording)
            } footer: {
                Text(appState.outputSpec.detailDescription + "。系统音频可能包含其他应用的播放内容。若需分角色转写，请选左右分轨并保留双声道文件。")
            }

            Section("音频处理") {
                Toggle("人声自动增益 (AGC)", isOn: $appState.smartVoiceAGC)

                Toggle(isOn: Binding(
                    get: { appState.keepBluetoothStereo },
                    set: {
                        appState.keepBluetoothStereo = $0
                        coordinator.refreshRouteForPreferenceChange()
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("蓝牙耳机保真")
                        Text("使用内置麦克风拾音，保持蓝牙耳机立体声输出")
                            .font(EchoFont.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                Picker("录音指示器样式", selection: $appState.indicatorStyle) {
                    ForEach(IndicatorStyle.allCases) { style in
                        Text(style.title).tag(style)
                    }
                }
                .pickerStyle(.segmented)
            } footer: {
                Text("没有刘海的屏幕会自动使用悬浮胶囊")
            }

            Section {
                Toggle(isOn: $appState.privacyMode) {
                    HStack(spacing: EchoSpace.s) {
                        Image(systemName: "eye.slash")
                            .font(.system(size: 20, weight: .regular))
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("隐私模式")
                            Text("录音时不显示灵动岛、胶囊、计时与提示音，仅菜单栏图标变色标记")
                                .font(EchoFont.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if appState.privacyMode {
                    Picker("录音标记颜色", selection: $appState.privacyTint) {
                        ForEach(PrivacyTint.allCases) { t in
                            Label {
                                Text(t.title)
                            } icon: {
                                Image(systemName: appState.menuBarIconStyle.symbolName)
                                    .foregroundStyle(t.swatch)
                            }
                            .tag(t)
                        }
                    }
                }
            } header: {
                Text("演示与隐私")
            } footer: {
                Text("停录后可从菜单栏打开待存录音。隐私模式控制界面和提示，不改变存储或投递设置。系统麦克风指示点仍会显示。")
            }
            .animation(EchoMotion.present, value: appState.privacyMode)

            Section {
                Toggle(isOn: Binding(
                    get: { appState.requireAuthToDiscard },
                    set: { newValue in
                        Task { @MainActor in
                            isVerifyingDiscardToggle = true
                            discardToggleError = nil
                            let outcome = await coordinator.setDiscardProtectionEnabled(newValue)
                            isVerifyingDiscardToggle = false
                            if case .failed(let message) = outcome {
                                discardToggleError = message
                            }
                        }
                    }
                )) {
                    HStack(spacing: EchoSpace.s) {
                        Image(systemName: "touchid")
                            .font(.system(size: 20, weight: .regular))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(EchoPalette.record)
                            .frame(width: 24)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("丢弃录音时要求触控 ID 验证")
                            Text("丢弃正在录制或待存储的录音前需要验证身份")
                                .font(EchoFont.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(isVerifyingDiscardToggle)
            } header: {
                Text("安全防误删")
            } footer: {
                if isVerifyingDiscardToggle {
                    HStack(spacing: 6) {
                        ProgressView()
                            .controlSize(.small)
                        Text("正在等待身份验证…")
                    }
                } else if let discardToggleError {
                    Text(discardToggleError)
                        .foregroundStyle(EchoPalette.warning)
                } else {
                    Text(DiscardAuthService.capabilityFooter())
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Alerts & Sounds

private struct AlertsSoundsSettingsPane: View {
    @ObservedObject var appState: AppState

    var body: some View {
        Form {
            Section("通话提醒") {
                Toggle("通话满 3 秒自动提醒录音", isOn: $appState.autoDetectCall)
            }

            Section("提示音") {
                Toggle("开始与完成提示音", isOn: $appState.playFeedbackSounds)

                LabeledContent("试听音效") {
                    HStack(spacing: EchoSpace.s) {
                        Button("试听开始") {
                            EchoSoundEngine.shared.playStart()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("试听完成") {
                            EchoSoundEngine.shared.playStop()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - Storage

private struct StorageSettingsPane: View {
    @ObservedObject var appState: AppState
    @State private var directoryError: String?

    var body: some View {
        Form {
            Section("知识库联动") {
                Toggle("同步投递至知识库收件箱（_inbox）", isOn: $appState.deliverToInbox)
                    .disabled(!appState.hasInboxDestination)
                if !appState.hasInboxDestination {
                    Text("请先在下方选择收件箱目录。未启用前录音只进入存储目录。")
                        .font(EchoFont.callout)
                        .foregroundStyle(.secondary)
                }

                if appState.deliverToInbox {
                    Toggle(isOn: $appState.preprocessInboxAudio) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("自动预处理收件箱副本")
                            Text("投递前转为单声道 64 kbps 并按 25 分钟切片，原始存档保持不变。收件箱需要保留左右分轨时请关闭此项。")
                                .font(EchoFont.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .animation(EchoMotion.present, value: appState.deliverToInbox)

            Section("目录位置") {
                if let directoryError {
                    Text(directoryError).foregroundStyle(EchoPalette.warning)
                }
                directoryRow(
                    title: "存储目录",
                    path: appState.vaultRootPath,
                    url: appState.vaultRootURL,
                    onPick: { appState.vaultRootPath = $0 }
                )

                directoryRow(
                    title: "收件箱目录",
                    path: appState.inboxRootPath,
                    url: appState.inboxRootURL,
                    onPick: { path in
                        if appState.inboxRootPath != path { appState.deliverToInbox = false }
                        appState.inboxRootPath = path
                    }
                )

                quickSaveDirectoryRow
            }

            Section("录音保护") {
                Label("退出或进入睡眠时自动保存", systemImage: "checkmark.shield")
                Text("未命名的录音会存入当月的“自动紧急保存”文件夹。意外中断后，重新打开 EchoVault 会尝试找回已写入的录音。")
                    .font(EchoFont.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var quickSaveDirectoryRow: some View {
        let configuredURL = appState.quickSaveRootURL
        return LabeledContent("随手存目录") {
            HStack(spacing: EchoSpace.s) {
                if let configuredURL {
                    Text((configuredURL.path as NSString).abbreviatingWithTildeInPath)
                        .font(EchoFont.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(configuredURL.path)
                } else {
                    Text("未指定（首次随手存时选择）")
                        .font(EchoFont.callout)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                Button(configuredURL == nil ? "选择…" : "更改…") {
                    chooseFolder(initialPath: appState.quickSaveRootPath, title: "选择随手存目录") {
                        appState.quickSaveRootPath = $0
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("在访达中显示") {
                    if let configuredURL {
                        openFolder(configuredURL)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(configuredURL == nil)
            }
        }
    }

    private func directoryRow(
        title: String,
        path: String,
        url: URL,
        onPick: @escaping (String) -> Void
    ) -> some View {
        LabeledContent(title) {
            HStack(spacing: EchoSpace.s) {
                Text(path.isEmpty ? "未选择" : (path as NSString).abbreviatingWithTildeInPath)
                    .font(EchoFont.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)

                Button("更改…") {
                    chooseFolder(initialPath: path, title: "选择\(title)", onPick: onPick)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("在访达中显示") {
                    openFolder(url)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(path.isEmpty)
            }
        }
    }

    private func chooseFolder(initialPath: String, title: String, onPick: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        let trimmed = initialPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: trimmed, isDirectory: true)
        } else {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Desktop", isDirectory: true)
        }
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try AudioFileArchiver.validateDestination(url)
                directoryError = nil
                onPick(url.path)
            } catch { directoryError = error.localizedDescription }
        }
    }

    private func openFolder(_ url: URL) {
        do {
            try AudioFileArchiver.validateDestination(url)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            directoryError = nil
            NSWorkspace.shared.open(url)
        } catch { directoryError = error.localizedDescription }
    }
}

// MARK: - Categories & Customers

private struct CategoriesCustomersSettingsPane: View {
    @ObservedObject var appState: AppState

    @State private var newCategoryDraft = ""
    @State private var editingCategory: String?
    @State private var editingCategoryDraft = ""

    @State private var editingCustomer: String?
    @State private var editingCustomerDraft = ""

    var body: some View {
        Form {
            Section {
                List {
                    ForEach(appState.categories, id: \.self) { category in
                        HStack(spacing: EchoSpace.s) {
                            if editingCategory == category {
                                TextField("分类名称", text: $editingCategoryDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { commitCategoryRename() }
                                Button("保存") { commitCategoryRename() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                Button("取消") { editingCategory = nil }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            } else {
                                Text(category)
                                    .font(EchoFont.body)
                                Spacer()
                                Button("重命名") {
                                    editingCategory = category
                                    editingCategoryDraft = category
                                }
                                .buttonStyle(.borderless)
                                .font(EchoFont.caption)

                                Button {
                                    appState.removeCustomCategory(category)
                                } label: {
                                    Image(systemName: "trash")
                                        .imageScale(.small)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .disabled(appState.categories.count <= 1)
                                .accessibilityLabel("删除分类 \(category)")
                            }
                        }
                    }
                    .onMove { source, destination in
                        appState.categories.move(fromOffsets: source, toOffset: destination)
                    }
                }
                .frame(minHeight: 140)

                HStack(spacing: EchoSpace.s) {
                    TextField("输入新分类名称", text: $newCategoryDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { addCategory() }
                    Button("添加分类") { addCategory() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(newCategoryDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("分类（可拖动排序）")
            }

            Section("常用客户") {
                if appState.recentCustomers.isEmpty {
                    Text("暂无常用客户记录，存储录音填写客户后会自动沉淀在此")
                        .font(EchoFont.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.recentCustomers, id: \.self) { customer in
                        HStack(spacing: EchoSpace.s) {
                            if editingCustomer == customer {
                                TextField("客户名称", text: $editingCustomerDraft)
                                    .textFieldStyle(.roundedBorder)
                                    .onSubmit { commitCustomerRename() }
                                Button("保存") { commitCustomerRename() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                Button("取消") { editingCustomer = nil }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                            } else {
                                Text(customer)
                                    .font(EchoFont.body)
                                Spacer()
                                Button("重命名") {
                                    editingCustomer = customer
                                    editingCustomerDraft = customer
                                }
                                .buttonStyle(.borderless)
                                .font(EchoFont.caption)

                                Button {
                                    appState.removeRecentCustomer(customer)
                                } label: {
                                    Image(systemName: "trash")
                                        .imageScale(.small)
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("移除客户 \(customer)")
                            }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func addCategory() {
        if appState.addCustomCategory(newCategoryDraft) != nil {
            newCategoryDraft = ""
        }
    }

    private func commitCategoryRename() {
        guard let original = editingCategory else { return }
        _ = appState.renameCategory(from: original, to: editingCategoryDraft)
        editingCategory = nil
        editingCategoryDraft = ""
    }

    private func commitCustomerRename() {
        guard let original = editingCustomer else { return }
        _ = appState.renameRecentCustomer(from: original, to: editingCustomerDraft)
        editingCustomer = nil
        editingCustomerDraft = ""
    }
}

// MARK: - Shortcuts

private struct ShortcutsSettingsPane: View {
    @ObservedObject var appState: AppState
    let hotKeyManager: HotKeyManager
    @ObservedObject var monitor: SingleKeyMonitor

    var body: some View {
        Form {
            Section("全局快捷键") {
                LabeledContent("开始 / 结束录音") {
                    HotKeyRecorderView(appState: appState, hotKeyManager: hotKeyManager)
                        .disabled(monitor.isTesting || appState.isStartingRecording || appState.isDiagnosticSession)
                }
            }

            SingleKeySettingsSection(monitor: monitor, appState: appState)

            Section("存储面板快捷键") {
                LabeledContent("快速选择前 9 个分类") {
                    KeyHint(text: "⌘1 – ⌘9")
                }
                LabeledContent("立即存储录音") {
                    KeyHint(text: "↵")
                }
                LabeledContent("稍后处理（收起面板）") {
                    KeyHint(text: "Esc")
                }
            }
        }
        .formStyle(.grouped)
    }
}

// MARK: - About

private struct AboutSettingsPane: View {
    @ObservedObject var appState: AppState
    private var versionString: String {
        let short = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "开发版"
        let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String) ?? "未标记构建"
        return "版本 \(short) (\(build))"
    }

    var body: some View {
        VStack(spacing: EchoSpace.m) {
            Spacer()

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)

            Text("EchoVault")
                .font(EchoFont.sectionTitle)

            Text(versionString)
                .font(EchoFont.callout)
                .foregroundStyle(.secondary)

            Text("当前格式为\(appState.outputSpec.title)。\(appState.outputSpec.detailDescription)。系统音频可能包含其他应用的播放内容。")
                .font(EchoFont.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 340)

            Spacer()
        }
        .padding(EchoSpace.xxl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
