import Foundation
import CoreGraphics

@main struct ViewportPanChecks {
    static func main() {
        let contacts = [1: CGPoint(x: 20,y: 30), 2: CGPoint(x: 40,y: 30), 3: CGPoint(x: 60,y: 30)]
        var pan = ZoomedViewportPan()
        precondition(!pan.update(contacts, enabled: false).consumed)
        precondition(!pan.update([1: .zero, 2: .zero], enabled: true).consumed)
        let begin = pan.update(contacts, enabled: true)
        precondition(begin.consumed && begin.began && begin.delta == .zero)
        let moved = contacts.mapValues { CGPoint(x: $0.x + 15,y: $0.y - 9) }
        let change = pan.update(moved, enabled: true)
        precondition(change.consumed && !change.began && change.delta == CGPoint(x: 15,y: -9))
        precondition(pan.update([1: moved[1]!], enabled: true).consumed)
        // Replacing/rejoining fingers must not jump the image or emit remote gestures.
        let rejoin = pan.update(contacts, enabled: true)
        precondition(rejoin.consumed && rejoin.delta == .zero)
        precondition(pan.update([:], enabled: true).consumed)
        precondition(!pan.update([1: .zero], enabled: true).consumed)
        precondition(pan.update(contacts, enabled: true).began)
        precondition(pan.update(moved, enabled: false).delta == .zero)
        precondition(pan.update([:], enabled: false).consumed)
        precondition(!pan.update(contacts, enabled: false).consumed)
        print("PASS: zoom-only three-finger ownership, natural deltas, no centroid jump, full-lift cancellation and normal-zoom passthrough")
    }
}
