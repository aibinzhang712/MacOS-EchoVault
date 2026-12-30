import AppKit
import SwiftUI

@MainActor
final class PendingRecordingsPanel {
    private let window: NSWindow

    init(coordinator: RecordingCoordinator) {
        let view = PendingRecordingsView(coordinator: coordinator, state: coordinator.appState)
        let window = NSWindow(contentViewController: NSHostingController(rootView: view))
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.title = "录音待处理"
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 650, height: 490))
        window.center()
        self.window = window
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
}

private struct PendingRecordingsView: View {
    @ObservedObject var coordinator: RecordingCoordinator
    @ObservedObject var state: AppState
    @State private var cancelling: UUID?
    private var files: [URL] { coordinator.recoveryIssues.keys.sorted { $0.path < $1.path } }
    private var jobs: [DeliveryJob] { coordinator.deliveryJobs.values.sorted { $0.vault.path < $1.vault.path } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("待处理 (\(coordinator.pendingItemCount))").font(.title2.bold())
                Spacer()
                if coordinator.recoveryInProgress { ProgressView().controlSize(.small) }
                Button("重新查找录音") { coordinator.retryRecovery() }
                    .disabled(coordinator.recoveryInProgress)
            }.padding(18)
            Divider()
            if coordinator.pendingItemCount == 0 {
                ContentUnavailableView(coordinator.recoveryInProgress ? "正在查找可恢复录音" : "暂无待处理录音",
                                       systemImage: "waveform")
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if state.hasPendingArchiveWindow {
                            HStack {
                                Label("刚结束的录音待保存", systemImage: "waveform")
                                Spacer()
                                Button("继续命名") { coordinator.bringPendingSaveWindowToFront() }
                            }
                            Divider()
                        }
                        ForEach(files, id: \.self) { file in
                            VStack(alignment: .leading, spacing: 8) {
                                Label(file.lastPathComponent, systemImage: "exclamationmark.triangle")
                                    .font(.headline).textSelection(.enabled)
                                Text(coordinator.recoveryIssues[file] ?? "").foregroundStyle(.secondary)
                                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                                HStack {
                                    Button("查看原件") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                                    if coordinator.canRelocate(file) {
                                        Button("另选目录保存…") { coordinator.relocateRecording(file) }
                                            .disabled(coordinator.recoveryInProgress)
                                    }
                                }
                            }
                            Divider()
                        }
                        ForEach(jobs) { job in
                            deliveryRow(job)
                            Divider()
                        }
                    }.padding(18)
                }
            }
            Divider()
            HStack {
                Text("原始 AAC 和备用尾段 CAF 如有保留，可在恢复目录中找到。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("打开恢复目录") {
                    let root = coordinator.archiver.recoveryRoot
                    if !NSWorkspace.shared.open(root) {
                        NSWorkspace.shared.activateFileViewerSelecting([root.deletingLastPathComponent()])
                    }
                }
            }.padding(16)
        }
        .frame(minWidth: 540, minHeight: 340)
        .confirmationDialog("取消这次投递？本机存档会保留。", isPresented: Binding(
            get: { cancelling != nil }, set: { if !$0 { cancelling = nil } }
        ), titleVisibility: .visible, presenting: cancelling) { id in
            Button("取消投递", role: .destructive) { coordinator.cancelDelivery(id) }
            Button("返回", role: .cancel) { }
        }
    }

    private func deliveryRow(_ job: DeliveryJob) -> some View {
        let busy = coordinator.deliveriesInFlight.contains(job.id)
        return VStack(alignment: .leading, spacing: 8) {
            Label(job.vault.lastPathComponent, systemImage: "tray.and.arrow.down").font(.headline)
            Text("投递到  \(job.inbox.path)").foregroundStyle(.secondary).textSelection(.enabled)
            Text(busy ? "正在处理…" : job.failure ?? "请确认已开启投递，目录和处理设置与原任务一致。")
                .foregroundStyle(.secondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("查看存档") { NSWorkspace.shared.activateFileViewerSelecting([job.vault]) }
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("取消投递") { cancelling = job.id }.disabled(busy)
                Button("重试投递") { coordinator.retryDelivery(job.id) }.disabled(busy)
            }
        }
    }
}
