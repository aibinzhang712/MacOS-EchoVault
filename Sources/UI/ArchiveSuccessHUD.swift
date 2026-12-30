import AppKit
import SwiftUI

/// Routes post-archive confirmation either to the Notch Island or to a compact status-bar-anchored HUD.
@MainActor
final class ArchiveSuccessHUDController {
    static let shared = ArchiveSuccessHUDController()

    private var panel: NSPanel?
    private var dismissWorkItem: DispatchWorkItem?

    private init() {}

    func show(result: ArchiveResult, forceFallback: Bool = false) {
        let vaultRoot = NotchIslandController.shared.vaultRootURL
        let detail = ArchiveSuccessDetailFormatter.detail(for: result, vaultRoot: vaultRoot)
        show(title: "已存储", detail: detail, fileURL: result.vaultFileURL, forceFallback: forceFallback)
    }

    func show(title: String = "已存储", detail: String, fileURL: URL, forceFallback: Bool = false) {
        if NotchIslandController.shared.isPrivacyModeActive {
            return
        }
        if !forceFallback && NotchIslandController.shared.prefersIsland {
            NotchIslandController.shared.presentSuccess(title: title, detail: detail, fileURL: fileURL)
            return
        }

        dismissImmediately()

        let hudView = ArchiveSuccessFallbackView(title: title, detail: detail, fileURL: fileURL) { [weak self] in
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
            self?.dismissImmediately()
        }

        let hostView = FloatingCardHostView(rootView: hudView)
        hostView.layoutSubtreeIfNeeded()
        let fitting = hostView.fittingSize
        let size = NSSize(
            width: max(180, ceil(fitting.width)),
            height: 40
        )

        let screenFrame = NSScreen.main?.visibleFrame
            ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let targetOrigin: NSPoint
        if let anchor = StatusItemAnchor.shared.screenRect() {
            let clampedX = min(
                max(screenFrame.minX + 12, anchor.midX - size.width / 2.0),
                screenFrame.maxX - size.width - 12
            )
            targetOrigin = NSPoint(x: clampedX, y: anchor.minY - 8 - size.height)
        } else {
            targetOrigin = NSPoint(
                x: screenFrame.midX - size.width / 2.0,
                y: screenFrame.maxY - size.height - 12
            )
        }

        let targetFrame = NSRect(origin: targetOrigin, size: size)
        let startFrame = NSRect(
            origin: NSPoint(x: targetOrigin.x, y: targetOrigin.y + 6),
            size: size
        )

        let newPanel = NSPanel(
            contentRect: startFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        newPanel.level = .floating
        newPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        newPanel.isFloatingPanel = true
        newPanel.becomesKeyOnlyIfNeeded = true
        newPanel.hidesOnDeactivate = false
        newPanel.backgroundColor = .clear
        newPanel.isOpaque = false
        newPanel.hasShadow = true
        newPanel.contentView = hostView
        newPanel.invalidateShadow()
        newPanel.alphaValue = 0

        // CRITICAL: Never steal focus back after saving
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
            return
        }
        #endif

        let work = DispatchWorkItem { [weak self] in
            self?.fadeOutAndDismiss()
        }
        self.dismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func fadeOutAndDismiss() {
        guard let activePanel = panel else { return }
        let endFrame = NSRect(
            origin: NSPoint(x: activePanel.frame.origin.x, y: activePanel.frame.origin.y + 6),
            size: activePanel.frame.size
        )
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = EchoMotion.dismissDuration
            ctx.timingFunction = CAMediaTimingFunction(name: .easeIn)
            activePanel.animator().setFrame(endFrame, display: true)
            activePanel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.panel === activePanel else { return }
                self.dismissImmediately()
            }
        })
    }

    func dismissImmediately() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
        if let activePanel = panel {
            activePanel.orderOut(nil)
            self.panel = nil
        }
    }
}

private struct ArchiveSuccessFallbackView: View {
    let title: String
    let detail: String
    let fileURL: URL
    let onRevealInFinder: () -> Void

    var body: some View {
        HStack(spacing: EchoSpace.s) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 15))
                .foregroundStyle(EchoPalette.success)
                .symbolEffect(.bounce, value: fileURL)

            Text(title)
                .font(EchoFont.headline)
                .foregroundStyle(.primary)

            Text(detail)
                .font(EchoFont.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)
        }
        .padding(.horizontal, EchoSpace.m)
        .frame(height: 40)
        .fixedSize()
        .echoFloatingSurface(cornerRadius: 20)
        .contentShape(Capsule())
        .onTapGesture(perform: onRevealInFinder)
        .echoPointingCursor()
        .help("点击在访达中定位录音文件")
    }
}
