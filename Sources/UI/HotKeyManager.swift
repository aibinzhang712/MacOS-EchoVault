import Carbon.HIToolbox
import Foundation
import OSLog

/// Registers a customizable global shortcut (default `Option + R`) via Carbon `RegisterEventHotKey`
/// without requiring macOS Accessibility permissions.
final class HotKeyManager {
    static let defaultKeyCode: UInt32 = UInt32(kVK_ANSI_R)
    static let defaultModifiers: UInt32 = UInt32(optionKey)
    static let defaultDisplay: String = "⌥R"

    private enum Keys {
        static let keyCode = "echovault.hotkey.keyCode"
        static let modifiers = "echovault.hotkey.modifiers"
    }

    private let logger = Logger(subsystem: "com.aibinzhang.EchoVault", category: "HotKeyManager")
    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let onToggleRecording: @MainActor () -> Void
    private let onRegistrationError: @MainActor (String?) -> Void
    private let isPreview: Bool
    let singleKeys: SingleKeyMonitor

    #if ECHOVAULT_UI_TEST
    @MainActor static var testRegistration: ((UInt32, UInt32) -> Bool)?
    #endif
    @MainActor private var registrationEnabled: Bool {
        #if ECHOVAULT_UI_TEST
        return Self.testRegistration != nil
        #else
        return !isPreview
        #endif
    }

    private(set) var currentKeyCode: UInt32
    private(set) var currentModifiers: UInt32

    @MainActor
    init(
        isPreview: Bool = false,
        onRegistrationError: @escaping @MainActor (String?) -> Void = { _ in },
        onToggleRecording: @escaping @MainActor () -> Void,
        onStartRecording: @escaping @MainActor () -> Void
    ) {
        self.onToggleRecording = onToggleRecording
        self.onRegistrationError = onRegistrationError
        self.isPreview = isPreview
        self.singleKeys = SingleKeyMonitor(isPreview: isPreview, onStart: onStartRecording)

        if !isPreview, let code = UserDefaults.standard.object(forKey: Keys.keyCode) as? Int,
           let mods = UserDefaults.standard.object(forKey: Keys.modifiers) as? Int,
           (0...127).contains(code), let value = UInt32(exactly: mods),
           (value & UInt32(optionKey | cmdKey | controlKey)) != 0 {
            self.currentKeyCode = UInt32(code)
            self.currentModifiers = value
        } else {
            self.currentKeyCode = Self.defaultKeyCode
            self.currentModifiers = Self.defaultModifiers
        }

        retryRegistration()
    }

    deinit {
        unregisterAll()
    }

    @MainActor
    func retryRegistration() {
        guard registrationEnabled, !singleKeys.isEditingShortcut, hotKeyRef == nil else { return }
        _ = registerHotKey(keyCode: currentKeyCode, modifiers: currentModifiers)
    }

    @MainActor
    func setEditingShortcut(_ editing: Bool) {
        guard registrationEnabled, singleKeys.isEditingShortcut != editing else { return }
        singleKeys.isEditingShortcut = editing
        if editing {
            // Route even the currently registered chord to the shortcut recorder.
            unregisterHotKey()
        } else if hotKeyRef == nil {
            _ = registerHotKey(keyCode: currentKeyCode, modifiers: currentModifiers)
        }
    }

    /// Updates the global shortcut. If registration fails (e.g. conflict), rolls back to the previous shortcut.
    @MainActor
    @discardableResult
    func update(keyCode: UInt32, modifiers: UInt32) -> Bool {
        guard registrationEnabled else { return false }
        let oldKeyCode = currentKeyCode
        let oldModifiers = currentModifiers

        unregisterHotKey()
        if registerHotKey(keyCode: keyCode, modifiers: modifiers) {
            currentKeyCode = keyCode
            currentModifiers = modifiers
            if !isPreview {
                let ud = UserDefaults.standard
                ud.set(Int(keyCode), forKey: Keys.keyCode)
                ud.set(Int(modifiers), forKey: Keys.modifiers)
            }
            return true
        } else {
            _ = registerHotKey(keyCode: oldKeyCode, modifiers: oldModifiers)
            return false
        }
    }

    @MainActor @discardableResult
    func resetToDefault() -> Bool {
        update(keyCode: Self.defaultKeyCode, modifiers: Self.defaultModifiers)
    }

    @MainActor func receiveHotKey() {
        guard !singleKeys.isEditingShortcut, !singleKeys.isTesting else { return }
        singleKeys.cancelGesture()
        onToggleRecording()
    }

    private func installHandler() {
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let userData = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, userData in
                guard let userData else { return noErr }
                let manager = Unmanaged<HotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                Task { @MainActor in manager.receiveHotKey() }
                return noErr
            },
            1,
            &eventType,
            userData,
            &eventHandlerRef
        )

        if installStatus != noErr {
            logger.error("Failed to install Carbon hotkey event handler: \(installStatus, privacy: .public)")
        }
    }

    @MainActor @discardableResult
    private func registerHotKey(keyCode: UInt32, modifiers: UInt32) -> Bool {
        #if ECHOVAULT_UI_TEST
        let regStatus: OSStatus = Self.testRegistration?(keyCode, modifiers) == true ? noErr : -1
        #else
        if eventHandlerRef == nil { installHandler() }
        guard eventHandlerRef != nil else {
            onRegistrationError("无法接收系统快捷键，请重试或使用菜单栏按钮。")
            return false
        }
        // Signature 'ECHV' (0x4543_4856)
        let hotKeyID = EventHotKeyID(signature: 0x4543_4856, id: 1)
        let regStatus = RegisterEventHotKey(
            keyCode,
            modifiers,
            hotKeyID,
            GetApplicationEventTarget(),
            0,
            &hotKeyRef
        )
        #endif

        if regStatus == noErr {
            onRegistrationError(nil)
            logger.info("Registered global hotkey keyCode=\(keyCode, privacy: .public) modifiers=\(modifiers, privacy: .public)")
            return true
        } else {
            hotKeyRef = nil
            onRegistrationError("组合键未生效，可能已被占用。请重试或更换按键。")
            logger.error("Failed to register global hotkey: \(regStatus, privacy: .public)")
            return false
        }
    }

    private func unregisterHotKey() {
        if let hotKeyRef {
            UnregisterEventHotKey(hotKeyRef)
            self.hotKeyRef = nil
        }
    }

    private func unregisterAll() {
        unregisterHotKey()
        if let eventHandlerRef {
            RemoveEventHandler(eventHandlerRef)
            self.eventHandlerRef = nil
        }
    }
}
