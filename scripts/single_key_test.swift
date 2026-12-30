// xcrun swiftc Sources/UI/SingleKeyGesture.swift scripts/single_key_test.swift -o /tmp/echovault-key-test && /tmp/echovault-key-test
// Pure recognition tests. No global event tap, TCC request, recording, or preference changes.
import AppKit
import Carbon.HIToolbox

@main
enum SingleKeyTests {
    static func main() throws {
        var settings = SingleKeySettings()
        var gesture = SingleKeyGesture()
        typealias Action = SingleKeyGesture.Action

        func send(_ key: Int, down: Bool, at time: TimeInterval, flags: CGEventFlags? = nil, repeatKey: Bool = false) -> Action {
            let modifier = SingleKey.modifier(key)
            return gesture.handle(
                type: modifier == nil ? (down ? .keyDown : .keyUp) : .flagsChanged,
                key: key, flags: flags ?? (down ? modifier?.flag ?? [] : []),
                isRepeat: repeatKey, time: time, settings: settings
            )
        }

        func tap(_ key: Int, at time: TimeInterval) -> Action {
            precondition(send(key, down: true, at: time) != .start)
            return send(key, down: false, at: time + 0.05)
        }

        precondition(!settings.isEnabled)
        precondition(tap(settings.holdKey, at: 1) != .start)
        precondition(gesture.holdElapsed() == .none)
        for n in 0..<3 { precondition(tap(settings.tripleKey, at: 2 + Double(n) / 10) != .start) }
        settings.holdEnabled = true
        settings.tripleEnabled = true

        // Left and right are different physical keys. Any intervening chord cancels.
        precondition(send(kVK_Option, down: true, at: 3) == .cancelTimer)
        precondition(send(kVK_RightOption, down: true, at: 4) == .armTimer)
        precondition(send(kVK_ANSI_R, down: true, at: 4.1, flags: .maskAlternate) == .cancelTimer)
        precondition(gesture.holdElapsed() == .none)
        let both = CGEventFlags.maskAlternate.union(.init(rawValue: UInt64(NX_DEVICELALTKEYMASK | NX_DEVICERALTKEYMASK)))
        precondition(send(kVK_RightOption, down: true, at: 5, flags: both) == .cancelTimer)
        precondition(send(kVK_RightOption, down: true, at: 6, flags: [.maskAlternate, .maskShift]) == .cancelTimer)
        precondition(send(kVK_RightOption, down: true, at: 7) == .armTimer)
        precondition(send(kVK_RightOption, down: false, at: 8.49) == .cancelTimer)
        precondition(gesture.holdElapsed() == .none)
        precondition(send(kVK_RightOption, down: true, at: 9) == .armTimer)
        precondition(send(kVK_RightOption, down: false, at: 10.5) == .start) // delayed timer
        precondition(gesture.holdElapsed() == .none)
        precondition(send(kVK_RightOption, down: true, at: 11) == .armTimer)
        _ = gesture.reset() // sleep, preference change, mouse-down or shortcut editor
        precondition(gesture.holdElapsed() == .none)
        precondition(send(kVK_RightOption, down: false, at: 21) != .start)

        // Validate every menu choice, including a shared hold/triple binding.
        precondition(Set(SingleKey.all.map(\.id)).count == SingleKey.all.count)
        for key in SingleKey.all.map(\.id) {
            settings.holdKey = key
            settings.tripleKey = key
            precondition(send(key, down: true, at: 30) == .armTimer)
            precondition(gesture.holdElapsed() == .start)
            precondition(gesture.holdElapsed() == .none)
            precondition(send(key, down: false, at: 32) != .start)
            precondition(tap(key, at: 32.1) != .start)
            precondition(tap(key, at: 32.3) != .start)
            precondition(tap(key, at: 32.5) == .start)
        }

        let key = kVK_ANSI_R
        settings.tripleKey = key
        settings.holdKey = key
        settings.gapTenths = 2
        precondition(send(key, down: true, at: 40, flags: .maskCommand) == .cancelTimer)
        precondition(send(key, down: true, at: 41) == .armTimer)
        for i in 1...10 {
            precondition(send(key, down: true, at: 41 + Double(i) * 0.02, repeatKey: true) == .none)
        }
        precondition(send(key, down: false, at: 41.3) != .start)
        precondition(tap(key, at: 41.4) != .start)
        precondition(tap(key, at: 41.5) != .start)
        precondition(tap(key, at: 41.8) != .start) // gap exceeded
        precondition(tap(key, at: 41.9) != .start)
        precondition(tap(kVK_ANSI_X, at: 42) != .start)
        precondition(tap(key, at: 42.1) != .start) // interrupted by X
        precondition(tap(key, at: 42.2) != .start)
        precondition(tap(key, at: 42.3) == .start)

        settings.holdEnabled = false
        settings.gapTenths = 10
        precondition(send(key, down: true, at: 43) == .none)
        precondition(gesture.holdElapsed() == .none)
        precondition(send(key, down: false, at: 44) != .start) // a long press is not a tap
        precondition(tap(key, at: 44.2) != .start)
        precondition(tap(key, at: 45) != .start)
        precondition(tap(key, at: 45.9) == .start)

        let saved = try JSONEncoder().encode(settings)
        precondition(SingleKeySettings.load(from: saved) == settings)
        settings.gapTenths = 999
        let invalid = try JSONEncoder().encode(settings)
        precondition(!SingleKeySettings.load(from: invalid).isEnabled)
        precondition(!SingleKeySettings.load(from: Data()).isEnabled)
        print("PASS: \(SingleKey.all.count) keys, holds, triple taps, timing, repeat, chords, interruptions and settings")
    }
}
