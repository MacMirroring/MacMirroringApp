import Foundation
@main struct IdleRefinementChecks {
    static func main() {
        var idle = IdleVideoRefinement()
        func ready(_ time: Double, _ pending: Int = 0, _ flight: Int = 0, _ paced: Bool = true) -> Bool {
            idle.shouldRefresh(at: time, pendingBytes: pending, inFlight: flight, canSubmit: paced)
        }
        precondition(!ready(100)) // No captured picture yet.
        idle.activity(at: 1)
        precondition(!ready(1.44) && ready(1.46))
        precondition(!ready(2, 1) && !ready(2, 0, 1) && !ready(2, 0, 0, false))
        idle.submitted(at: 2)
        precondition(!ready(2.2) && ready(2.26))
        idle.activity(at: 2.27) // Scroll or fresh capture preempts next refresh.
        precondition(!ready(2.3) && idle.refreshes == 0)
        for i in 0..<16 {
            let now = 3 + Double(i) * 0.26
            precondition(ready(now)); idle.submitted(at: now)
        }
        precondition(!ready(100)) // No infinite idle bandwidth/CPU use.
        idle.activity(at: 101)
        precondition(ready(102) && !ready(.nan))
        print("Idle refinement checks passed: quiet delay, finite burst, ACK/pacing gate, input cancellation, restart")
    }
}
