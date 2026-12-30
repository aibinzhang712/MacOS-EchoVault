// Compile with Sources/CoreAudio/AudioDeviceMonitor.swift.
// Uses the pure session tracker only. Never create a monitor or query any process.
import Foundation

@main
enum CallLogicTest {
    typealias Candidate = CallSessionTracker.Candidate
    static let first: Candidate = (101, "fictional.first", "First")
    static let second: Candidate = (202, "fictional.second", "Second")

    static func require(_ ok: Bool, _ message: String) {
        guard ok else {
            fputs("[FAIL] \(message)\n", stderr)
            exit(1)
        }
    }

    static func main() {
        var tracker = CallSessionTracker()
        func update(_ now: Double, _ candidates: [Candidate], enabled: Bool = true) -> CallSessionTracker.Change {
            tracker.update(candidates, enabled: enabled, at: now)
        }
        require(update(0, [first]).present == nil, "Prompt appeared on first observation")
        require(update(2.999, [first]).present == nil, "Premature reminder")
        require(update(3, []).ended == nil, "A short call was presented")
        require(update(4, [first]).present == nil, "Short call elapsed time leaked")
        require(update(6.5, [second]).present == nil, "Replacement inherited elapsed time")
        require(update(9.499, [second]).present == nil, "Replacement shown too soon")
        guard let b = update(9.5, [second]).present else { return require(false, "No reminder at three seconds") }
        require(b.appName == "Second" && tracker.presentedCallID == b.id, "Incorrect identity")
        require(update(10, [first, second]).present == nil, "Active prompt replaced prematurely")
        let replacement = update(13, [first])
        require(replacement.ended == b.id && replacement.present?.appName == "First", "Wrong replacement order")
        guard let a = replacement.present else { return require(false, "Missing replacement") }
        require(!tracker.ignore(b.id) && tracker.presentedCallID == a.id, "Stale timeout ignored replacement")
        require(tracker.ignore(a.id) && !tracker.ignore(a.id), "Ignore must match exactly one active prompt")
        require(update(40, [first]).present == nil, "Ignored session returned")
        require(update(41, [first, second]).present == nil, "Overlapping call inherited time")
        guard let newB = update(44, [first, second]).present else { return require(false, "Ignore leaked to another application") }
        require(newB.appName == "Second" && newB.id != b.id, "Reused prior reminder ID")
        require(update(45, [first]).ended == newB.id, "End event not emitted")
        require(update(46, []).ended == nil, "Duplicate end event")
        require(update(47, [first]).present == nil, "Prompt was not reset")
        guard let newA = update(50, [first]).present else { return require(false, "Ignored session remained suppressed") }
        require(newA.id != a.id, "New call reused original ID")
        require(update(51, [first], enabled: false).ended == newA.id, "Disable failed to withdraw prompt")
        require(update(90, [first], enabled: false).present == nil, "Disabled reminder fired")
        require(update(91, [first]).present == nil && update(93.999, [first]).present == nil, "Re-enable inherited time")
        guard let enabled = update(94, [first]).present else { return require(false, "Re-enable did not detect active input") }
        let restarted: Candidate = (303, first.bundleID, first.displayName)
        let end = update(95, [restarted])
        require(end.ended == enabled.id && end.present == nil && !tracker.ignore(enabled.id), "PID replacement retained identity")
        require(update(98, [restarted]).present?.appName == "First", "Recreated application was ignored")
        var preferred = CallSessionTracker()
        _ = preferred.update([first, second], enabled: true, at: 0)
        let priority = preferred.update([first, second], enabled: true, at: 3) { $0 == second.bundleID }
        require(priority.present?.appName == "Second", "Priority did not select eligible candidate")
        print("[PASS] three-second debounce, replacement, scoped ignore, retraction, restart, identity and priority")
    }
}
