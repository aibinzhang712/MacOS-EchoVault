import AppKit
import SwiftUI

/// Idle/Recording hero section inside the menu bar popover with calm monochrome surfaces
/// and neutral macOS-native controls.
struct TransportSection: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: RecordingCoordinator
    @ObservedObject var discardAuth: DiscardAuthService
    let levelHistory: LevelHistory

    @State private var isConfirmingDiscard = false
    @State private var discardResetTask: Task<Void, Never>?

    private var isShowingPopoverAuth: Bool {
        discardAuth.session(for: .popover) != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: EchoSpace.m) {
            if appState.phase.isRecording {
                recordingCard
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                if isShowingPopoverAuth {
                    DiscardAuthPrompt(
                        auth: discardAuth,
                        surface: .popover,
                        layout: .card,
                        onDark: false,
                        verb: "丢弃录音",
                        awaitingDetail: "录音仍在继续 · \(appState.formattedElapsedTime)",
                        showsRecordingDot: true
                    )
                    .padding(EchoSpace.m)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        RoundedRectangle(cornerRadius: EchoRadius.card, style: .continuous)
                            .fill(.fill.tertiary)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: EchoRadius.card, style: .continuous)
                            .strokeBorder(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(colorScheme == .dark ? 0.18 : 0.65),
                                        Color.primary.opacity(0.10)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ),
                                lineWidth: 0.75
                            )
                    )
                    .shadow(color: Color.black.opacity(0.08), radius: 8, y: 2)
                    .transition(.asymmetric(
                        insertion: .offset(y: 6).combined(with: .opacity),
                        removal: .opacity
                    ))
                } else {
                    recordingControlRow
                        .transition(.opacity)
                }
            } else {
                idleDeviceCard
                    .transition(.opacity.combined(with: .scale(scale: 0.98)))
                idlePrimaryButton
            }
        }
        .animation(
            EchoMotion.resolve(EchoMotion.morph, reduceMotion: reduceMotion),
            value: appState.phase.isRecording
        )
        .animation(
            EchoMotion.resolve(EchoMotion.tap, reduceMotion: reduceMotion),
            value: isConfirmingDiscard
        )
        .animation(
            EchoMotion.resolve(EchoMotion.authMorph, reduceMotion: reduceMotion),
            value: isShowingPopoverAuth
        )
        .onChange(of: appState.phase) { _, newPhase in
            if !newPhase.isRecording {
                resetDiscardGuard()
            }
        }
    }

    // MARK: - Idle State

    private var idleDeviceCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            idleRouteRow(
                label: "麦克风",
                symbol: appState.currentRoute.inputKind.micSymbol,
                name: appState.currentRoute.inputName
            )
            idleRouteRow(
                label: "系统",
                symbol: appState.currentRoute.outputKind.outputSymbol,
                name: appState.currentRoute.outputName
            )
        }
        .padding(EchoSpace.m)
        .frame(maxWidth: .infinity, alignment: .leading)
        .echoCard()
    }

    private func idleRouteRow(label: String, symbol: String, name: String) -> some View {
        HStack(spacing: EchoSpace.s) {
            IconTile(systemName: symbol, size: 26)

            Text(label)
                .font(EchoFont.body)
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)

            Text(name)
                .font(EchoFont.body)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(name)
        }
    }

    private var idleActionTitle: String {
        if appState.isFinishingRecording { return "正在保存录音…" }
        return appState.isStartingRecording ? "取消启动" : "开始录音"
    }

    private var idlePrimaryButton: some View {
        Button {
            if appState.isStartingRecording { coordinator.toggleRecording() }
            else { coordinator.startRecording() }
        } label: {
            HStack(spacing: EchoSpace.s) {
                if appState.isStartingRecording || appState.isFinishingRecording {
                    ProgressView().controlSize(.small)
                } else {
                    RecordGlyph(shape: .dot, size: 10)
                }
                Text(idleActionTitle)
                Spacer(minLength: EchoSpace.xs)
                if !appState.isFinishingRecording && appState.hotKeyError == nil { KeyHint(text: appState.hotKeyDisplay) }
            }
        }
        .buttonStyle(EchoButtonStyle(kind: .neutral, size: .large, fullWidth: true))
        .disabled(appState.isFinishingRecording)
        .accessibilityLabel(idleActionTitle)
        .help(appState.hotKeyError == nil ? "\(idleActionTitle) (\(appState.hotKeyDisplay))" : idleActionTitle)
    }

    // MARK: - Recording State

    private var recordingCard: some View {
        VStack(alignment: .leading, spacing: EchoSpace.m) {
            Text(appState.formattedElapsedTime)
                .font(EchoFont.timer)
                .foregroundStyle(.primary)
                .contentTransition(.identity)

            StereoWaveformView(
                history: levelHistory,
                height: 40
            )

            VStack(alignment: .leading, spacing: 6) {
                recordingRouteRow(
                    isMe: true,
                    label: "麦克风",
                    name: appState.currentRoute.inputName
                )
                recordingRouteRow(
                    isMe: false,
                    label: "系统",
                    name: appState.currentRoute.outputName
                )
            }

            if let warning = appState.recordingWarning {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(EchoPalette.warning)
                    Text(warning)
                        .font(EchoFont.callout)
                        .foregroundStyle(EchoPalette.warning)
                        .lineLimit(2)
                        .help(warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .echoCard()
    }

    private func recordingRouteRow(isMe: Bool, label: String, name: String) -> some View {
        HStack(spacing: EchoSpace.s) {
            TrackSwatch(isMe: isMe)

            Text(label)
                .font(EchoFont.callout)
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .leading)

            Text(name)
                .font(EchoFont.callout)
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(name)
        }
    }

    private var recordingControlRow: some View {
        HStack(spacing: 10) {
            discardButton

            Button {
                resetDiscardGuard()
                coordinator.stopAndPresentNamingWindow()
            } label: {
                HStack(spacing: EchoSpace.s) {
                    RecordGlyph(shape: .square, size: 10)
                    Text("结束并存储")
                        .lineLimit(1)
                    Spacer(minLength: EchoSpace.xs)
                    if appState.hotKeyError == nil {
                        KeyHint(text: appState.hotKeyDisplay)
                            .lineLimit(1)
                    }
                }
            }
            .buttonStyle(EchoButtonStyle(kind: .neutral, size: .large, fullWidth: true))
            .accessibilityLabel("结束并存储录音")
            .help(appState.hotKeyError == nil ? "结束并存储录音 (\(appState.hotKeyDisplay))" : "结束并存储录音")

            if !(!appState.requireAuthToDiscard && isConfirmingDiscard) {
                quickSaveButton
            }
        }
    }

    private var quickSaveTooltip: String {
        appState.quickSaveFolderName.map { "随手存至「\($0)」" } ?? "随手存（首次点击选择文件夹）"
    }

    private var quickSaveButton: some View {
        Button {
            resetDiscardGuard()
            coordinator.stopAndQuickSave()
        } label: {
            Image(systemName: "square.and.arrow.down")
                .font(.system(size: 14, weight: .medium))
                .symbolRenderingMode(.hierarchical)
        }
        .buttonStyle(EchoButtonStyle(kind: .neutral, size: .large, isCircular: true))
        .disabled(discardAuth.isAuthenticating)
        .accessibilityLabel(quickSaveTooltip)
        .help(quickSaveTooltip)
    }

    @ViewBuilder
    private var discardButton: some View {
        if !appState.requireAuthToDiscard && isConfirmingDiscard {
            Button {
                handleDiscardClick()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "trash.fill")
                        .font(.system(size: 12, weight: .medium))
                    Text("确认丢弃")
                }
            }
            .buttonStyle(EchoButtonStyle(kind: .destructiveTinted, size: .large))
            .disabled(discardAuth.isAuthenticating)
            .accessibilityLabel("确认丢弃当前录音")
            .help("再次点击确认丢弃当前录音")
        } else {
            Button {
                handleDiscardClick()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
            }
            .buttonStyle(EchoButtonStyle(kind: .neutral, size: .large, isCircular: true))
            .disabled(discardAuth.isAuthenticating)
            .accessibilityLabel(appState.requireAuthToDiscard ? "丢弃本次录音，需验证触控 ID" : "丢弃本次录音")
            .help(appState.requireAuthToDiscard ? "丢弃本次录音（需验证触控 ID）" : "丢弃本次录音")
        }
    }

    // MARK: - Discard Guard

    private func handleDiscardClick() {
        if appState.requireAuthToDiscard {
            resetDiscardGuard()
            coordinator.requestDiscardActiveRecording(from: .popover)
            return
        }
        if isConfirmingDiscard {
            resetDiscardGuard()
            coordinator.requestDiscardActiveRecording(from: .popover)
        } else {
            isConfirmingDiscard = true
            discardResetTask?.cancel()
            discardResetTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                if !Task.isCancelled {
                    isConfirmingDiscard = false
                }
            }
        }
    }

    private func resetDiscardGuard() {
        discardResetTask?.cancel()
        discardResetTask = nil
        isConfirmingDiscard = false
    }
}
