import AppKit
import SwiftUI

enum CallTitleFormatter {
    static func title(for appName: String?) -> String {
        guard let app = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty else {
            return "检测到语音通话"
        }
        if app.contains("通话") || app.contains("会议") {
            return app
        }
        let endsWithLatin = app.unicodeScalars.last.map { $0.isASCII && CharacterSet.alphanumerics.contains($0) } ?? false
        return endsWithLatin ? "\(app) 通话中" : "\(app)通话中"
    }
}

/// Routes call-detected notifications either to the Notch Island or to a macOS 27 native-styled
/// top-right floating banner with a 25-second progress hairline.
@MainActor
final class CallDetectedHUDPanelController {
    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?
    private var progressTimer: Timer?
    private var bannerModel: CallBannerModel?

    private let onStartRecording: (String?) -> Void
    private let onIgnore: () -> Void

    private static let bannerWidth: CGFloat = 360

    init(
        onStartRecording: @escaping (String?) -> Void,
        onIgnore: @escaping () -> Void
    ) {
        self.onStartRecording = onStartRecording
        self.onIgnore = onIgnore
    }

    func show(detectedAppName: String?, forceFallback: Bool = false) {
        dismiss()

        if !forceFallback && NotchIslandController.shared.prefersIsland {
            NotchIslandController.shared.presentCallPrompt(
                appName: detectedAppName,
                onStart: { [weak self] in
                    self?.onStartRecording(detectedAppName)
                },
                onIgnore: { [weak self] in
                    self?.onIgnore()
                }
            )
            return
        }

        let model = CallBannerModel()
        self.bannerModel = model

        let hudView = CallDetectedFallbackBannerView(
            model: model,
            detectedAppName: detectedAppName,
            width: Self.bannerWidth,
            onStart: { [weak self] in
                self?.dismiss()
                self?.onStartRecording(detectedAppName)
            },
            onIgnore: { [weak self] in
                self?.dismiss()
                self?.onIgnore()
            }
        )

        let hostView = FloatingCardHostView(rootView: hudView)
        hostView.layoutSubtreeIfNeeded()
        let fitting = hostView.fittingSize
        let size = NSSize(
            width: Self.bannerWidth,
            height: max(64, ceil(fitting.height))
        )

        let screenFrame = NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let targetOrigin = NSPoint(
            x: screenFrame.maxX - size.width - 16,
            y: screenFrame.maxY - size.height - 12
        )
        let targetFrame = NSRect(origin: targetOrigin, size: size)
        let startFrame = NSRect(
            origin: NSPoint(x: targetOrigin.x + 16, y: targetOrigin.y + 4),
            size: size
        )

        let newPanel = NSPanel(
            contentRect: startFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .screenSaver
        newPanel.collectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle,
            .fullScreenDisallowsTiling
        ]
        newPanel.isFloatingPanel = true
        newPanel.becomesKeyOnlyIfNeeded = true
        newPanel.hidesOnDeactivate = false
        newPanel.isMovableByWindowBackground = true
        newPanel.backgroundColor = .clear
        newPanel.isOpaque = false
        newPanel.hasShadow = true

        newPanel.contentView = hostView
        newPanel.setFrame(startFrame, display: false)
        newPanel.invalidateShadow()
        newPanel.alphaValue = 0

        // CRITICAL: orderFrontRegardless without NSApp.activate so user typing focus is never stolen
        newPanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = EchoMotion.presentDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            newPanel.animator().setFrame(targetFrame, display: true)
            newPanel.animator().alphaValue = 1.0
        }

        self.panel = newPanel

        #if DEBUG
        if forceFallback {
            model.progress = 0.72
            return
        }
        #endif

        let totalDuration: TimeInterval = 25.0
        let startedAt = ProcessInfo.processInfo.systemUptime
        let pTimer = Timer(timeInterval: 0.05, repeats: true) { [weak model] _ in
            Task { @MainActor [weak model] in
                guard let model else { return }
                let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
                model.progress = max(0, 1.0 - elapsed / totalDuration)
            }
        }
        RunLoop.main.add(pTimer, forMode: .common)
        self.progressTimer = pTimer

        let work = DispatchWorkItem { [weak self] in
            self?.fadeOutAndIgnoreCurrentSession()
        }
        self.dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + totalDuration, execute: work)
    }

    func dismiss() {
        NotchIslandController.shared.dismissCallPrompt()
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        progressTimer?.invalidate()
        progressTimer = nil
        bannerModel = nil
        if let panel {
            panel.orderOut(nil)
            self.panel = nil
        }
    }

    private func fadeOutAndIgnoreCurrentSession() {
        guard let panel else { return }
        onIgnore()
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = EchoMotion.dismissDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self, self.panel === panel else { return }
                self.dismiss()
            }
        })
    }
}

@MainActor
private final class CallBannerModel: ObservableObject {
    @Published var progress: Double = 1.0
}

private struct CallDetectedFallbackBannerView: View {
    @ObservedObject var model: CallBannerModel
    let detectedAppName: String?
    let width: CGFloat
    let onStart: () -> Void
    let onIgnore: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: EchoSpace.m) {
                Image(nsImage: hostAppIcon)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 32, height: 32)

                VStack(alignment: .leading, spacing: 2) {
                    Text(headerTitle)
                        .font(EchoFont.headline)
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text("要录下这次通话吗？")
                        .font(EchoFont.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .layoutPriority(1)

                Spacer(minLength: EchoSpace.xs)

                HStack(spacing: 7) {
                    Button("忽略", action: onIgnore)
                        .buttonStyle(EchoButtonStyle(kind: .plain, size: .small))

                    Button(action: onStart) {
                        HStack(spacing: 5) {
                            RecordGlyph(shape: .dot, size: 7)
                            Text("录音")
                        }
                    }
                    .buttonStyle(EchoButtonStyle(kind: .neutral, size: .small))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, EchoSpace.m)

            // 25s auto-dismiss progress hairline
            ZStack(alignment: .leading) {
                Rectangle()
                    .fill(Color.primary.opacity(0.06))
                    .frame(height: 2)
                Rectangle()
                    .fill(Color.primary.opacity(0.18))
                    .frame(width: width * model.progress, height: 2)
                    .animation(.linear(duration: 0.05), value: model.progress)
            }
            .frame(width: width, height: 2)
        }
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .echoFloatingSurface(cornerRadius: 18)
    }

    private var hostAppIcon: NSImage {
        if let detectedAppName,
           let icon = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == detectedAppName })?.icon {
            return icon
        }
        return NSApp.applicationIconImage
    }

    private var headerTitle: String {
        CallTitleFormatter.title(for: detectedAppName)
    }
}
