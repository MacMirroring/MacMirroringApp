import Foundation
import CoreGraphics

@main struct TouchLaptopChecks {
    static func main() {
        let a = CGPoint(x: 100, y: 100), b = CGPoint(x: 200, y: 100)
        var pad = TouchTrackpad(mode: .laptop)
        precondition(pad.update([1: a], time: 1) == [.scroll(.zero, phase: 4), .position(a)])
        precondition(pad.update([:], time: 1.1) == [.position(a), .click(button: 1, count: 1)])
        _ = pad.update([2: a], time: 1.2)
        precondition(pad.update([:], time: 1.3) == [.position(a), .click(button: 1, count: 2)])
        // Hold still, then lift: right-click on lift, never a left click.
        _ = pad.update([1: a], time: 2)
        precondition(pad.hold(at: 2.3).isEmpty)
        precondition(pad.hold(at: 2.46).isEmpty, "Hold only arms; it can't know yet whether a drag follows")
        precondition(pad.update([1: CGPoint(x: 103, y: 101)], time: 2.48).isEmpty, "Small jitter keeps the hold")
        precondition(pad.update([:], time: 2.5) == [.position(a), .click(button: 2, count: 1)])
        // Touch and move straight away: natural scroll at the finger, never a button press.
        _ = pad.update([1: a], time: 3)
        let moved = CGPoint(x: 120, y: 110)
        precondition(pad.update([1: moved], time: 3.1) == [.position(a), .scroll(CGPoint(x: 20, y: 10), phase: 1)],
                     "One-finger drag scrolls from the touched point")
        precondition(pad.update([1: b], time: 3.2) == [.scroll(CGPoint(x: 80, y: -10), phase: 2)])
        let scrollEnd = pad.update([:], time: 3.3)
        precondition(scrollEnd.first == .scroll(.zero, phase: 3) && !scrollEnd.contains(.button(false))
                     && !scrollEnd.contains { if case .click = $0 { return true }; return false },
                     "Scroll lift ends the scroll without clicking")
        // Hold still, then move: left-button drag from where the finger first touched.
        _ = pad.update([1: a], time: 3.5)
        precondition(pad.hold(at: 3.96).isEmpty)
        precondition(pad.update([1: moved], time: 4.0) == [.position(a), .button(true), .position(moved)])
        precondition(pad.update([1: b], time: 4.05) == [.position(b)], "Direct dragging must never emit relative pointer motion")
        precondition(pad.update([:], time: 4.1) == [.button(false)])
        _ = pad.update([1: a], time: 4.2)
        _ = pad.hold(at: 4.7)
        _ = pad.update([1: moved], time: 4.8)
        precondition(pad.setMode(.trackpad) == [.button(false)], "Mode switch releases held touch button")
        precondition(pad.update([1: b], time: 4.2).isEmpty)
        precondition(pad.update([:], time: 4.3).isEmpty, "Mode switch waits for all fingers up")
        _ = pad.setMode(.laptop)
        _ = pad.update([1: a, 2: b], time: 5)
        precondition(pad.update([1: CGPoint(x: 100, y: 120), 2: CGPoint(x: 200, y: 120)], time: 5.1)
                     == [.position(CGPoint(x: 150, y: 100)), .scroll(CGPoint(x: 0, y: 20), phase: 1)],
                     "Scroll must position over the touched area before sending deltas")
        precondition(pad.cancel() == [.scroll(.zero, phase: 4)])
        _ = pad.update([1: a, 2: b], time: 6)
        precondition(pad.update([1: CGPoint(x: 90, y: 100), 2: CGPoint(x: 210, y: 100)], time: 6.1)
                     == [.zoom(1.2, center: CGPoint(x: 150, y: 100))])
        precondition(pad.update([1: a], time: 6.2).isEmpty)
        precondition(pad.update([:], time: 6.3).isEmpty, "Pinch cannot click or fling")
        _ = pad.update([1: a], time: 7)
        _ = pad.hold(at: 7.5)
        _ = pad.update([1: moved], time: 7.6)
        precondition(pad.update([1: moved, 2: b], time: 7.7) == [.button(false)], "Adding a finger releases drag")
        _ = pad.cancel()
        _ = pad.update([:], time: 7.75)
        // A one-finger scroll that gains a second finger hands over to two-finger handling.
        _ = pad.update([1: a], time: 7.8)
        _ = pad.update([1: moved], time: 7.85)
        precondition(pad.update([1: moved, 2: b], time: 7.9) == [.scroll(.zero, phase: 3)], "Second finger ends the one-finger scroll")
        precondition(pad.update([1: CGPoint(x: 120, y: 130), 2: CGPoint(x: 200, y: 120)], time: 8.0)
                     == [.position(CGPoint(x: 160, y: 105)), .scroll(CGPoint(x: 0, y: 20), phase: 1)],
                     "Two-finger scroll still works after the hand-over")
        _ = pad.cancel()
        _ = pad.update([:], time: 8.05)
        // Arming then adding a second finger never clicks or presses.
        _ = pad.update([1: a], time: 8.1)
        _ = pad.hold(at: 8.6)
        precondition(pad.update([1: a, 2: b], time: 8.65).isEmpty, "Armed hold yields to two fingers")
        _ = pad.cancel()
        _ = pad.update([:], time: 8.7)
        let three = [1: a, 2: b, 3: CGPoint(x: 150, y: 150)]
        _ = pad.update(three, time: 9)
        precondition(pad.update(three.mapValues { CGPoint(x: $0.x, y: $0.y - 70) }, time: 9.1) == [.swipe(.up)])
        precondition(pad.update([:], time: 9.2).isEmpty)
        // With a Mac that answers "what's under the finger", a title bar drags straight away.
        var probe = TouchTrackpad(mode: .laptop)
        probe.expectsGrabHint = true
        _ = probe.update([1: a], time: 10)
        let first = probe.touchSequence
        precondition(probe.setGrabHint(true, for: first).isEmpty, "A hint before movement only records the answer")
        precondition(probe.update([1: moved], time: 10.05) == [.position(a), .button(true), .position(moved)],
                     "Title bar: touch and drag moves the window without a hold")
        precondition(probe.update([:], time: 10.1) == [.button(false)])
        // Content: the Mac says no, so the same drag scrolls.
        _ = probe.update([1: a], time: 11)
        precondition(probe.setGrabHint(false, for: probe.touchSequence).isEmpty)
        precondition(probe.update([1: moved], time: 11.05) == [.position(a), .scroll(CGPoint(x: 20, y: 10), phase: 1)])
        _ = probe.cancel(); _ = probe.update([:], time: 11.1)
        // No answer yet: hold the motion briefly, then act on a late answer from where the finger is now.
        _ = probe.update([1: a], time: 12)
        precondition(probe.update([1: moved], time: 12.03).isEmpty, "Waits briefly for the Mac's answer")
        precondition(probe.setGrabHint(true, for: probe.touchSequence) == [.position(a), .button(true), .position(moved)],
                     "A late grab answer starts the drag at once")
        precondition(probe.update([:], time: 12.1) == [.button(false)])
        // No answer in time: scroll anyway, and ignore an answer for an older touch.
        _ = probe.update([1: a], time: 13)
        let stale = probe.touchSequence - 1
        precondition(probe.setGrabHint(true, for: stale).isEmpty, "Answers for older touches are ignored")
        precondition(probe.update([1: moved], time: 13.05).isEmpty)
        precondition(probe.update([1: b], time: 13.13) == [.position(a), .scroll(CGPoint(x: 100, y: 0), phase: 1)],
                     "After 0.1 s without an answer the drag scrolls")
        precondition(probe.setGrabHint(true, for: probe.touchSequence).isEmpty, "A grab answer after scrolling began is ignored")
        _ = probe.cancel(); _ = probe.update([:], time: 13.2)
        // Taps are unaffected by probing.
        _ = probe.update([1: a], time: 14)
        precondition(probe.update([:], time: 14.1) == [.position(a), .click(button: 1, count: 1)])
        // Double taps follow the Mac's double-click speed, not a fixed 0.35 s.
        var slow = TouchTrackpad(mode: .laptop)
        slow.doubleTapInterval = 0.5
        _ = slow.update([1: a], time: 20)
        _ = slow.update([:], time: 20.06)
        _ = slow.update([1: CGPoint(x: 110, y: 108)], time: 20.46)
        precondition(slow.update([:], time: 20.52) == [.position(a), .click(button: 1, count: 2)],
                     "A 0.40 s gap is a double tap when the Mac allows 0.5 s")
        _ = slow.update([1: a], time: 22)
        _ = slow.update([:], time: 22.06)
        _ = slow.update([1: a], time: 22.62)
        precondition(slow.update([:], time: 22.68) == [.position(a), .click(button: 1, count: 1)],
                     "A 0.56 s gap is two single clicks")
        // A double tap clicks twice at the first tap's spot, like a mouse that doesn't move:
        // the finger's 9–18 pt drift between taps must not slide the second click off the icon.
        var still = TouchTrackpad(mode: .laptop)
        _ = still.update([1: a], time: 30)
        _ = still.update([:], time: 30.05)
        let drifted = CGPoint(x: 109, y: 94)
        _ = still.update([1: drifted], time: 30.2)
        precondition(still.update([:], time: 30.25) == [.position(a), .click(button: 1, count: 2)],
                     "The second click of a double tap lands where the first did")
        // Live three-finger swipes: horizontal travel streams to the Mac so Spaces follow the fingers.
        var live = TouchTrackpad(mode: .laptop)
        live.liveHorizontalSwipes = true
        let trio = [1: CGPoint(x: 100, y: 300), 2: CGPoint(x: 200, y: 300), 3: CGPoint(x: 300, y: 300)]
        func shifted(_ dx: CGFloat, _ dy: CGFloat = 0) -> [Int: CGPoint] { trio.mapValues { CGPoint(x: $0.x + dx, y: $0.y + dy) } }
        _ = live.update(trio, time: 40)
        precondition(live.update(shifted(8), time: 40.02).isEmpty, "Too short to start a swipe")
        precondition(live.update(shifted(20, 2), time: 40.04) == [.liveSwipe(20, phase: 1)], "Coherent horizontal travel starts a live swipe")
        precondition(live.update(shifted(60, 30), time: 40.06) == [.liveSwipe(60, phase: 2)], "Only horizontal travel is streamed")
        precondition(live.update(shifted(25), time: 40.08) == [.liveSwipe(25, phase: 2)], "Moving back is streamed too")
        precondition(live.update([1: CGPoint(x: 125, y: 300), 2: CGPoint(x: 225, y: 300)], time: 40.1) == [.liveSwipe(25, phase: 4)],
                     "Lifting a finger ends the swipe; the Mac decides finish or cancel")
        precondition(live.update([:], time: 40.12).isEmpty, "No discrete swipe or tap after a live swipe")
        _ = live.update(trio, time: 41)
        _ = live.update(shifted(-30), time: 41.03)
        precondition(live.cancel() == [.liveSwipe(-30, phase: 8)], "Cancelling mid-swipe cancels it on the Mac")
        _ = live.update([:], time: 41.1)
        _ = live.update(trio, time: 42)
        precondition(live.update(shifted(0, -70), time: 42.1) == [.swipe(.up)], "Vertical swipes stay discrete")
        _ = live.update([:], time: 42.2)
        _ = live.update(trio, time: 43)
        _ = live.update(trio, time: 43.05)
        precondition(live.update([:], time: 43.1) == [.threeTap(CGPoint(x: 200, y: 300))], "Three-finger tap still works")
        let rect = CGRect(x: 0, y: 50, width: 1000, height: 600)
        precondition(TouchCoordinateMapper.normalized(CGPoint(x: 500, y: 350), in: rect) == CGPoint(x: 0.5, y: 0.5))
        let zoomed = CGRect(x: -500, y: -250, width: 2000, height: 1200)
        precondition(TouchCoordinateMapper.normalized(CGPoint(x: 500, y: 350), in: zoomed) == CGPoint(x: 0.5, y: 0.5))
        precondition(TouchCoordinateMapper.normalized(CGPoint(x: -1, y: 700), in: rect) == CGPoint(x: 0, y: 1))
        precondition(TouchCoordinateMapper.normalized(a, in: .zero) == nil)
        precondition(TouchCoordinateMapper.normalized(CGPoint(x: CGFloat.nan, y: 0), in: rect) == nil)
        precondition(TouchTrackpad().mode == .trackpad)
        print("PASS: direct taps/double taps, one-finger natural scroll, hold-then-drag, hold-and-lift right click, button release on mode/contact changes, targeted scroll, pinch, three-finger swipe and aspect/zoom coordinate mapping")
    }
}
