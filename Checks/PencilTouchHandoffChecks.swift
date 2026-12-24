import Foundation
import CoreGraphics

@main struct PencilTouchHandoffChecks {
    static func main() {
        let p: [Int: CGPoint] = [1: CGPoint(x: 50, y: 50)]
        let radius: [Int: CGFloat] = [1: 12]
        var guardrail = PencilTouchHandoff()
        guardrail.pencilActivity(at: 1)
        precondition(guardrail.update(p, radii: radius, time: 1.1, pencilActive: true) == nil)
        // The same palm stays suppressed after hover/contact ends and grace elapses.
        precondition(guardrail.update([1: CGPoint(x: 90,y: 50)], radii: radius, time: 3, pencilActive: false) == nil)
        precondition(guardrail.update([:], radii: [:], time: 3.1, pencilActive: false) == nil)
        precondition(guardrail.update(p, radii: radius, time: 4, pencilActive: false) == nil)
        let tap = guardrail.update([:], radii: [:], time: 4.15, pencilActive: false)
        precondition(tap?.points == p && tap?.time == 4)
        // A large stationary contact cannot become a tap, even when its radius shrinks.
        precondition(guardrail.update(p, radii: [1: 45], time: 5, pencilActive: false) == nil)
        precondition(guardrail.update(p, radii: radius, time: 5.2, pencilActive: false) == nil)
        precondition(guardrail.update([:], radii: [:], time: 5.3, pencilActive: false) == nil)
        precondition(guardrail.update(p, radii: radius, time: 6, pencilActive: false) == nil)
        precondition(guardrail.update([1: CGPoint(x: 55,y: 50)], radii: radius, time: 6.1, pencilActive: false) == nil)
        let drag = guardrail.update([1: CGPoint(x: 65,y: 50)], radii: radius, time: 6.2, pencilActive: false)
        precondition(drag?.points == p && drag?.time == 6)
        // New Pencil activity invalidates a finger candidate before it can activate.
        guardrail.reset()
        precondition(guardrail.update(p, radii: radius, time: 7, pencilActive: false) == nil)
        guardrail.pencilActivity(at: 7.1)
        precondition(guardrail.update([:], radii: [:], time: 7.2, pencilActive: false) == nil)
        print("PASS: Pencil activity/grace, held-palm lift requirement, large contact rejection, intentional tap/drag and candidate interruption")
    }
}
