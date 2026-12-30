// Drives the production CGEvent decoding and Timer without installing a tap,
// posting keyboard events, modifying defaults, or accessing recording devices.
import AppKit
import Carbon.HIToolbox

@main @MainActor
enum HoldTimerTests {
    static func main() {
        let right = kVK_RightCommand
        let left = kVK_Command
        let rightFlags = CGEventFlags(rawValue: 0x20100010)
        let leftFlags = CGEventFlags(rawValue: 0x20100008)
        let up = CGEventFlags(rawValue: 0x20000000)
        let settingsData = Data(#"{"holdKey":54,"tripleKey":54,"holdEnabled":true,"gapTenths":4,"holdTenths":15,"tripleEnabled":false}"#.utf8)
        var settings = SingleKeySettings.load(from: settingsData)
        precondition(settings.holdKey == right && settings.holdDuration == 1.5 && !settings.tripleEnabled)

        var session = rightFlags
        var hardware = up
        var bitmapQueries = 0
        var ordinaryDown = false
        var starts = 0
        var firedAt: TimeInterval = 0
        let tracker = SingleKeyTracker(
            flags: { $0 == .combinedSessionState ? session : hardware },
            keyDown: { _ in bitmapQueries += 1; return ordinaryDown },
            onRecognized: { starts += 1; firedAt = ProcessInfo.processInfo.systemUptime }
        )
        func send(_ key: Int, _ flags: CGEventFlags, _ time: Double,
                  type: CGEventType = .flagsChanged, autoRepeat: Bool = false) {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(key), keyDown: type != .keyUp)!
            event.type = type
            event.flags = flags
            event.timestamp = UInt64((time * 1_000_000_000).rounded())
            event.setIntegerValueField(.keyboardEventAutorepeat, value: autoRepeat ? 1 : 0)
            tracker.handle(type, event: event, settings: settings)
        }
        func wait(_ duration: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(duration))
        }

        let start = ProcessInfo.processInfo.systemUptime
        send(right, rightFlags, 1)
        wait(1.72)
        precondition(starts == 1 && firedAt - start >= 1.49 && bitmapQueries == 0)
        send(right, up, 2.72)
        precondition(starts == 1)
        print("PASS: right Command triggered once before release after \(String(format: "%.3f", firedAt - start))s with a false key bitmap")

        settings.holdTenths = 3
        session = up
        hardware = rightFlags
        send(right, rightFlags, 3, autoRepeat: true)
        wait(0.4)
        send(right, up, 3.4)
        precondition(starts == 2 && bitmapQueries == 0)
        print("PASS: modifier hardware fallback and flagsChanged with an irrelevant repeat bit")

        hardware = up
        send(right, rightFlags, 4)
        wait(0.4)
        precondition(starts == 2)
        send(right, up, 4.31)
        precondition(starts == 3)
        send(right, rightFlags, 5)
        wait(0.4)
        send(right, up, 5.28)
        precondition(starts == 3)
        print("PASS: delayed release judged by its timestamp on either side of the threshold")

        session = leftFlags
        hardware = rightFlags
        send(right, rightFlags, 6)
        wait(0.4)
        send(right, up, 6.45)
        send(left, leftFlags, 7)
        wait(0.4)
        send(left, up, 7.4)
        session = rightFlags
        send(right, rightFlags, 8)
        send(kVK_ANSI_Q, rightFlags, 8.05, type: .keyDown)
        wait(0.4)
        send(right, up, 8.4)
        precondition(starts == 3)
        print("PASS: opposite Command, side mismatch and keyboard chords do not trigger")

        session = up
        hardware = up
        send(right, rightFlags, 9)
        wait(2.5)
        send(right, up, 11.5)
        precondition(starts == 3)
        print("PASS: lost key-up expires without recording")

        settings.holdKey = kVK_ANSI_R
        ordinaryDown = true
        send(kVK_ANSI_R, up, 12, type: .keyDown)
        wait(0.4)
        send(kVK_ANSI_R, up, 12.4, type: .keyUp)
        precondition(starts == 4 && bitmapQueries == 1)
        print("PASS: ordinary-key timer still verifies the virtual key state")
    }
}
