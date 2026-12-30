#if DEBUG
import AppKit
import CoreImage
import Foundation
import SwiftUI

/// Debug-only visual QA harness driven by `ECHOVAULT_PREVIEW` and `ECHOVAULT_APPEARANCE`
/// environment variables so every surface can be captured cleanly in both Light and Dark modes.
@MainActor
enum UIPreviewHarness {
    private static var retainedSaveController: SaveNamingWindowController?
    private static var retainedCallController: CallDetectedHUDPanelController?
    private static var retainedPopoverWindow: NSWindow?

    @discardableResult
    static func launchIfRequested(
        appState: AppState,
        coordinator: RecordingCoordinator,
        levelHistory: LevelHistory,
        indicatorController: RecordingIndicatorPanelController,
        showPopover: @escaping () -> Void
    ) -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard let mode = env["ECHOVAULT_PREVIEW"], !mode.isEmpty else {
            return false
        }

        let isDark: Bool
        if let appearanceName = env["ECHOVAULT_APPEARANCE"]?.lowercased() {
            switch appearanceName {
            case "dark":
                NSApp.appearance = NSAppearance(named: .darkAqua)
                isDark = true
            case "light":
                NSApp.appearance = NSAppearance(named: .aqua)
                isDark = false
            default:
                isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
        } else {
            isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        }

        appState.isPreviewMode = true
        seedPreviewState(appState: appState, levelHistory: levelHistory)

        let snapshotPath = env["ECHOVAULT_SNAPSHOT_PATH"]
        let authStage = resolveAuthStage(env["ECHOVAULT_AUTH_STAGE"])

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            if let snapshotPath, !snapshotPath.isEmpty,
               (mode == "popover-idle" || mode == "popover-recording" || mode == "popover-auth") {
                if mode == "popover-recording" || mode == "popover-auth" {
                    appState.phase = .recording
                    appState.elapsedSeconds = 754
                } else {
                    appState.phase = .idle
                }
                if mode == "popover-auth" {
                    coordinator.discardAuth.showPreview(surface: .popover, stage: authStage)
                }
                capturePopoverWithSimulatedGlass(
                    appState: appState,
                    coordinator: coordinator,
                    levelHistory: levelHistory,
                    isDark: isDark,
                    to: snapshotPath
                )
                return
            }

            if let snapshotPath, !snapshotPath.isEmpty,
               let settingsPage = resolveSettingsPage(mode) {
                if settingsPage == .recording {
                    appState.privacyMode = true
                }
                captureSettingsSnapshot(
                    page: settingsPage,
                    isDark: isDark,
                    to: snapshotPath
                )
                return
            }

            present(
                mode: mode,
                authStage: authStage,
                appState: appState,
                coordinator: coordinator,
                levelHistory: levelHistory,
                indicatorController: indicatorController,
                showPopover: showPopover
            )

            if let snapshotPath, !snapshotPath.isEmpty {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.75) {
                    captureActiveWindow(mode: mode, to: snapshotPath)
                    if mode.hasPrefix("island") {
                        let report = NotchIslandController.shared.debugGeometryReport
                        try? report.write(
                            toFile: snapshotPath + ".geometry.txt",
                            atomically: true,
                            encoding: .utf8
                        )
                    }
                    NSApp.terminate(nil)
                }
            }
        }
        return true
    }

    private static func capturePopoverWithSimulatedGlass(
        appState: AppState,
        coordinator: RecordingCoordinator,
        levelHistory: LevelHistory,
        isDark: Bool,
        to path: String
    ) {
        let wrapped = PreviewGlassBackdrop(isDark: isDark) {
            MenuBarDropdownView(
                appState: appState,
                coordinator: coordinator,
                levelHistory: levelHistory,
                onOpenSettings: {}
            )
        }
        .environment(\.colorScheme, isDark ? .dark : .light)

        let hostView = NSHostingView(rootView: wrapped)
        hostView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        hostView.layoutSubtreeIfNeeded()
        let size = hostView.fittingSize
        let frame = NSRect(x: -5000, y: 200, width: ceil(size.width), height: ceil(size.height))

        let win = NSWindow(
            contentRect: frame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        win.backgroundColor = .clear
        win.isOpaque = false
        win.contentView = hostView
        win.orderFrontRegardless()
        retainedPopoverWindow = win

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.50) {
            captureView(hostView, to: path)
            NSApp.terminate(nil)
        }
    }

    private static func captureActiveWindow(mode: String, to path: String) {
        let targetWindow: NSWindow?
        if mode.hasPrefix("island") {
            targetWindow = NotchIslandController.shared.debugPanel
        } else {
            let candidates = NSApp.windows.filter { win in
                win.isVisible
                    && win.frame.width > 40
                    && win.frame.height > 20
                    && !String(describing: type(of: win)).contains("StatusBar")
            }
            targetWindow = candidates.sorted(by: { $0.level.rawValue > $1.level.rawValue }).first
        }

        guard let targetWindow, let contentView = targetWindow.contentView else {
            return
        }
        captureView(contentView, to: path)
    }

    private static func captureView(_ view: NSView, to path: String) {
        view.layoutSubtreeIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            return
        }
        view.cacheDisplay(in: bounds, to: rep)

        guard let pngData = rep.representation(using: .png, properties: [:]) else { return }
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? pngData.write(to: url)
    }

    private static func seedPreviewState(appState: AppState, levelHistory: LevelHistory) {
        appState.currentRoute = AudioRouteInfo(
            inputDeviceID: 1,
            outputDeviceID: 2,
            inputName: "MacBook Pro 麦克风",
            outputName: "AirPods Pro",
            inputKind: .builtInMic,
            outputKind: .bluetoothHeadset,
            inputSampleRate: 48_000,
            outputSampleRate: 48_000,
            inputChannelCount: 1,
            outputChannelCount: 2
        )

        let now = Date()
        let docs = URL.documentsDirectory
        appState.inboxRootPath = docs.appendingPathComponent("EchoVault Inbox", isDirectory: true).path
        appState.deliverToInbox = true
        appState.preprocessInboxAudio = true
        appState.quickSaveRootPath = docs.appendingPathComponent("QuickRecordings", isDirectory: true).path
        appState.recentTopics = ["季度产品复盘", "供应链对接评审", "需求访谈沟通", "日常沟通"]
        appState.recentCustomers = ["星河科技", "远景咨询", "晨曦制造"]
        appState.setPreviewRecentRecordings([
            RecentRecording(
                id: UUID(),
                path: docs.appendingPathComponent("MeetingAudioArchive/2026/2026-12/客户沟通/星河科技/20261203_1420_季度产品复盘.m4a").path,
                topic: "季度产品复盘",
                category: "客户沟通",
                customer: "星河科技",
                durationText: "32:10",
                date: now.addingTimeInterval(-3600)
            ),
            RecentRecording(
                id: UUID(),
                path: docs.appendingPathComponent("MeetingAudioArchive/2026/2026-12/项目评审/远景咨询/20261202_1630_供应链对接评审.m4a").path,
                topic: "供应链对接评审",
                category: "项目评审",
                customer: "远景咨询",
                durationText: "18:45",
                date: now.addingTimeInterval(-86400)
            ),
            RecentRecording(
                id: UUID(),
                path: docs.appendingPathComponent("MeetingAudioArchive/2026/2026-12/内部会议/20261201_1000_Q4产品路线对齐.m4a").path,
                topic: "Q4 产品路线对齐",
                category: "内部会议",
                customer: "",
                durationText: "45:20",
                date: now.addingTimeInterval(-86400 * 3)
            )
        ])

        let micPattern: [Float] = [
            0.12, 0.20, 0.45, 0.72, 0.60, 0.35, 0.18, 0.50, 0.82, 0.66, 0.42, 0.25,
            0.15, 0.30, 0.58, 0.76, 0.62, 0.48, 0.22, 0.38, 0.64, 0.85, 0.70, 0.40,
            0.28, 0.52, 0.78, 0.68, 0.44, 0.20, 0.36, 0.62, 0.88, 0.74, 0.55, 0.32,
            0.24, 0.48, 0.76, 0.64, 0.46, 0.30, 0.58, 0.82, 0.69, 0.52, 0.38, 0.60
        ]
        let sysPattern: [Float] = [
            0.08, 0.14, 0.22, 0.36, 0.55, 0.74, 0.80, 0.62, 0.40, 0.24, 0.18, 0.32,
            0.48, 0.68, 0.78, 0.56, 0.34, 0.20, 0.42, 0.64, 0.72, 0.58, 0.30, 0.16,
            0.26, 0.46, 0.62, 0.82, 0.70, 0.50, 0.28, 0.22, 0.38, 0.56, 0.74, 0.66,
            0.48, 0.30, 0.20, 0.44, 0.68, 0.78, 0.62, 0.42, 0.26, 0.34, 0.52, 0.44
        ]
        for i in 0..<min(micPattern.count, sysPattern.count) {
            levelHistory.push(mic: micPattern[i], system: sysPattern[i])
        }
    }

    private static func resolveSettingsPage(_ mode: String) -> SettingsPage? {
        switch mode {
        case "settings", "settings-general": return .general
        case "settings-recording": return .recording
        case "settings-alerts": return .alertsAndSounds
        case "settings-storage": return .storage
        case "settings-categories": return .categoriesAndCustomers
        case "settings-shortcuts": return .shortcuts
        case "settings-about": return .about
        default: return nil
        }
    }

    private static func captureSettingsSnapshot(
        page: SettingsPage,
        isDark: Bool,
        to path: String
    ) {
        guard let (appState, coordinator, hotKeyManager) = SettingsWindowController.shared.debugSnapshotParts() else {
            NSApp.terminate(nil)
            return
        }
        if page == .shortcuts {
            hotKeyManager.singleKeys.settings.holdEnabled = true
            hotKeyManager.singleKeys.settings.tripleEnabled = true
        }
        let width: CGFloat = 760
        let height: CGFloat
        switch page {
        case .recording: height = 770
        case .shortcuts: height = 620
        default: height = 540
        }
        let rootView = PreviewSettingsWindow(
            page: page,
            isDark: isDark,
            appState: appState,
            coordinator: coordinator,
            hotKeyManager: hotKeyManager
        )
        .frame(width: width, height: height)
        .environment(\.colorScheme, isDark ? .dark : .light)

        let hostView = NSHostingView(rootView: rootView)
        hostView.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        hostView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        hostView.layoutSubtreeIfNeeded()

        let win = PreviewKeyWindow(
            contentRect: NSRect(x: -5000, y: 200, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        win.appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        win.backgroundColor = .clear
        win.isOpaque = false
        win.contentView = hostView
        NSApp.activate(ignoringOtherApps: true)
        win.makeKeyAndOrderFront(nil)
        retainedPopoverWindow = win

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.55) {
            captureView(hostView, to: path)
            NSApp.terminate(nil)
        }
    }

    private static func resolveAuthStage(_ raw: String?) -> DiscardAuthStage {
        switch raw?.lowercased() {
        case "system":
            return .systemPrompt
        case "success":
            return .succeeded
        case "failed":
            return .failed("无法识别触控 ID，录音已保留")
        default:
            return .awaitingTouch
        }
    }

    private static func present(
        mode: String,
        authStage: DiscardAuthStage,
        appState: AppState,
        coordinator: RecordingCoordinator,
        levelHistory: LevelHistory,
        indicatorController: RecordingIndicatorPanelController,
        showPopover: @escaping () -> Void
    ) {
        let docs = URL.documentsDirectory
        let sampleResult = ArchiveResult(
            vaultFileURL: docs.appendingPathComponent("MeetingAudioArchive/2026/2026-12/客户沟通/星河科技/20261203_1420_季度产品复盘.m4a"),
            inboxFileURL: docs.appendingPathComponent("EchoVault Inbox/20261203_1420_季度产品复盘.m4a")
        )

        switch mode {
        case "popover-idle":
            appState.phase = .idle
            showPopover()

        case "popover-recording":
            appState.phase = .recording
            appState.elapsedSeconds = 754
            showPopover()

        case "popover-auth":
            appState.phase = .recording
            appState.elapsedSeconds = 754
            coordinator.discardAuth.showPreview(surface: .popover, stage: authStage)
            showPopover()

        case "save":
            let controller = SaveNamingWindowController(
                appState: appState,
                discardAuth: coordinator.discardAuth,
                recordingDate: Date(),
                durationFormatted: "12:34",
                defaultTopic: "飞书会议沟通",
                onConfirmSave: { _, _, _, _ in .success(sampleResult) },
                onAuthorizeDiscard: { .cancelled },
                onDiscard: { .success(()) },
                onDidFinishClose: {}
            )
            retainedSaveController = controller
            NSApp.activate(ignoringOtherApps: true)
            controller.show(freezeCountdownAt: 11.0)

        case "save-auth":
            let controller = SaveNamingWindowController(
                appState: appState,
                discardAuth: coordinator.discardAuth,
                recordingDate: Date(),
                durationFormatted: "12:34",
                defaultTopic: "飞书会议沟通",
                onConfirmSave: { _, _, _, _ in .success(sampleResult) },
                onAuthorizeDiscard: { .cancelled },
                onDiscard: { .success(()) },
                onDidFinishClose: {}
            )
            retainedSaveController = controller
            controller.show(freezeCountdownAt: 11.0)
            controller.debugShowDiscardAuthPreview(stage: authStage)

        case "success":
            ArchiveSuccessHUDController.shared.show(result: sampleResult, forceFallback: true)

        case "call":
            let controller = CallDetectedHUDPanelController(
                onStartRecording: { _ in },
                onIgnore: {}
            )
            retainedCallController = controller
            controller.show(detectedAppName: "飞书", forceFallback: true)

        case "pill":
            appState.phase = .recording
            appState.elapsedSeconds = 754
            indicatorController.show()

        case "island-compact":
            appState.phase = .recording
            appState.elapsedSeconds = 754
            NotchIslandController.shared.showForPreview(mode: .recording, phase: .compact)

        case "island-peek":
            appState.phase = .recording
            appState.elapsedSeconds = 754
            NotchIslandController.shared.showForPreview(mode: .recording, phase: .peek)

        case "island-expanded":
            appState.phase = .recording
            appState.elapsedSeconds = 754
            NotchIslandController.shared.showForPreview(mode: .recording, phase: .expanded)

        case "island-auth":
            appState.phase = .recording
            appState.elapsedSeconds = 754
            coordinator.discardAuth.showPreview(surface: .island, stage: authStage)
            NotchIslandController.shared.showForPreview(mode: .recording, phase: .expanded)

        case "island-discarded":
            NotchIslandController.shared.showForPreview(mode: .notice(symbol: "trash", text: "已丢弃"))

        case "island-call":
            NotchIslandController.shared.showForPreview(mode: .callPrompt(appName: "飞书"))

        case "island-success":
            let detail = ArchiveSuccessDetailFormatter.detail(for: sampleResult, vaultRoot: appState.vaultRootURL)
            NotchIslandController.shared.showForPreview(
                mode: .success(title: "已存储", detail: detail, url: sampleResult.vaultFileURL)
            )

        case "settings":
            SettingsWindowController.shared.show()

        case "onboarding":
            OnboardingWindowController.shared.show()

        default:
            break
        }
    }
}

