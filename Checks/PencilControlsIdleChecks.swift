import Foundation

@main struct PencilControlsIdleChecks {
    static func main() {
        var idle = PencilControlsIdle()
        precondition(idle.state(at: 0) == .hidden)
        idle.record(at: 10)
        precondition(idle.state(at: 12.99) == .active)
        precondition(idle.state(at: 13) == .dimmed)
        precondition(idle.state(at: 27.99) == .dimmed)
        precondition(idle.state(at: 28) == .hidden)
        idle.record(at: 29)
        precondition(idle.state(at: 29) == .active)
        // An earlier scheduled check must evaluate the newest activity, not hide it.
        idle.record(at: 45)
        precondition(idle.state(at: 47) == .active)
        precondition(idle.state(at: 48) == .dimmed)
        precondition(idle.state(at: 63) == .hidden)
        print("PASS: initially hidden, three-second dim, fifteen-second dimmed retention, writing wake and renewed idle deadline")
    }
}
