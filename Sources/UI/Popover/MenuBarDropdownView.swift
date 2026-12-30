import AppKit
import SwiftUI

/// macOS 27 native menu bar popover for EchoVault.
/// Relies on `NSPopover`'s system glass (L0), neutral `.echoCard()` (L1),
/// and monochrome neutral controls (`EchoButtonStyle`) so tinted wallpaper glass stays calm and legible.
struct MenuBarDropdownView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: RecordingCoordinator
    let levelHistory: LevelHistory
    var onOpenSettings: () -> Void
    var onPointerInside: (Bool) -> Void = { _ in }

    var body: some View {
        VStack(alignment: .leading, spacing: EchoSpace.m) {
            headerBar
            priorityBannerSection
            if appState.hasPendingArchiveWindow {
                EchoBanner(kind: .warning, title: "有录音待存储", symbol: "tray.full.fill",
                           action: EchoBannerAction(title: "查看") { coordinator.bringPendingSaveWindowToFront() })
            }
            if let failure = appState.hotKeyError {
                EchoBanner(kind: .warning, title: failure, symbol: "keyboard",
                           action: EchoBannerAction(title: "设置", handler: onOpenSettings))
            }
            TransportSection(
                appState: appState,
                coordinator: coordinator,
                discardAuth: coordinator.discardAuth,
                levelHistory: levelHistory
            )
            footerBar
        }
        .padding(14)
        .frame(width: 320)
        .onHover { onPointerInside($0) }
        .onAppear {
            appState.refreshPermissions()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: EchoSpace.s) {
            Text("EchoVault")
                .font(EchoFont.headline)
                .foregroundStyle(.primary)

            statusBadge

            Spacer()

            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(EchoIconButtonStyle())
            .accessibilityLabel("偏好设置")
            .help("偏好设置")
        }
    }

    @ViewBuilder
    private var statusBadge: some View {
        switch appState.phase {
        case .idle:
            if appState.isStartingRecording {
                Text("正在启动").font(EchoFont.callout).foregroundStyle(.secondary)
            }

        case .recording:
            HStack(spacing: 5) {
                RecordingDot(size: 7)
                Text("录音中")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
            }

        case .error:
            HStack(spacing: 4) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                Text("异常")
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(EchoPalette.warning)
        }
    }

    // MARK: - Priority Single Banner

    private var bannerKey: String {
        if appState.needsPermissionOnboarding { return "onboarding" }
        if appState.hasPermissionIssue { return "permission:\(appState.isMicDenied):\(appState.isSystemAudioDenied)" }
        if let err = appState.statusBannerMessage { return "error:\(err)" }
        if appState.activeInboxPreprocessCount > 0 { return "preprocessing:\(appState.activeInboxPreprocessCount)" }
        if let toast = appState.routeToastMessage { return "toast:\(toast)" }
        return ""
    }

    @ViewBuilder
    private var priorityBannerSection: some View {
        Group {
            if appState.needsPermissionOnboarding {
                EchoBanner(
                    kind: .info,
                    title: "首次使用需要授权麦克风与系统音频",
                    symbol: "mic.badge.plus",
                    action: EchoBannerAction(title: "去授权") {
                        OnboardingWindowController.shared.show()
                    }
                )
            } else if appState.hasPermissionIssue {
                EchoBanner(
                    kind: .warning,
                    title: permissionSummaryText,
                    action: EchoBannerAction(title: "打开设置") {
                        let pane = appState.isMicDenied ? "Privacy_Microphone" : "Privacy_AudioCapture"
                        openPrivacySettings(pane)
                    }
                )
            } else if let errorMsg = appState.statusBannerMessage {
                EchoBanner(
                    kind: .error, title: errorMsg,
                    action: coordinator.needsRecovery ? EchoBannerAction(title: "重试恢复") {
                        coordinator.recoverOrphanedTempRecordings()
                    } : nil
                )
            } else if appState.systemAudioPermissionStatus == .unknown, !appState.phase.isRecording {
                EchoBanner(kind: .info, title: "系统音频权限待确认，开始时将检查采集状态。",
                           action: EchoBannerAction(title: "设置") { openPrivacySettings("Privacy_AudioCapture") })
            } else if appState.activeInboxPreprocessCount > 0 {
                EchoBanner(
                    kind: .info,
                    title: "正在预处理收件箱录音…",
                    symbol: "waveform"
                )
            } else if let toast = appState.routeToastMessage {
                EchoBanner(kind: .success, title: toast)
            }
        }
        .transition(.move(edge: .top).combined(with: .opacity))
        .animation(EchoMotion.resolve(EchoMotion.present, reduceMotion: reduceMotion), value: bannerKey)
    }

    private var permissionSummaryText: String {
        if appState.isMicDenied && appState.isSystemAudioDenied {
            return "请在系统设置中开启麦克风与系统音频权限"
        } else if appState.isMicDenied {
            return "请在「隐私与安全性 → 麦克风」开启 EchoVault"
        } else {
            return "请在「隐私与安全性 → 录屏与系统音频」开启 EchoVault"
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        VStack(spacing: EchoSpace.s) {
            Divider()
                .opacity(0.6)

            HStack(spacing: EchoSpace.s) {
                Button {
                    openFolder(appState.vaultRootURL)
                } label: {
                    Label("存储目录", systemImage: "folder")
                        .symbolRenderingMode(.hierarchical)
                }
                .buttonStyle(EchoButtonStyle(kind: .plain, size: .small))
                .accessibilityLabel("打开存储目录")
                .help("打开存储目录：\(appState.vaultRootPath)")

                Button {
                    coordinator.showPendingItems()
                } label: {
                    let count = coordinator.pendingItemCount
                    Label(count > 0 ? "待处理 \(count)" : "待处理", systemImage: "tray")
                }
                .buttonStyle(EchoButtonStyle(kind: .plain, size: .small))
                .help("查看待恢复、待存储和待投递的录音")

                Spacer(minLength: EchoSpace.xs)

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    Image(systemName: "power")
                }
                .buttonStyle(EchoIconButtonStyle())
                .accessibilityLabel("退出 EchoVault")
                .help("退出 EchoVault")
            }
        }
    }

    // MARK: - Helpers

    private func openFolder(_ url: URL) {
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.open(url)
    }

    private func openPrivacySettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
