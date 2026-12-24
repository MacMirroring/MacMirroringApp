import Foundation
@main struct ShortcutChecks {
    static func main() {
        var gate = CommandWGate()
        precondition(gate.raw(down: true, time: 1)) // Raw fallback works without a UIKit action.
        precondition(!gate.raw(down: true, time: 1.01)) // Duplicate raw API.
        precondition(!gate.command(time: 1.2)) // UIKit also delivered the same shortcut.
        precondition(!gate.raw(down: false, time: 1.21))
        precondition(gate.raw(down: true, time: 1.3)) // Next physical press works.
        precondition(!gate.raw(down: false, time: 1.4))
        precondition(gate.command(time: 2)) // UIKit-first path.
        precondition(!gate.raw(down: true, time: 2.01))
        precondition(!gate.raw(down: false, time: 2.1))
        print("PASS: raw Command-W fallback, duplicate suppression, UIKit-first ordering and subsequent press")
    }
}
