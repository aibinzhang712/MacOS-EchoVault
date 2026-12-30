import AppKit
import SwiftUI

// Adapted from 用量助手 NotchUsage.swift (Apache-2.0)

/// Hardware-notch-fused Dynamic Island view with concave bezel shoulders, camera-clipped peek wings,
/// and click-to-expand recording controls.
struct NotchIslandView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var controller: NotchIslandController
    @ObservedObject var appState: AppState
    @ObservedObject var discardAuth: DiscardAuthService
    let levelHistory: LevelHistory

    @State private var isConfirmingDiscard = false
    @State private var discardResetTask: Task<Void, Never>?

    private var isShowingIslandAuth: Bool {
        discardAuth.session(for: .island) != nil
    }

    private var isCard: Bool {
        switch controller.mode {
        case .recording:
            return controller.phase == .expanded
        case .success, .callPrompt, .notice, .hidden:
            return false
        }
    }

    private var morph: Animation? {
        guard !reduceMotion else { return nil }
        switch controller.mode {
        case .hidden:
            return EchoMotion.notchCollapse
        case .recording:
            switch controller.phase {
            case .compact: return EchoMotion.notchCollapse
            case .peek: return EchoMotion.notchPeek
            case .expanded: return EchoMotion.notchExpand
            }
        case .callPrompt:
            return EchoMotion.notchPeek
        case .success:
            return EchoMotion.notchPeek
        case .notice:
            return EchoMotion.notchPeek
        }
    }

    private var wingReveal: AnyTransition {
        reduceMotion ? .identity : .modifier(
            active: NotchWingProgress(progress: 0),
            identity: NotchWingProgress(progress: 1)
        )
    }

    private var cardTransition: AnyTransition {
        reduceMotion ? .identity : .offset(y: 18).combined(with: .opacity)
    }

    var body: some View {
        ZStack(alignment: .top) {
            NotchBackdrop(cameraSize: controller.notchSize).fill(Color.black)
            islandContent
            if isCard {
                NotchSilhouette(bottomRadius: controller.bottomRadius)
                    .stroke(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.0),
                                Color.white.opacity(isShowingIslandAuth ? 0.22 : 0.14)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1.5
                    )
                    .allowsHitTesting(false)
            }
        }
        .frame(width: controller.width, height: controller.height, alignment: .top)
        .clipShape(NotchSilhouette(bottomRadius: controller.bottomRadius))
        .shadow(
            color: Color.black.opacity(isCard ? 0.35 : 0),
            radius: isCard ? 16 : 0,
            y: isCard ? 6 : 0
        )
        .contentShape(Rectangle())
        .onTapGesture {
            if controller.mode == .recording && controller.phase != .expanded {
                controller.expand()
            }
        }
        .environment(\.colorScheme, .dark)
        .foregroundStyle(.white)
        .animation(morph, value: controller.mode)
        .animation(morph, value: controller.phase)
        .animation(
            EchoMotion.resolve(EchoMotion.tap, reduceMotion: reduceMotion),
            value: isConfirmingDiscard
        )
        .animation(
            EchoMotion.resolve(EchoMotion.authMorph, reduceMotion: reduceMotion),
            value: isShowingIslandAuth
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onChange(of: controller.phase) { _, newPhase in
            if newPhase != .expanded {
                resetDiscardGuard()
            }
        }
        .onChange(of: controller.mode) { _, newMode in
            if newMode != .recording {
                resetDiscardGuard()
            }
        }
    }

    // MARK: - Mode Content

    @ViewBuilder
    private var islandContent: some View {
        switch controller.mode {
        case .hidden:
            EmptyView()

        case .recording:
            switch controller.phase {
            case .compact:
                compactRecordingView
                    .transition(.opacity)
            case .peek:
                peekRecordingView
                    .transition(wingReveal)
            case .expanded:
                expandedRecordingView
                    .transition(cardTransition)
            }

        case .callPrompt(let appName):
            callPromptView(appName: appName)
                .transition(wingReveal)

        case .success(let title, let detail, let url):
            successView(title: title, detail: detail, url: url)
                .transition(wingReveal)

        case .notice(let symbol, let text):
            noticeView(symbol: symbol, text: text)
                .transition(.opacity)
        }
    }

    @ViewBuilder private var recordingGlyph: some View {
        if let warning = appState.recordingWarning {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.orange)
                .help(warning)
                .accessibilityLabel(warning)
        } else {
            RecordingDot(size: 8)
        }
    }

    private var compactRecordingView: some View {
        HStack(spacing: 0) {
            recordingGlyph
                .frame(width: NotchIslandLayout.residentWing, height: controller.notchSize.height)

            Color.clear
                .frame(width: controller.notchSize.width)

            Text(appState.formattedElapsedTime)
                .font(.system(size: 13, weight: .semibold))
                .monospacedDigit()
                .lineLimit(1)
                .foregroundStyle(.white)
                .contentTransition(.identity)
                .frame(width: NotchIslandLayout.residentWing, height: controller.notchSize.height)
        }
        .frame(height: controller.notchSize.height)
    }

    private var peekRecordingView: some View {
        HStack(spacing: 0) {
            NotchWing(towardCenter: 1, anchorOuter: true) {
                HStack(spacing: 6) {
                    recordingGlyph
                    VStack(alignment: .leading, spacing: 0) {
                        Text(appState.formattedElapsedTime)
                            .font(.system(size: 13, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(height: 15)

                        Text(appState.recordingWarning == nil ? "录音中" : "检查音频")
                            .font(EchoFont.caption)
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                            .frame(height: 13)
                    }
                }
            }

            Color.clear
                .frame(width: controller.notchSize.width)

            NotchWing(towardCenter: -1, anchorOuter: true) {
                StereoWaveformView(
                    history: levelHistory,
                    height: 22
                )
                .frame(width: 96)
            }
        }
        .frame(
            width: controller.notchSize.width + NotchIslandLayout.combinedWingWidth,
            height: controller.notchSize.height
        )
        .help("点击展开录音控制")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(appState.recordingWarning ?? "正在录音 \(appState.formattedElapsedTime)，点击展开录音控制")
    }

    private var expandedRecordingView: some View {
        VStack(spacing: 0) {
            Color.clear.frame(height: controller.notchSize.height)

            if isShowingIslandAuth {
                DiscardAuthPrompt(
                    auth: discardAuth,
                    surface: .island,
                    layout: .card,
                    onDark: true,
                    verb: "丢弃录音",
                    awaitingDetail: "录音仍在继续 · \(appState.formattedElapsedTime)",
                    showsRecordingDot: true
                )
                .padding(.horizontal, 18)
                .padding(.top, EchoSpace.s)
                .padding(.bottom, EchoSpace.m)
                .transition(.offset(y: 4).combined(with: .opacity))
            } else {
                VStack(alignment: .leading, spacing: EchoSpace.s) {
                    HStack(alignment: .center, spacing: EchoSpace.s) {
                        recordingGlyph

                        Text(appState.formattedElapsedTime)
                            .font(EchoFont.islandTimer)
                            .foregroundStyle(.white)
                            .contentTransition(.identity)

                        Spacer(minLength: EchoSpace.s)

                        StereoWaveformView(
                            history: levelHistory,
                            height: 28
                        )
                        .frame(width: 150)
                    }

                    HStack(alignment: .center, spacing: EchoSpace.s) {
                        VStack(alignment: .leading, spacing: 2) {
                            if let warning = appState.recordingWarning {
                                Text(warning)
                                    .font(EchoFont.callout)
                                    .foregroundStyle(.orange)
                                    .lineLimit(2)
                                    .help(warning)
                            } else {
                                Text("麦克风 · \(appState.currentRoute.inputName)")
                                    .font(EchoFont.callout)
                                    .foregroundStyle(.white.opacity(0.6))
                                    .lineLimit(1)
                                Text("系统 · \(appState.currentRoute.outputName)")
                                    .font(EchoFont.callout)
                                    .foregroundStyle(.white.opacity(0.6))
                                    .lineLimit(1)
                            }
                        }

                        Spacer(minLength: EchoSpace.s)

                        if !(!appState.requireAuthToDiscard && isConfirmingDiscard) {
                            Button {
                                resetDiscardGuard()
                                controller.triggerQuickSaveFromIsland()
                            } label: {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.system(size: 12, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                            }
                            .buttonStyle(EchoButtonStyle(kind: .onDark, size: .island, isCircular: true))
                            .disabled(discardAuth.isAuthenticating)
                            .accessibilityLabel(quickSaveTooltip)
                            .help(quickSaveTooltip)
                        }

                        if !appState.requireAuthToDiscard && isConfirmingDiscard {
                            Button("确认丢弃") {
                                handleDiscardClick()
                            }
                            .buttonStyle(EchoButtonStyle(kind: .destructiveTinted, size: .island))
                            .disabled(discardAuth.isAuthenticating)
                            .accessibilityLabel("确认丢弃当前录音")
                        } else {
                            Button {
                                handleDiscardClick()
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 12, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                            }
                            .buttonStyle(EchoButtonStyle(kind: .onDark, size: .island, isCircular: true))
                            .disabled(discardAuth.isAuthenticating)
                            .accessibilityLabel(appState.requireAuthToDiscard ? "丢弃本次录音，需验证触控 ID" : "丢弃本次录音")
                            .help(appState.requireAuthToDiscard ? "丢弃本次录音（需验证触控 ID）" : "丢弃本次录音")
                        }

                        Button {
                            resetDiscardGuard()
                            controller.triggerStopFromIsland()
                        } label: {
                            HStack(spacing: 5) {
                                RecordGlyph(shape: .square, size: 8)
                                Text("结束并存储")
                            }
                        }
                        .buttonStyle(EchoButtonStyle(kind: .onDark, size: .island))
                        .accessibilityLabel("结束并存储录音")
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, EchoSpace.s)
                .padding(.bottom, EchoSpace.m)
                .transition(.opacity)
            }
        }
    }

    private func callPromptView(appName: String?) -> some View {
        HStack(spacing: 0) {
            NotchWing(towardCenter: 1, width: NotchIslandLayout.callWingWidth) {
                HStack(spacing: 7.5) {
                    Image(nsImage: hostAppIcon(for: appName))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 22, height: 22)
                        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))

                    VStack(alignment: .leading, spacing: 0) {
                        Text(CallTitleFormatter.title(for: appName))
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(height: 15)

                        Text("要录下这次通话吗？")
                            .font(EchoFont.caption)
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                            .frame(height: 13)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.leading, 12)
            }

            Color.clear
                .frame(width: controller.notchSize.width)

            NotchWing(towardCenter: -1, width: NotchIslandLayout.callWingWidth) {
                HStack(spacing: 7) {
                    Spacer(minLength: 0)

                    Button("忽略") {
                        controller.triggerCallIgnoreFromIsland()
                    }
                    .buttonStyle(EchoButtonStyle(kind: .plain, size: .small))

                    Button {
                        controller.triggerCallStartFromIsland()
                    } label: {
                        HStack(spacing: 5) {
                            RecordGlyph(shape: .dot, size: 7)
                            Text("录音")
                        }
                    }
                    .buttonStyle(EchoButtonStyle(kind: .onDark, size: .small))
                }
                .padding(.trailing, 12)
            }
        }
        .frame(
            width: controller.notchSize.width + NotchIslandLayout.callCombinedWingWidth,
            height: controller.notchSize.height
        )
    }

    private func successView(title: String, detail: String, url: URL) -> some View {
        HStack(spacing: 0) {
            NotchWing(
                towardCenter: 1,
                width: NotchIslandLayout.successWingWidth,
                anchorOuter: true,
                outerPadding: 12
            ) {
                HStack(spacing: 7) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18))
                        .foregroundStyle(EchoPalette.success)
                        .symbolEffect(.bounce, value: url)

                    VStack(alignment: .leading, spacing: 0) {
                        Text(title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .frame(height: 15)

                        Text(detail)
                            .font(EchoFont.caption)
                            .foregroundStyle(.white.opacity(0.6))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(height: 13)
                    }

                    Spacer(minLength: 0)
                }
                .padding(.trailing, 6)
            }

            Color.clear
                .frame(width: controller.notchSize.width)

            NotchWing(
                towardCenter: -1,
                width: NotchIslandLayout.successWingWidth,
                anchorOuter: true,
                outerPadding: 12
            ) {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                        .font(.system(size: 11, weight: .medium))
                    Text("在访达中显示")
                        .font(.system(size: 12, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.85))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Capsule().fill(Color.white.opacity(0.12)))
            }
        }
        .frame(
            width: controller.notchSize.width + NotchIslandLayout.successCombinedWingWidth,
            height: controller.notchSize.height
        )
        .contentShape(Rectangle())
        .onTapGesture {
            controller.triggerRevealSuccessFromIsland(url)
        }
        .echoPointingCursor()
        .help("点击在访达中定位录音文件")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title) \(detail)，点击在访达中显示")
    }

    private func noticeView(symbol: String, text: String) -> some View {
        HStack(spacing: 0) {
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white.opacity(0.9))
                .symbolEffect(.bounce, value: text)
                .frame(width: NotchIslandLayout.noticeWing, height: controller.notchSize.height)

            Color.clear
                .frame(width: controller.notchSize.width)

            Text(text)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
                .frame(width: NotchIslandLayout.noticeWing, height: controller.notchSize.height)
        }
        .frame(
            width: controller.notchSize.width + 2 * NotchIslandLayout.noticeWing,
            height: controller.notchSize.height
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(text)
    }

    // MARK: - Helpers

    private var quickSaveTooltip: String {
        appState.quickSaveFolderName.map { "随手存至「\($0)」" } ?? "随手存（首次点击选择文件夹）"
    }

    private func hostAppIcon(for appName: String?) -> NSImage {
        if let appName,
           let icon = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == appName })?.icon {
            return icon
        }
        return NSApp.applicationIconImage
    }

    private func handleDiscardClick() {
        if appState.requireAuthToDiscard {
            resetDiscardGuard()
            controller.triggerDiscardFromIsland()
            return
        }
        if isConfirmingDiscard {
            resetDiscardGuard()
            controller.triggerDiscardFromIsland()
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

// MARK: - Adapted Geometry & Wing Shapes (from 用量助手 NotchUsage.swift, Apache-2.0)

/// Draws nothing when the island matches the hardware camera footprint so hidden state is truly invisible.
private struct NotchBackdrop: Shape {
    let cameraSize: NSSize

    func path(in rect: CGRect) -> Path {
        guard rect.width > cameraSize.width + 0.001 || rect.height > cameraSize.height + 0.001 else {
            return Path()
        }
        return Path(rect)
    }
}

/// Connects the top screen bezel to each side of the island with a 3pt concave shoulder.
private struct NotchSilhouette: Shape {
    static let shoulder: CGFloat = 3
    var bottomRadius: CGFloat

    var animatableData: CGFloat {
        get { bottomRadius }
        set { bottomRadius = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let shoulder = min(Self.shoulder, rect.height / 2, rect.width / 4)
        let left = rect.minX + shoulder
        let right = rect.maxX - shoulder
        let radius = min(bottomRadius, rect.height - shoulder, (right - left) / 2)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: left, y: rect.minY + shoulder),
            control: CGPoint(x: left, y: rect.minY)
        )
        path.addArc(
            tangent1End: CGPoint(x: left, y: rect.maxY),
            tangent2End: CGPoint(x: right, y: rect.maxY),
            radius: radius
        )
        path.addArc(
            tangent1End: CGPoint(x: right, y: rect.maxY),
            tangent2End: CGPoint(x: right, y: rect.minY + shoulder),
            radius: radius
        )
        path.addLine(to: CGPoint(x: right, y: rect.minY + shoulder))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY),
            control: CGPoint(x: right, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }
}

private struct NotchWingProgressKey: EnvironmentKey {
    static let defaultValue: CGFloat = 1
}

private extension EnvironmentValues {
    var notchWingProgress: CGFloat {
        get { self[NotchWingProgressKey.self] }
        set { self[NotchWingProgressKey.self] = newValue }
    }
}

private struct NotchWingProgress: AnimatableModifier {
    nonisolated var progress: CGFloat
    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.environment(\.notchWingProgress, progress)
    }
}

