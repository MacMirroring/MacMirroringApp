import Foundation

/// Which hinge positions count as a laptop posture for the half-folded Duo layout.
/// The angle is in radians, as UIKit reports it. Entering needs about 57° to 160°; once in the
/// posture it stays until the angle leaves about 49° to 169°, so the layout can't flap at an edge.
enum HalfFoldPosture {
    static let enter: ClosedRange<Double> = 1.0...2.8
    static let stay: ClosedRange<Double> = 0.85...2.95
    static func isLaptop(partiallyOpen: Bool, angle: Double, wasLaptop: Bool = false) -> Bool {
        partiallyOpen && angle.isFinite && (wasLaptop ? stay : enter).contains(angle)
    }
}
