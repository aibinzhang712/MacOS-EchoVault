import SwiftUI

struct SingleKeySettingsSection: View {
    @ObservedObject var monitor: SingleKeyMonitor
    @ObservedObject var appState: AppState

    var body: some View {
        Section {
            triggerRow("长按", enabled: $monitor.settings.holdEnabled, key: $monitor.settings.holdKey)
            durationRow("长按时长", tenths: $monitor.settings.holdTenths, range: SingleKeySettings.holdRange)
            triggerRow("三击", enabled: $monitor.settings.tripleEnabled, key: $monitor.settings.tripleKey)
            durationRow("两击最大间隔", tenths: $monitor.settings.gapTenths, range: SingleKeySettings.gapRange)
            permissionRow
            if monitor.isTesting, monitor.status != .active {
                LabeledContent("测试暂停，录音快捷键仍停用") {
                    Button("结束测试") { monitor.endTest() }
                }
            }
        } header: {
            Text("单键开始录音")
        } footer: {
            VStack(alignment: .leading, spacing: EchoSpace.xs) {
                Text("两种方式可同时启用，仅在空闲时开始录音。按键仍会传给当前应用，建议选用右侧修饰键。")
                if monitor.status == .needsPermission || monitor.status == .unavailable {
                    Text("在“系统设置 → 隐私与安全性 → 输入监控”中允许 EchoVault。授权后如未生效，请重新打开应用。")
                } else if !monitor.settings.isEnabled {
                    Text("启用单键需要“输入监控”权限。EchoVault 仅判断按键动作，不保存输入内容。")
                }
            }
        }
        .onAppear { monitor.refresh() }
        .onDisappear { if monitor.isTesting { monitor.endTest() } }
    }

    private func triggerRow(_ name: String, enabled: Binding<Bool>, key: Binding<Int>) -> some View {
        LabeledContent(name) {
            HStack(spacing: EchoSpace.m) {
                Menu {
                    items(SingleKey.modifiers, selection: key)
                    Divider()
                    Menu("常用与方向键") { items(SingleKey.common, selection: key) }
                    Menu("字母") { items(SingleKey.letters, selection: key) }
                    Menu("数字与符号") { items(SingleKey.digitsAndPunctuation, selection: key) }
                    Menu("功能键") { items(SingleKey.functionKeys, selection: key) }
                } label: {
                    Text(SingleKey.all.first { $0.id == key.wrappedValue }?.title ?? "选择按键")
                }
                .frame(width: 158, alignment: .trailing)
                .accessibilityLabel("\(name)按键")
                Toggle("启用\(name)", isOn: enabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
            }
        }
    }

    private func items(_ keys: [SingleKey], selection: Binding<Int>) -> some View {
        ForEach(keys) { key in
            Button {
                selection.wrappedValue = key.id
            } label: {
                if key.id == selection.wrappedValue {
                    Label(key.title, systemImage: "checkmark")
                } else {
                    Text(key.title)
                }
            }
        }
    }

    private func durationRow(_ name: String, tenths: Binding<Int>, range: ClosedRange<Int>) -> some View {
        LabeledContent(name) {
            HStack(spacing: EchoSpace.s) {
                Slider(
                    value: Binding(get: { Double(tenths.wrappedValue) }, set: { tenths.wrappedValue = Int($0.rounded()) }),
                    in: Double(range.lowerBound)...Double(range.upperBound)
                )
                .frame(maxWidth: 150)
                .accessibilityLabel(name)
                .accessibilityValue("\(Double(tenths.wrappedValue) / 10, specifier: "%.1f") 秒")
                Text("\(Double(tenths.wrappedValue) / 10, specifier: "%.1f") 秒")
                    .monospacedDigit()
                    .frame(width: 54, alignment: .trailing)
                Stepper(name, value: tenths, in: range)
                    .labelsHidden()
                    .accessibilityValue("\(Double(tenths.wrappedValue) / 10, specifier: "%.1f") 秒")
            }
        }
    }

    @ViewBuilder
    private var permissionRow: some View {
        switch monitor.status {
        case .off:
            EmptyView()
        case .needsPermission:
            LabeledContent("单键尚未生效") {
                Button("授权输入监控…") { monitor.requestPermission() }
            }
        case .unavailable:
            LabeledContent("单键监听暂不可用") {
                Button("重新检测") { monitor.refresh() }
            }
        case .active:
            HStack {
                Label(monitor.isTesting ? "测试中，不录音" : "按键监听已开启",
                      systemImage: monitor.isTesting ? "keyboard" : "checkmark.circle.fill")
                    .foregroundStyle(monitor.isTesting ? Color.accentColor : EchoPalette.success)
                    .font(EchoFont.callout)
                Spacer()
                Button(monitor.isTesting ? "结束测试" : "测试按键") {
                    if monitor.isTesting { monitor.endTest() } else { monitor.beginTest() }
                }
                .disabled(!monitor.isTesting && (monitor.isEditingShortcut || appState.isStartingRecording || appState.phase.isRecording || appState.isFinishingRecording))
            }
            if let message = monitor.testMessage {
                Text(message).font(EchoFont.callout).fixedSize(horizontal: false, vertical: true)
            } else if appState.hasPendingArchiveWindow || appState.isFinishingRecording {
                Text("请先完成上一段录音的存储。").font(EchoFont.callout).foregroundStyle(.secondary)
            } else if appState.hasPermissionIssue {
                Text("录音权限未就绪，请在菜单栏面板中检查授权。").font(EchoFont.callout).foregroundStyle(.secondary)
            } else if appState.privacyMode {
                Text("隐私模式已开启，开始录音时仅菜单栏图标变色。").font(EchoFont.callout).foregroundStyle(.secondary)
            }
        }
    }
}
