import AppKit
import LocalAuthentication
import LocalAuthenticationEmbeddedUI
import SwiftUI

// MARK: - Embedded Touch ID Host (AppKit Bridge)

@MainActor
private final class TouchIDGlyphHostView: NSView {
    private let authView: LAAuthenticationView
    private let requiredSize: NSSize
    private var didReportMount = false
    var onMount: (() -> Void)?
    var onUnmount: (() -> Void)?

    init(context: LAContext, controlSize: NSControl.ControlSize) {
        let view = LAAuthenticationView(context: context, controlSize: controlSize)
        let fitting = view.fittingSize
        let resolvedSize = (fitting.width > 0 && fitting.height > 0)
            ? fitting
            : NSSize(width: 32, height: 32)
        self.authView = view
        self.requiredSize = resolvedSize
        super.init(frame: NSRect(origin: .zero, size: resolvedSize))
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
        self.authView.frame = NSRect(origin: .zero, size: resolvedSize)
        addSubview(self.authView)

        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel("触控 ID")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize { requiredSize }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        let x = floor((bounds.width - requiredSize.width) / 2.0)
        let y = floor((bounds.height - requiredSize.height) / 2.0)
        let targetFrame = NSRect(x: x, y: y, width: requiredSize.width, height: requiredSize.height)
        if authView.frame != targetFrame {
            authView.frame = targetFrame
        }
        reportMountIfReady()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            reportMountIfReady()
        } else if didReportMount {
            didReportMount = false
            onUnmount?()
        }
    }

    private func reportMountIfReady() {
        guard !didReportMount,
              window != nil,
              bounds.width >= requiredSize.width - 0.5,
              bounds.height >= requiredSize.height - 0.5 else { return }
        didReportMount = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, let win = self.window, self.didReportMount else { return }
            if win.canBecomeKey {
                if !NSApp.isActive {
                    NSRunningApplication.current.activate(options: [.activateAllWindows])
                    NSApp.activate(ignoringOtherApps: true)
                }
                if !win.isKeyWindow {
                    win.makeKeyAndOrderFront(nil)
                }
            }
            self.onMount?()
        }
    }
}

private struct EmbeddedTouchIDGlyph: NSViewRepresentable {
    let laContext: LAContext
    let controlSize: NSControl.ControlSize
    let onMount: () -> Void
    let onUnmount: () -> Void

    func makeNSView(context: Context) -> TouchIDGlyphHostView {
        let host = TouchIDGlyphHostView(context: laContext, controlSize: controlSize)
        host.onMount = onMount
        host.onUnmount = onUnmount
        return host
    }

    func updateNSView(_ nsView: TouchIDGlyphHostView, context: Context) {
        nsView.onMount = onMount
        nsView.onUnmount = onUnmount
    }
}

// MARK: - Breathing Halo & Shake Mechanics

