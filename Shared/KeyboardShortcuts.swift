import Foundation

// Merge the UIKit shortcut action and raw GC/UIKit press into one remote action.
struct CommandWGate {
    private var rawHeld = false
    private var lastSent = -Double.infinity
    mutating func raw(down: Bool, time: TimeInterval) -> Bool {
        if !down { rawHeld = false; return false }
        guard !rawHeld else { return false }
        rawHeld = true
        return permit(time: time)
    }
    mutating func command(time: TimeInterval) -> Bool {
        guard !rawHeld else { return false }
        return permit(time: time)
    }
    private mutating func permit(time: TimeInterval) -> Bool {
        guard time - lastSent > 0.12 else { return false }
        lastSent = time; return true
    }
}
