import AppKit
import Carbon.HIToolbox

/// Physical key positions. Changing the input source must not rebind the shortcut.
struct SingleKey: Identifiable {
    let id: Int
    let title: String

    init(_ code: Int, _ title: String) {
        self.id = code
        self.title = title
    }

    static let modifiers = [
        SingleKey(kVK_RightOption, "右 ⌥ Option"), SingleKey(kVK_Option, "左 ⌥ Option"),
        SingleKey(kVK_RightCommand, "右 ⌘ Command"), SingleKey(kVK_Command, "左 ⌘ Command"),
        SingleKey(kVK_RightControl, "右 ⌃ Control"), SingleKey(kVK_Control, "左 ⌃ Control"),
        SingleKey(kVK_RightShift, "右 ⇧ Shift"), SingleKey(kVK_Shift, "左 ⇧ Shift"),
        SingleKey(kVK_Function, "Fn / 🌐")
    ]

    static let common = [
        SingleKey(kVK_Space, "空格"), SingleKey(kVK_Tab, "Tab"), SingleKey(kVK_Return, "回车"),
        SingleKey(kVK_Escape, "Esc"), SingleKey(kVK_Delete, "Delete"),
        SingleKey(kVK_LeftArrow, "←"), SingleKey(kVK_UpArrow, "↑"),
        SingleKey(kVK_RightArrow, "→"), SingleKey(kVK_DownArrow, "↓")
    ]

    static let letters = zip([
        kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F,
        kVK_ANSI_G, kVK_ANSI_H, kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L,
        kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_Q, kVK_ANSI_R,
        kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
        kVK_ANSI_Y, kVK_ANSI_Z
    ], "ABCDEFGHIJKLMNOPQRSTUVWXYZ").map { SingleKey($0, String($1)) }

    static let digitsAndPunctuation = zip([
        kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
        kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9,
        kVK_ANSI_Grave, kVK_ANSI_Minus, kVK_ANSI_Equal, kVK_ANSI_LeftBracket,
        kVK_ANSI_RightBracket, kVK_ANSI_Backslash, kVK_ANSI_Semicolon, kVK_ANSI_Quote,
        kVK_ANSI_Comma, kVK_ANSI_Period, kVK_ANSI_Slash
    ], "0123456789`-=[]\\;',./").map { SingleKey($0, String($1)) }

    static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ].enumerated().map { SingleKey($1, "F\($0 + 1)") }

    static let all = modifiers + common + letters + digitsAndPunctuation + functionKeys

    static let modifierFlags: CGEventFlags = [.maskShift, .maskCommand, .maskAlternate, .maskControl, .maskSecondaryFn]

    struct Modifier {
        let flag: CGEventFlags
        let side: UInt64
        let opposite: UInt64

        init(_ flag: CGEventFlags, _ side: Int32 = 0, _ opposite: Int32 = 0) {
            self.flag = flag
            self.side = UInt64(side)
            self.opposite = UInt64(opposite)
        }

        /// Some keyboards supply only the general flag. In that case the
        /// matching flagsChanged key code has already identified the side.
        func state(in flags: CGEventFlags) -> HoldState {
            let extra = flags.intersection(SingleKey.modifierFlags).subtracting(flag)
            guard extra.isEmpty, flags.rawValue & opposite == 0 else { return .conflict }
            return flags.contains(flag) || flags.rawValue & side != 0 ? .down : .up
        }
    }

    static func modifier(_ code: Int) -> Modifier? {
        switch code {
        case kVK_RightOption: return Modifier(.maskAlternate, NX_DEVICERALTKEYMASK, NX_DEVICELALTKEYMASK)
        case kVK_Option: return Modifier(.maskAlternate, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK)
        case kVK_RightCommand: return Modifier(.maskCommand, NX_DEVICERCMDKEYMASK, NX_DEVICELCMDKEYMASK)
        case kVK_Command: return Modifier(.maskCommand, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK)
        case kVK_RightShift: return Modifier(.maskShift, NX_DEVICERSHIFTKEYMASK, NX_DEVICELSHIFTKEYMASK)
        case kVK_Shift: return Modifier(.maskShift, NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK)
        case kVK_RightControl: return Modifier(.maskControl, NX_DEVICERCTLKEYMASK, NX_DEVICELCTLKEYMASK)
        case kVK_Control: return Modifier(.maskControl, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK)
        case kVK_Function: return Modifier(.maskSecondaryFn)
        default: return nil
        }
    }

    enum HoldState { case down, up, conflict }

    /// Use the same modifier representation as the press/release events.
    /// A virtual key bitmap alone is not an authoritative modifier snapshot.
    static func holdState(_ code: Int, flags: (CGEventSourceStateID) -> CGEventFlags,
                          keyDown: (CGKeyCode) -> Bool) -> HoldState {
        guard let modifier = modifier(code) else {
            return keyDown(CGKeyCode(code)) ? .down : .up
        }
        let session = modifier.state(in: flags(.combinedSessionState))
        return session == .up ? modifier.state(in: flags(.hidSystemState)) : session
    }
}

