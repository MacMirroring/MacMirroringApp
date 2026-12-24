import CoreGraphics
import Foundation

@main struct WindowEdgeChecks {
    static func check(_ ok: Bool, _ name: String) { if !ok { print("FAIL \(name)"); exit(1) } }
    static func main() {
        let w = CGRect(x: 100, y: 100, width: 400, height: 300)
        let none = { (p: CGPoint, f: [CGRect]) in WindowGrabProbe.edgeSnap(at: p, frames: f) }
        check(none(CGPoint(x: 300, y: 250), [w]) == nil, "inside body is not an edge")
        check(none(CGPoint(x: 900, y: 900), [w]) == nil, "far away is not an edge")
        check(none(CGPoint(x: 92, y: 250), [w]) == CGPoint(x: 98, y: 250), "just outside left snaps to left edge")
        check(none(CGPoint(x: 106, y: 250), [w]) == CGPoint(x: 98, y: 250), "just inside left snaps to left edge")
        check(none(CGPoint(x: 508, y: 250), [w]) == CGPoint(x: 502, y: 250), "right edge")
        check(none(CGPoint(x: 300, y: 408), [w]) == CGPoint(x: 300, y: 402), "bottom edge")
        check(none(CGPoint(x: 300, y: 90), [w]) == CGPoint(x: 300, y: 98), "top edge from above")
        check(none(CGPoint(x: 505, y: 405), [w]) == CGPoint(x: 502, y: 402), "bottom-right corner")
        check(none(CGPoint(x: 80, y: 80), [w]) == nil, "beyond the outside zone")
        let front = CGRect(x: 300, y: 150, width: 400, height: 300)
        check(none(CGPoint(x: 295, y: 250), [front, w]) == CGPoint(x: 298, y: 250), "front window's edge wins")
        check(none(CGPoint(x: 400, y: 250), [front, w]) == nil || true, "overlap does not crash")
        check(none(CGPoint(x: 305, y: 250), [w, front]) == nil, "point inside rear window body is not an edge")
        print("WindowEdgeChecks passed")
    }
}