// MARK: - Simulated Liquid Glass Backdrop for Offscreen Popover QA

private enum PreviewWallpaperCache {
    static let blurredWallpaper: NSImage? = {
        guard let screen = NSScreen.main ?? NSScreen.screens.first,
              let url = NSWorkspace.shared.desktopImageURL(for: screen),
              let ciInput = CIImage(contentsOf: url) else {
            return nil
        }
        let extent = ciInput.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        guard let blur = CIFilter(name: "CIGaussianBlur") else { return nil }
        blur.setValue(ciInput.clampedToExtent(), forKey: kCIInputImageKey)
        blur.setValue(40.0, forKey: kCIInputRadiusKey)
        guard let output = blur.outputImage?.cropped(to: extent) else { return nil }
        let context = CIContext()
        guard let cgImage = context.createCGImage(output, from: extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: extent.width, height: extent.height))
    }()
}

private final class PreviewKeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

private struct PreviewSettingsWindow: View {
    let page: SettingsPage
    let isDark: Bool
    @ObservedObject var appState: AppState
    @ObservedObject var coordinator: RecordingCoordinator
    let hotKeyManager: HotKeyManager

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        HStack(spacing: 0) {
            // Native-style macOS sidebar (solid surface for reliable offscreen capture)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Circle().fill(Color(red: 1.0, green: 0.37, blue: 0.34)).frame(width: 12, height: 12)
                    Circle().fill(Color(red: 1.0, green: 0.74, blue: 0.18)).frame(width: 12, height: 12)
                    Circle().fill(Color(red: 0.16, green: 0.79, blue: 0.25)).frame(width: 12, height: 12)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.top, 16)
                .padding(.bottom, 18)