struct SingleKeySettings: Codable, Equatable {
    static let holdRange = 3...100
    static let gapRange = 2...10

    var holdEnabled = false
    var holdKey = kVK_RightOption
    var holdTenths = 15
    var tripleEnabled = false
    var tripleKey = kVK_RightCommand
    var gapTenths = 4

    var isEnabled: Bool { holdEnabled || tripleEnabled }
    var holdDuration: TimeInterval { Double(holdTenths) / 10 }
    var maxGap: TimeInterval { Double(gapTenths) / 10 }

    static func load(from data: Data?) -> Self {
        guard let data, let saved = try? JSONDecoder().decode(Self.self, from: data),
              holdRange.contains(saved.holdTenths), gapRange.contains(saved.gapTenths),
              SingleKey.all.contains(where: { $0.id == saved.holdKey }),
              SingleKey.all.contains(where: { $0.id == saved.tripleKey }) else { return Self() }
        return saved
    }
}

/// Only a configured key can become a candidate. A tap requires a complete press
/// and release. A successful hold consumes its release, even for shared keys.
struct SingleKeyGesture {
    enum Action: Equatable { case none, cancelTimer, armTimer, start }
    private var pressed: (key: Int, time: TimeInterval, hold: Bool)?
    private var repeated = false
    private var tapCount = 0
    private var lastRelease: TimeInterval = 0

    mutating func reset() -> Action {
        self = Self()
        return .cancelTimer
    }

    mutating func holdElapsed() -> Action {
        guard pressed?.hold == true else { return .none }
        self = Self()
        return .start
    }

    mutating func handle(
        type: CGEventType, key: Int, flags: CGEventFlags, isRepeat: Bool,
        time: TimeInterval, settings: SingleKeySettings
    ) -> Action {
        let hold = settings.holdEnabled && key == settings.holdKey
        let triple = settings.tripleEnabled && key == settings.tripleKey
        guard hold || triple else { return reset() }

        let down: Bool
        if let modifier = SingleKey.modifier(key) {
            let state = modifier.state(in: flags)
            guard state != .conflict else { return reset() }
            switch type {
            case .flagsChanged: down = state == .down
            case .keyDown: down = true
            case .keyUp: down = false
            default: return reset()
            }
        } else {
            let modifiers = flags.intersection(SingleKey.modifierFlags)
            // macOS also sets secondaryFn on arrow and function key events.
            let special = (kVK_LeftArrow...kVK_UpArrow).contains(key) || SingleKey.functionKeys.contains { $0.id == key }
            guard type == .keyDown || type == .keyUp,
                  modifiers.isEmpty || (special && modifiers == .maskSecondaryFn) else { return reset() }
            down = type == .keyDown
        }

        if down {
            // Autorepeat is meaningful only on keyDown, never flagsChanged.
            if (type == .keyDown && isRepeat) || pressed?.key == key {
                repeated = true
                return .none
            }
            guard pressed == nil else { return reset() }
            if !triple || time < lastRelease || time > lastRelease + settings.maxGap {
                tapCount = 0
            }
            pressed = (key, time, hold)
            repeated = false
            return hold ? .armTimer : .none
        }

        guard let press = pressed, press.key == key, time >= press.time else { return reset() }
        self.pressed = nil
        // Main run loop can be busy at the deadline. A release after the configured
        // threshold should still count as a hold if the timer has not fired yet.
        if hold && time >= press.time + settings.holdDuration {
            self = Self()
            return .start
        }
        guard triple, !repeated, time <= press.time + 0.4 else { return reset() }
        tapCount += 1
        lastRelease = time
        if tapCount == 3 {
            self = Self()
            return .start
        }
        return .cancelTimer
    }
}
