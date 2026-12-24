import AppKit
import CoreGraphics

@main struct InputChecks {
    static func main() {
        var events = [CGEvent]()
        var clock: TimeInterval = 0
        let input = MacInput(postEvent: { events.append($0) }, trusted: { true }, now: { clock })
        input.bounds = CGRect(x: 0, y: 0, width: 1376, height: 1032)
        input.receive(RemoteInput(kind: "move", x: 0.5, y: 0.5))
        input.receive(RemoteInput(kind: "button", code: 1, down: true))
        input.receive(RemoteInput(kind: "relative", x: 20, y: -10))
        let drag = events.last!
        precondition(drag.type == .leftMouseDragged)
        precondition(drag.location == CGPoint(x: 708, y: 526))
        precondition(drag.getIntegerValueField(.mouseEventDeltaX) == 20)
        precondition(drag.getIntegerValueField(.mouseEventDeltaY) == 10)
        input.receive(RemoteInput(kind: "button", code: 1, down: false))
        for button in 2...6 {
            input.receive(RemoteInput(kind: "button", code: button, down: true))
            let event = events.last!
            precondition(event.getIntegerValueField(.mouseEventButtonNumber) == Int64(button - 1))
            precondition(event.type == (button == 2 ? .rightMouseDown : .otherMouseDown))
            precondition(event.getIntegerValueField(.mouseEventClickState) >= 1)
            input.receive(RemoteInput(kind: "button", code: button, down: false))
        }
        input.receive(RemoteInput(kind: "button", code: 6, down: true))
        input.receive(RemoteInput(kind: "relative", x: 3, y: 4))
        precondition(events.last!.type == .otherMouseDragged)
        precondition(events.last!.getIntegerValueField(.mouseEventButtonNumber) == 5)
        input.release()
        precondition(events.last!.type == .otherMouseUp)
        input.receive(RemoteInput(kind: "trackpadScroll", x: 0.4, y: -0.4, code: 1))
        precondition(events.last!.getIntegerValueField(.scrollWheelEventIsContinuous) == 1)
        precondition(events.last!.getIntegerValueField(.scrollWheelEventScrollPhase) == 1)
        for _ in 0..<2 { input.receive(RemoteInput(kind: "trackpadScroll", x: 0.4, y: -0.4, code: 2)) }
        precondition(events.last!.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == 1)
        precondition(events.last!.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == -1)
        input.receive(RemoteInput(kind: "trackpadScroll", code: 3))
        precondition(events.last!.getIntegerValueField(.scrollWheelEventScrollPhase) == 4)
        input.receive(RemoteInput(kind: "key", code: 26, down: true, modifiers: 1 << 20))
        precondition(events.last!.getIntegerValueField(.keyboardEventKeycode) == 13)
        precondition(events.last!.flags.contains(.maskCommand))
        input.release()
        input.keyboardHeartbeat()
        input.receive(RemoteInput(kind: "key", code: 79, down: true))
        input.repeatHeldKey()
        precondition(events.last!.type == .keyDown)
        precondition(events.last!.getIntegerValueField(.keyboardEventAutorepeat) == 1)
        input.receive(RemoteInput(kind: "key", code: 225, down: true, modifiers: 1 << 17))
        input.repeatHeldKey()
        precondition(events.last!.getIntegerValueField(.keyboardEventKeycode) == 124)
        precondition(events.last!.flags.contains(.maskShift))
        input.receive(RemoteInput(kind: "key", code: 79, down: false, modifiers: 1 << 17))
        let count = events.count
        input.repeatHeldKey()
        precondition(events.count == count)
        input.release()
        let releasedCount = events.count
        input.repeatHeldKey()
        precondition(events.count == releasedCount)
        input.receive(RemoteInput(kind: "key", code: 4, down: true))
        clock = 4
        input.repeatHeldKey()
        precondition(events.last!.type == .keyUp)
        let expiredCount = events.count
        input.repeatHeldKey()
        precondition(events.count == expiredCount)
        input.receive(RemoteInput(kind: "move", x: 0.5, y: 0.5))
        input.receive(RemoteInput(kind: "countedClick", x: 0.5, y: 0.5, code: 2))
        precondition(events[events.count - 2].type == .leftMouseDown)
        precondition(events.last!.type == .leftMouseUp)
        precondition(events.last!.getIntegerValueField(.mouseEventClickState) == 2)
        precondition(events.last!.location == CGPoint(x: 688, y: 516))
        print("PASS: explicit Pencil second-click count and coordinates")
        print("PASS: held-arrow autorepeat, modifier changes, modifier non-repeat, release and lost-heartbeat stopping repeats")
        events.removeAll()
        clock = 10
        input.receive(RemoteInput(kind: "trackpadFling", x: 600, y: -1200))
        clock += 1.0 / 60; input.tickMomentum()
        precondition(events.last!.getIntegerValueField(.scrollWheelEventMomentumPhase) == 1)
        precondition(events.last!.getIntegerValueField(.scrollWheelEventScrollPhase) == 0)
        precondition(events.last!.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) < 0)
        clock += 1.0 / 60; input.tickMomentum()
        precondition(events.last!.getIntegerValueField(.scrollWheelEventMomentumPhase) == 2)
        input.receive(RemoteInput(kind: "scroll", y: 4))
        precondition(events[events.count - 2].getIntegerValueField(.scrollWheelEventMomentumPhase) == 3)
        let stoppedCount = events.count
        clock += 0.02; input.tickMomentum(); precondition(events.count == stoppedCount)
        input.receive(RemoteInput(kind: "trackpadFling", y: 1200))
        clock += 0.02; input.tickMomentum(); input.release()
        precondition(events.last!.getIntegerValueField(.scrollWheelEventMomentumPhase) == 3)
        input.receive(RemoteInput(kind: "trackpadFling", y: 1200))
        clock += 0.4; let lateCount = events.count; input.tickMomentum()
        precondition(events.count == lateCount) // A stalled queue must not produce a giant catch-up jump.
        input.receive(RemoteInput(kind: "trackpadFling", y: 1200))
        clock += 0.02; input.tickMomentum()
        input.receive(RemoteInput(kind: "button", code: 1, down: true))
        precondition(events[events.count - 2].getIntegerValueField(.scrollWheelEventMomentumPhase) == 3)
        input.receive(RemoteInput(kind: "button", code: 1, down: false))
        let quietCount = events.count
        input.receive(RemoteInput(kind: "trackpadFling", y: 20))
        clock += 0.02; input.tickMomentum(); precondition(events.count == quietCount)
        var one = TrackpadCoast(velocity: CGPoint(x: 600, y: -1200))
        var two = one
        let whole = one.step(seconds: 0.04)
        let halfA = two.step(seconds: 0.02), halfB = two.step(seconds: 0.02)
        precondition(abs(whole.y - halfA.y - halfB.y) < 0.000001)
        precondition(hypot(one.velocity.x, one.velocity.y) < hypot(600, 1200))
        print("PASS: momentum begin/change/end, wheel cancellation, release cleanup, stalled-timer safety and frame-rate-independent decay")
        print("PASS: continuous scroll phases/fractional deltas and Command-W Mac event generation")
        print("PASS: drag coordinates/deltas, native button codes 1–6, click state, auxiliary drag and release cleanup (no events posted)")
    }
}