private struct TouchIDBreathingRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let size: CGFloat
    let onDark: Bool
    @State private var expanded = false

    var body: some View {
        if !reduceMotion {
            Circle()
                .strokeBorder(
                    EchoPalette.accent.opacity(
                        expanded ? 0.16 : (onDark ? 0.55 : 0.45)
                    ),
                    lineWidth: 1.25
                )
                .frame(width: size, height: size)
                .scaleEffect(expanded ? 1.13 : 1.0)
                .onAppear {
                    expanded = false
                    withAnimation(.easeInOut(duration: 1.35).repeatForever(autoreverses: true)) {
                        expanded = true
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

struct EchoShakeEffect: GeometryEffect {
    var travel: CGFloat = 6
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let offset = travel * sin(animatableData * .pi * 4)
        return ProjectionTransform(CGAffineTransform(translationX: offset, y: 0))
    }
}

// MARK: - Touch ID Glyph Circle

/// IMPORTANT: Ancestors of `TouchIDGlyph` (and `DiscardAuthPrompt`) must never apply `.scale` / `.scaleEffect` / 3D transforms,
/// because `LAAuthenticationView`'s anti-spoofing check rejects non-1:1 layout dimensions (`View did layout with invalid dimensions`).
struct TouchIDGlyph: View {
    @Environment(\.colorScheme) private var colorScheme
    let session: DiscardAuthSession?
    let stage: DiscardAuthStage
    let size: CGFloat
    let onDark: Bool
    @ObservedObject var auth: DiscardAuthService

    private var glyphDimension: CGFloat {
        32
    }

    private var controlSize: NSControl.ControlSize {
        .small
    }

    private var medallionFill: AnyShapeStyle {
        if onDark {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [Color.white.opacity(0.16), Color.white.opacity(0.09)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        if colorScheme == .dark {
            return AnyShapeStyle(Color.white.opacity(0.12))
        }
        return AnyShapeStyle(Color.white.opacity(0.94))
    }

    private var medallionBorder: AnyShapeStyle {
        if onDark {
            return AnyShapeStyle(
                LinearGradient(
                    colors: [Color.white.opacity(0.26), Color.white.opacity(0.08)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
        }
        return AnyShapeStyle(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.10))
    }

    var body: some View {
        ZStack {
            if stage == .awaitingTouch {
                TouchIDBreathingRing(size: size, onDark: onDark)
            }

            Circle()
                .fill(medallionFill)
                .frame(width: size, height: size)
                .overlay(
                    Circle()
                        .strokeBorder(medallionBorder, lineWidth: 0.75)
                )
                .shadow(
                    color: Color.black.opacity(onDark ? 0.25 : 0.07),
                    radius: onDark ? 4 : 3,
                    y: 1
                )

            glyphContent
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: size, height: size)
    }

    @ViewBuilder
    private var glyphContent: some View {
        switch stage {
        case .awaitingTouch:
            if let session, let laContext = session.context {
                EmbeddedTouchIDGlyph(
                    laContext: laContext,
                    controlSize: controlSize,
                    onMount: { auth.embeddedHostDidMount(sessionID: session.id) },
                    onUnmount: { auth.embeddedHostDidUnmount(sessionID: session.id) }
                )
                .id(session.id)
                .frame(width: glyphDimension, height: glyphDimension)
            } else {
                Image(systemName: (session?.biometryType ?? .touchID) == .touchID ? "touchid" : "applewatch")
                    .font(.system(size: round(size * 0.50), weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(EchoPalette.record)
            }

        case .systemPrompt:
            Image(systemName: "lock.fill")
                .font(.system(size: round(size * 0.42), weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(onDark ? Color.white.opacity(0.78) : Color.secondary)
                .symbolEffect(.pulse, isActive: true)

        case .succeeded:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: round(size * 0.52), weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(EchoPalette.success)
                .symbolEffect(.bounce, value: stage)

        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: round(size * 0.52), weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(EchoPalette.warning)
        }
    }
}

// MARK: - Copy Resolver

enum DiscardAuthCopy {
    static func title(
        for stage: DiscardAuthStage,
        biometryType: LABiometryType,
        verb: String
    ) -> String {
        switch stage {
        case .awaitingTouch:
            let method = biometryType == .touchID ? "触控 ID" : "Apple Watch"
            return "使用\(method)\(verb)"
        case .systemPrompt:
            return "请在系统对话框中完成验证"
        case .succeeded:
            return "已验证"
        case .failed:
            return "未能验证身份"
        }
    }

    static func detail(for stage: DiscardAuthStage, awaitingDetail: String) -> String {
        switch stage {
        case .awaitingTouch:
            return awaitingDetail
        case .systemPrompt:
            return "可使用触控 ID、Apple Watch 或登录密码"
        case .succeeded:
            return "正在丢弃…"
        case .failed(let message):
            return message
        }
    }
}

// MARK: - Unified Discard Auth Prompt

enum DiscardAuthPromptLayout {
    case card
    case bar
}

struct DiscardAuthPrompt: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var auth: DiscardAuthService
    let surface: DiscardAuthSurface
    let layout: DiscardAuthPromptLayout
    var onDark: Bool = false
    let verb: String
    let awaitingDetail: String
    var showsRecordingDot: Bool = false
    var stageOverride: DiscardAuthStage? = nil

    @State private var shakes: CGFloat = 0

    private var activeSession: DiscardAuthSession? {
        auth.session(for: surface)
    }

    private var effectiveStage: DiscardAuthStage {
        stageOverride ?? activeSession?.stage ?? .awaitingTouch
    }

    private var biometryType: LABiometryType {
        activeSession?.biometryType ?? .touchID
    }

    private var titleText: String {
        DiscardAuthCopy.title(for: effectiveStage, biometryType: biometryType, verb: verb)
    }

    private var detailText: String {
        DiscardAuthCopy.detail(for: effectiveStage, awaitingDetail: awaitingDetail)
    }

    var body: some View {
        Group {
            switch layout {
            case .card:
                cardBody
            case .bar:
                barBody
            }
        }
        .modifier(EchoShakeEffect(animatableData: reduceMotion ? 0 : shakes))
        .animation(EchoMotion.resolve(EchoMotion.authMorph, reduceMotion: reduceMotion), value: effectiveStage)
        .onAppear {
            if effectiveStage == .awaitingTouch {
                AccessibilityNotification.Announcement(titleText).post()
            }
        }
        .onChange(of: effectiveStage) { _, newStage in
            switch newStage {
            case .awaitingTouch:
                AccessibilityNotification.Announcement(titleText).post()
            case .failed:
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 0.42)) {
                    shakes += 1
                }
            default:
                break
            }
        }
    }

    // MARK: - Card Layout (Popover & Notch Island)

    private var cardBody: some View {
        VStack(alignment: .leading, spacing: onDark ? 8 : 10) {
            HStack(alignment: .center, spacing: EchoSpace.m) {
                TouchIDGlyph(
                    session: activeSession,
                    stage: effectiveStage,
                    size: 44,
                    onDark: onDark,
                    auth: auth
                )

                VStack(alignment: .leading, spacing: 2) {
                    Text(titleText)
                        .font(EchoFont.title)
                        .foregroundStyle(onDark ? Color.white : Color.primary)
                        .lineLimit(1)

                    subtitleRow
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: EchoSpace.s) {
                if effectiveStage == .awaitingTouch {
                    Button("使用密码…") {
                        auth.usePasswordInstead()
                    }
                    .buttonStyle(
                        EchoButtonStyle(
                            kind: onDark ? .onDarkSubtle : .neutral,
                            size: onDark ? .island : .regular
                        )
                    )
                    .accessibilityLabel("改用登录密码验证")
                }

                Spacer(minLength: EchoSpace.xs)

                cardPrimaryActionButton
            }
        }
    }

    @ViewBuilder
    private var cardPrimaryActionButton: some View {
        let style = EchoButtonStyle(
            kind: onDark ? .onDark : .neutral,
            size: onDark ? .island : .regular
        )
        switch effectiveStage {
        case .awaitingTouch, .systemPrompt:
            Button("取消") {
                auth.cancel()
            }
            .buttonStyle(style)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("取消丢弃录音")

        case .succeeded:
            Color.clear
                .frame(width: 1, height: onDark ? 30 : 32)

        case .failed:
            Button("好") {
                auth.cancel()
            }
            .buttonStyle(style)
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel("关闭错误提示")
        }
    }

    // MARK: - Bar Layout (Save Naming Sheet Action Bar)

    private var barBody: some View {
        HStack(alignment: .center, spacing: EchoSpace.m) {
            TouchIDGlyph(
                session: activeSession,
                stage: effectiveStage,
                size: 38,
                onDark: false,
                auth: auth
            )

            VStack(alignment: .leading, spacing: 2) {
                Text(titleText)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(detailText)
                    .font(EchoFont.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: EchoSpace.s) {
                if effectiveStage == .awaitingTouch {
                    Button("使用密码…") {
                        auth.usePasswordInstead()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityLabel("改用登录密码验证")
                }

                switch effectiveStage {
                case .awaitingTouch, .systemPrompt:
                    Button("取消") {
                        auth.cancel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("取消丢弃录音")

                case .succeeded:
                    EmptyView()

                case .failed:
                    Button("好") {
                        auth.cancel()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel("关闭错误提示")
                }
            }
        }
    }

    // MARK: - Subtitle Row

    @ViewBuilder
    private var subtitleRow: some View {
        HStack(spacing: 5) {
            if showsRecordingDot && effectiveStage == .awaitingTouch {
                RecordingDot(size: 6)
            }
            Text(detailText)
                .font(EchoFont.callout)
                .monospacedDigit()
                .foregroundStyle(onDark ? Color.white.opacity(0.80) : Color.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
