import AppKit
import SwiftUI

/// 3-step first-launch onboarding window (Welcome -> Permissions -> Storage).
@MainActor
final class OnboardingWindowController {
    static let shared = OnboardingWindowController()
    static let completedKey = "echovault.onboardingCompleted"

    private var window: NSWindow?
    private weak var appState: AppState?

    private init() {}

    func configure(appState: AppState) {
        self.appState = appState
    }

    var isCompleted: Bool {
        appState?.isDiagnosticSession != true && UserDefaults.standard.bool(forKey: Self.completedKey)
    }

    func markCompleted() {
        guard appState?.isDiagnosticSession != true else { return }
        UserDefaults.standard.set(true, forKey: Self.completedKey)
    }

    func show() {
        guard let appState else { return }

        if let existing = window {
            NSApp.activate(ignoringOtherApps: true)
            existing.makeKeyAndOrderFront(nil)
            return
        }

        let rootView = OnboardingRootView(appState: appState) { [weak self] in
            self?.markCompleted()
            self?.window?.close()
            self?.window = nil
        }

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 440),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = ""
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.contentViewController = NSHostingController(rootView: rootView)
        win.setContentSize(NSSize(width: 520, height: 440))
        win.center()

        self.window = win
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
    }
}

private struct OnboardingRootView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var appState: AppState
    let onComplete: () -> Void

    @State private var step = 0
    @State private var pollTimer: Timer?
    @State private var directoryError: String?

    var body: some View {
        VStack(spacing: 0) {
            // Step indicator dots
            HStack(spacing: EchoSpace.s) {
                ForEach(0..<3, id: \.self) { idx in
                    Circle()
                        .fill(idx == step ? Color.accentColor : Color.secondary.opacity(0.3))
                        .frame(width: 7, height: 7)
                }
            }
            .padding(.top, EchoSpace.xl)
            .padding(.bottom, EchoSpace.l)

            Group {
                switch step {
                case 0: welcomeStep
                case 1: permissionsStep
                default: storageStep
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, EchoSpace.xxl)
            .animation(EchoMotion.resolve(EchoMotion.present, reduceMotion: reduceMotion), value: step)

            Divider()

            HStack {
                if step > 0 {
                    Button("上一步") {
                        step -= 1
                    }
                    .buttonStyle(.bordered)
                }

                Spacer()

                if step < 2 {
                    Button("继续") {
                        step += 1
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("开始使用") {
                        onComplete()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(.horizontal, EchoSpace.xl)
            .padding(.vertical, EchoSpace.m)
        }
        .frame(width: 520, height: 440)
        .onAppear {
            startPermissionPolling()
        }
        .onDisappear {
            pollTimer?.invalidate()
            pollTimer = nil
        }
    }

    // MARK: - Step 1: Welcome

    private var welcomeStep: some View {
        VStack(spacing: EchoSpace.l) {
            Spacer()

            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 88, height: 88)

            VStack(spacing: EchoSpace.s) {
                Text("EchoVault")
                    .font(EchoFont.largeTitle)

                Text("同时记录麦克风和系统播放的音频\n系统声可能包含会议以外的应用声音。")
                    .font(EchoFont.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
            }
            Picker("录音格式", selection: $appState.outputSpec) {
                ForEach(OutputSpec.allCases) { spec in Text(spec.title).tag(spec) }
            }
            .fixedSize()
            .disabled(appState.phase.isRecording || appState.isStartingRecording)
            Text(appState.outputSpec.detailDescription + "。分角色转写请选择左右分轨。")
                .font(EchoFont.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            Spacer()
        }
    }

    // MARK: - Step 2: Permissions

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: EchoSpace.l) {
            VStack(alignment: .leading, spacing: EchoSpace.xs) {
                Text("开启音频录制权限")
                    .font(EchoFont.sectionTitle)
                Text("启动录音时需要以下权限。兼容模式下，系统音频权限由系统在开始采集时确认。")
                    .font(EchoFont.body)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: EchoSpace.m) {
                permissionRow(
                    symbol: "mic.fill",
                    title: "麦克风权限",
                    subtitle: "记录本机麦克风的声音",
                    state: micPermissionState,
                    onAuthorize: { appState.requestInitialPermissionsOnLaunch() },
                    onOpenSettings: { openPrivacySettings("Privacy_Microphone") }
                )

                permissionRow(
                    symbol: "speaker.wave.2.fill",
                    title: "系统音频权限",
                    subtitle: "记录会议和其他应用的播放声音",
                    state: systemPermissionState,
                    onAuthorize: { appState.requestInitialPermissionsOnLaunch() },
                    onOpenSettings: { openPrivacySettings("Privacy_AudioCapture") }
                )
            }

            Spacer()
        }
    }

    private enum PermissionUIState {
        case granted
        case notDetermined
        case denied
    }

    private var micPermissionState: PermissionUIState {
        if appState.micPermissionGranted { return .granted }
        if appState.isMicDenied { return .denied }
        return .notDetermined
    }

    private var systemPermissionState: PermissionUIState {
        switch appState.systemAudioPermissionStatus {
        case .authorized: return .granted
        case .denied: return .denied
        case .unknown: return .notDetermined
        }
    }

    private func permissionRow(
        symbol: String,
        title: String,
        subtitle: String,
        state: PermissionUIState,
        onAuthorize: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void
    ) -> some View {
        HStack(spacing: EchoSpace.m) {
            IconTile(systemName: symbol, size: 32)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(EchoFont.headline)
                Text(subtitle)
                    .font(EchoFont.callout)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            switch state {
            case .granted:
                HStack(spacing: EchoSpace.xs) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(EchoPalette.success)
                    Text("已授权")
                        .font(EchoFont.callout)
                        .foregroundStyle(.secondary)
                }
            case .notDetermined:
                if appState.disablePrivateAPIs && symbol == "speaker.wave.2.fill" {
                    Button("系统设置", action: onOpenSettings).controlSize(.small)
                } else {
                    Button("授权", action: onAuthorize)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            case .denied:
                Button("打开系统设置", action: onOpenSettings)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .padding(EchoSpace.m)
        .echoCard()
    }

    // MARK: - Step 3: Storage

    private var storageStep: some View {
        VStack(alignment: .leading, spacing: EchoSpace.l) {
            VStack(alignment: .leading, spacing: EchoSpace.xs) {
                Text("确认存储位置")
                    .font(EchoFont.sectionTitle)
                Text("录音默认在本地分类存储。选择收件箱并启用投递后，才会生成额外副本。")
                    .font(EchoFont.body)
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: EchoSpace.m) {
                storageCard(
                    title: "永久存储目录",
                    path: appState.vaultRootPath,
                    onPick: { appState.vaultRootPath = $0 }
                )

                storageCard(
                    title: "知识库收件箱（_inbox）",
                    path: appState.inboxRootPath,
                    onPick: { path in
                        if appState.inboxRootPath != path { appState.deliverToInbox = false }
                        appState.inboxRootPath = path
                    }
                )
                Toggle("默认投递到此收件箱", isOn: $appState.deliverToInbox)
                    .disabled(!appState.hasInboxDestination)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if appState.deliverToInbox {
                    Toggle("预处理为单声道副本，关闭可保留原始声道", isOn: $appState.preprocessInboxAudio)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                if let directoryError { Text(directoryError).foregroundStyle(EchoPalette.warning) }
            }

            Spacer()
        }
    }

    private func storageCard(title: String, path: String, onPick: @escaping (String) -> Void) -> some View {
        HStack(spacing: EchoSpace.m) {
            VStack(alignment: .leading, spacing: EchoSpace.xs) {
                Text(title)
                    .font(EchoFont.headline)
                Text(path.isEmpty ? "未选择" : (path as NSString).abbreviatingWithTildeInPath)
                    .font(EchoFont.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(path)
            }

            Spacer()

            Button(path.isEmpty ? "选择…" : "更改…") {
                chooseFolder(initialPath: path, title: "选择\(title)", onPick: onPick)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(EchoSpace.m)
        .echoCard()
    }

    // MARK: - Helpers

    private func startPermissionPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in
                if NSApp.isActive {
                    appState.refreshPermissions()
                }
            }
        }
    }

    private func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func chooseFolder(initialPath: String, title: String, onPick: @escaping (String) -> Void) {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = initialPath.isEmpty ? URL.documentsDirectory : URL(fileURLWithPath: initialPath, isDirectory: true)
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try AudioFileArchiver.validateDestination(url)
                directoryError = nil
                onPick(url.path)
            } catch { directoryError = error.localizedDescription }
        }
    }
}