                VStack(alignment: .leading, spacing: 3) {
                    ForEach(SettingsPage.allCases) { item in
                        let selected = item == page
                        HStack(spacing: 9) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 13.5, weight: .medium))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                .frame(width: 18)
                            Text(item.title)
                                .font(.system(size: 13, weight: selected ? .semibold : .regular))
                                .foregroundStyle(selected ? Color.primary : Color.primary.opacity(0.85))
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(selected
                                      ? (isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.07))
                                      : Color.clear)
                        )
                    }
                }
                .padding(.horizontal, 10)
                Spacer()
            }
            .frame(width: 196)
            .background(isDark ? Color(white: 0.14) : Color(white: 0.945))

            Rectangle()
                .fill(isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
                .frame(width: 1)

            // Right detail pane with unified title header + real Settings pane
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(page.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 20)
                .frame(height: 46)
                .background(isDark ? Color(white: 0.115) : Color(white: 0.975))

                Rectangle()
                    .fill(isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.07))
                    .frame(height: 1)

                SettingsRootView.debugDetailView(
                    for: page,
                    appState: appState,
                    coordinator: coordinator,
                    hotKeyManager: hotKeyManager
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(isDark ? Color(white: 0.115) : Color(white: 0.975))
        }
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.12), lineWidth: 1)
        )
    }
}

private struct PreviewGlassBackdrop<Content: View>: View {
    let isDark: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
        content()
            .background {
                ZStack {
                    if let wallpaper = PreviewWallpaperCache.blurredWallpaper {
                        Image(nsImage: wallpaper)
                            .resizable()
                            .scaledToFill()
                    } else {
                        LinearGradient(
                            colors: [
                                Color(nsColor: NSColor(srgbRed: 27.0 / 255.0, green: 42.0 / 255.0, blue: 68.0 / 255.0, alpha: 1.0)),
                                Color(nsColor: NSColor(srgbRed: 14.0 / 255.0, green: 22.0 / 255.0, blue: 38.0 / 255.0, alpha: 1.0))
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    }
                    Rectangle()
                        .fill(isDark ? Color.black.opacity(0.38) : Color.white.opacity(0.42))
                }
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(Color.white.opacity(isDark ? 0.14 : 0.35), lineWidth: 0.75)
            )
    }
}
#endif
