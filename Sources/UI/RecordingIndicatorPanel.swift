import AppKit
import SwiftUI

/// Fallback compact, borderless, draggable floating recording pill for non-notch screens
/// or when user selects "悬浮胶囊" in Settings.
@MainActor
final class RecordingIndicatorPanelController {
    private var panel: NSPanel?
    private let appState: AppState
    private let onStop: () -> Void
    private var isShown = false
    private var spaceObserver: NSObjectProtocol?

    private static let panelSize = NSSize(width: 132, height: 34)
    private static let autosaveName = "EchoVaultRecordingIndicator.v2"

    init(appState: AppState, onStop: @escaping () -> Void) {
        self.appState = appState
        self.onStop = onStop
        self.spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isShown else { return }
                self.panel?.orderFrontRegardless()
            }
        }
    }

    func show() {
        guard !isShown else { return }
        isShown = true

        if let existingPanel = panel {
            existingPanel.alphaValue = 0
            existingPanel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = EchoMotion.presentDuration
                ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
                existingPanel.animator().alphaValue = 1.0
            }
            return
        }

        let contentView = RecordingIndicatorView(appState: appState, onStop: onStop)
        let hostView = FloatingCardHostView(rootView: contentView)

        let newPanel = NSPanel(
            contentRect: NSRect(origin: .zero, size: Self.panelSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .screenSaver
        newPanel.collectionBehavior = [
            .canJoinAllSpaces,
            .canJoinAllApplications,
            .fullScreenAuxiliary,
            .stationary,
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

        let restored = !appState.isDiagnosticSession && newPanel.setFrameUsingName(Self.autosaveName)
        if !appState.isDiagnosticSession { newPanel.setFrameAutosaveName(Self.autosaveName) }
        let intersectsAnyScreen = NSScreen.screens.contains { $0.visibleFrame.intersects(newPanel.frame) }

        if restored && intersectsAnyScreen {
            newPanel.setFrame(NSRect(origin: newPanel.frame.origin, size: Self.panelSize), display: false)
        } else {
            positionTopCenterDefault(newPanel)
        }

        newPanel.invalidateShadow()
        newPanel.alphaValue = 0

        // CRITICAL: Never call NSApp.activate or makeKey so typing focus is never stolen
        newPanel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = EchoMotion.presentDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            newPanel.animator().alphaValue = 1.0
        }

        self.panel = newPanel
    }

    func hide() {
        guard isShown else { return }
        isShown = false
        guard let activePanel = panel else { return }

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = EchoMotion.dismissDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            activePanel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, !self.isShown else { return }
                activePanel.orderOut(nil)
            }
        })
    }

    private func positionTopCenterDefault(_ targetPanel: NSPanel) {
        let screenFrame = NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let origin = NSPoint(
            x: screenFrame.midX - Self.panelSize.width / 2.0,
            y: screenFrame.maxY - Self.panelSize.height - 8
        )
        targetPanel.setFrame(NSRect(origin: origin, size: Self.panelSize), display: false)
    }
}

private struct RecordingIndicatorView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var appState: AppState
    let onStop: () -> Void
    @State private var isStopHovered = false

    var body: some View {
        HStack(spacing: 6) {
            RecordingDot(size: 7)

            Text(appState.formattedElapsedTime)
                .font(.system(size: 12, weight: .medium))
                .monospacedDigit()
                .foregroundStyle(.primary)
                .contentTransition(.identity)

            if let warning = appState.recordingWarning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 11))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(EchoPalette.warning)
                    .help(warning)
                    .accessibilityLabel(warning)
            }

            Spacer(minLength: 2)

            Button(action: onStop) {
                ZStack {
                    Circle()
                        .fill(isStopHovered ? AnyShapeStyle(.fill.secondary) : AnyShapeStyle(.fill.tertiary))
                        .frame(width: 22, height: 22)
                    RecordGlyph(shape: .square, size: 8)
                }
                .scaleEffect(isStopHovered ? 1.04 : 1.0)
                .animation(EchoMotion.resolve(EchoMotion.tap, reduceMotion: reduceMotion), value: isStopHovered)
            }
            .buttonStyle(.plain)
            .onHover { isStopHovered = $0 }
            .accessibilityLabel("结束并存储")
            .help(appState.hotKeyError == nil ? "结束并存储录音 (\(appState.hotKeyDisplay))" : "结束并存储录音")
        }
        .padding(.horizontal, 10)
        .frame(width: 132, height: 34)
        .echoFloatingSurface(cornerRadius: 17)
        .contextMenu {
            Button("结束并存储") {
                onStop()
            }
            Button("隐藏指示器") {
                appState.indicatorStyle = .off
            }
        }
        .help("拖动可移动 · 右键可隐藏")
    }
}