private struct NotchWing<Content: View>: View {
    let towardCenter: CGFloat
    let width: CGFloat
    let anchorOuter: Bool
    let outerPadding: CGFloat
    let content: Content
    @Environment(\.notchWingProgress) private var progress

    init(
        towardCenter: CGFloat,
        width: CGFloat = NotchIslandLayout.wingWidth,
        anchorOuter: Bool = false,
        outerPadding: CGFloat = 14,
        @ViewBuilder content: () -> Content
    ) {
        self.towardCenter = towardCenter
        self.width = width
        self.anchorOuter = anchorOuter
        self.outerPadding = outerPadding
        self.content = content()
    }

    var body: some View {
        let travel = max(0, progress)
        let contentTravel = travel - 0.035 * sin(.pi * travel)
        let paddingEdge: Edge.Set = anchorOuter
            ? (towardCenter > 0 ? .leading : .trailing)
            : (towardCenter > 0 ? .trailing : .leading)
        let alignment: Alignment = anchorOuter
            ? (towardCenter > 0 ? .leading : .trailing)
            : (towardCenter > 0 ? .trailing : .leading)
        let paddingAmount: CGFloat = anchorOuter ? outerPadding : 10
        content
            .padding(paddingEdge, paddingAmount)
            .frame(width: width, alignment: alignment)
            .offset(x: towardCenter * width * (1 - contentTravel))
            .clipShape(NotchWingClip(towardCenter: towardCenter))
    }
}

private struct NotchWingClip: Shape {
    let towardCenter: CGFloat

    func path(in rect: CGRect) -> Path {
        Path(
            CGRect(
                x: rect.minX - (towardCenter > 0 ? 16 : 0),
                y: rect.minY,
                width: rect.width + 16,
                height: rect.height
            )
        )
    }
}
