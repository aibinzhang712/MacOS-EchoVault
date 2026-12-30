import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Interactive global shortcut recorder modeled after sindresorhus/KeyboardShortcuts.
struct HotKeyRecorderView: View {
    @ObservedObject var appState: AppState
    let hotKeyManager: HotKeyManager

    @State private var isRecording = false
    @State private var errorMessage: String?
    @State private var monitor: Any?

    var body: some View {
        VStack(alignment: .trailing, spacing: EchoSpace.xs) {
            HStack(spacing: EchoSpace.s) {
                Button {
                    if isRecording {
                        stopListening()
                    } else {
                        startListening()
                    }
                } label: {
                    Text(isRecording ? "请按下新的快捷键…" : appState.hotKeyDisplay)
                        .font(isRecording ? EchoFont.callout : EchoFont.headline)
                        .monospacedDigit()
                        .foregroundStyle(isRecording ? Color.accentColor : .primary)
                        .frame(minWidth: 112)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .accessibilityLabel(isRecording ? "正在录制快捷键，按 Esc 取消" : "当前快捷键 \(appState.hotKeyDisplay)，点击修改")

                if appState.hotKeyDisplay != HotKeyManager.defaultDisplay {
                    Button("恢复默认") {
                        stopListening()
                        errorMessage = nil
                        if hotKeyManager.resetToDefault() {
                            appState.hotKeyDisplay = HotKeyManager.defaultDisplay
                        } else {
                            errorMessage = "默认快捷键已被占用"
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(EchoFont.caption)
                    .foregroundStyle(EchoPalette.record)
            }
            if let failure = appState.hotKeyError, !isRecording {
                Text(failure)
                    .font(EchoFont.callout)
                    .foregroundStyle(EchoPalette.warning)
                    .fixedSize(horizontal: false, vertical: true)
                Button("重试注册") {
                    errorMessage = nil
                    hotKeyManager.retryRegistration()
                }
                .controlSize(.small)
            }
        }
        .onDisappear {
            stopListening()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            if isRecording { stopListening() }
        }
        .onChange(of: appState.isStartingRecording) { _, starting in
            if starting && isRecording { stopListening() }
        }
    }

    private func startListening() {
        stopListening()
        errorMessage = nil
        isRecording = true
        hotKeyManager.setEditingShortcut(true)

        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Esc cancels recording
            if event.keyCode == UInt16(kVK_Escape) {
                stopListening()
                return nil
            }

            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            let hasPrimaryModifier = flags.contains(.command) || flags.contains(.option) || flags.contains(.control)
            guard hasPrimaryModifier else {
                errorMessage = "请至少包含 ⌘、⌥ 或 ⌃ 修饰键"
                return nil
            }

            guard let keyLabel = Self.keyDisplayString(for: event), !keyLabel.isEmpty else {
                return nil
            }

            let carbonModifiers = Self.carbonModifierFlags(from: flags)
            let display = Self.modifierSymbolString(from: flags) + keyLabel

            let ok = hotKeyManager.update(keyCode: UInt32(event.keyCode), modifiers: carbonModifiers)
            stopListening()
            if ok {
                appState.hotKeyDisplay = display
                errorMessage = nil
            } else {
                errorMessage = "该快捷键已被占用"
            }
            return nil
        }
    }

    private func stopListening() {
        isRecording = false
        hotKeyManager.setEditingShortcut(false)
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private static func carbonModifierFlags(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var carbon: UInt32 = 0
        if flags.contains(.command) { carbon |= UInt32(cmdKey) }
        if flags.contains(.option) { carbon |= UInt32(optionKey) }
        if flags.contains(.control) { carbon |= UInt32(controlKey) }
        if flags.contains(.shift) { carbon |= UInt32(shiftKey) }
        return carbon
    }

    private static func modifierSymbolString(from flags: NSEvent.ModifierFlags) -> String {
        var result = ""
        if flags.contains(.control) { result += "⌃" }
        if flags.contains(.option) { result += "⌥" }
        if flags.contains(.shift) { result += "⇧" }
        if flags.contains(.command) { result += "⌘" }
        return result
    }

    private static func keyDisplayString(for event: NSEvent) -> String? {
        switch Int(event.keyCode) {
        case kVK_Space: return "Space"
        case kVK_Return: return "↵"
        case kVK_Tab: return "⇥"
        case kVK_Delete: return "⌫"
        case kVK_F1: return "F1"
        case kVK_F2: return "F2"
        case kVK_F3: return "F3"
        case kVK_F4: return "F4"
        case kVK_F5: return "F5"
        case kVK_F6: return "F6"
        case kVK_F7: return "F7"
        case kVK_F8: return "F8"
        case kVK_F9: return "F9"
        case kVK_F10: return "F10"
        case kVK_F11: return "F11"
        case kVK_F12: return "F12"
        default:
            guard let chars = event.charactersIgnoringModifiers?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !chars.isEmpty else {
                return nil
            }
            return chars.uppercased()
        }
    }
}
