import Foundation
import CoreGraphics

struct PencilInput {
    enum Action: Equatable { case move(CGPoint), button(Int, Bool), countedClick(CGPoint, Int) }
    private enum State { case idle, pending, dragging }
    private var state = State.idle
    private var origin = CGPoint.zero
    private var lastTap: (CGPoint, TimeInterval)?
    private var doubleAnchor: CGPoint?
    mutating func begin(at point: CGPoint, time: TimeInterval) -> [Action] {
        var actions: [Action] = []
        if state == .dragging { actions.append(.button(1, false)) }
        if let tap = lastTap, time - tap.1 >= 0, time - tap.1 <= 0.35,
           hypot(point.x - tap.0.x, point.y - tap.0.y) <= 22 { doubleAnchor = tap.0 }
        else { doubleAnchor = nil }
        lastTap = nil; state = .pending; origin = point
        actions.append(.move(point)); return actions
    }
    mutating func move(to point: CGPoint) -> [Action] {
        guard state != .idle else { return [] }
        if state == .pending, hypot(point.x - origin.x, point.y - origin.y) > 4 {
            state = .dragging; doubleAnchor = nil
            return [.move(origin), .button(1, true), .move(point)]
        }
        return [.move(point)]
    }
    mutating func end(at point: CGPoint, time: TimeInterval) -> [Action] {
        let old = state; state = .idle
        if old == .dragging { doubleAnchor = nil; return [.move(point), .button(1, false)] }
        guard old == .pending else { return [] }
        if let anchor = doubleAnchor { doubleAnchor = nil; return [.countedClick(anchor, 2)] }
        lastTap = (point, time); return [.countedClick(point, 1)]
    }
    mutating func cancel() -> [Action] {
        let dragging = state == .dragging
        state = .idle; lastTap = nil; doubleAnchor = nil
        return dragging ? [.button(1, false)] : []
    }
}

/// Squeeze phases arm hover scrolling; ordinary hover jitter must remain a click.
struct PencilHoverScroll {
    private(set) var active = false
    private(set) var scrolling = false
    private var origin: CGPoint?
    private var last: CGPoint?
    mutating func begin(at point: CGPoint?) { active = true; scrolling = false; origin = point; last = point }
    mutating func move(to point: CGPoint) -> (delta: CGPoint, began: Bool)? {
        guard active, point.x.isFinite, point.y.isFinite else { return nil }
        guard let origin, let last else { self.origin = point; self.last = point; return nil }
        if !scrolling {
            guard hypot(point.x - origin.x, point.y - origin.y) >= 8 else { return nil }
            scrolling = true; self.last = point
            return (CGPoint(x: point.x - origin.x, y: point.y - origin.y), true)
        }
        self.last = point
        let delta = CGPoint(x: point.x - last.x, y: point.y - last.y)
        return hypot(delta.x, delta.y) > 0.001 ? (delta, false) : nil
    }
    @discardableResult mutating func end() -> Bool {
        let result = scrolling
        active = false; scrolling = false; origin = nil; last = nil
        return result
    }
}

struct InputModePolicy {
    private(set) var pencil = false
    private(set) var userUnlocked = false
    var locked: Bool { !pencil && !userUnlocked }
    mutating func usePencil() { pencil = true }
    mutating func usePointer() { pencil = false }
    mutating func userLock(_ locked: Bool) { userUnlocked = !locked; if locked { pencil = false } }
}
struct PencilSqueezeSequence {
    private(set) var count = 0
    private var last: Double?
    mutating func register(at time: Double) -> Int {
        if let last, time >= last, time - last <= 0.32 { count += 1 } else { count = 1 }
        last = time
        if count == 3 { cancel(); return 3 }
        return count
    }
    mutating func resolve() -> Bool { let click = count == 1; cancel(); return click }
    mutating func cancel() { count = 0; last = nil }
}

/// Conservative handoff from Pencil to intentional direct touch. Blocked contacts
/// must lift; waiting for the grace interval never turns a resting palm into input.
struct PencilTouchHandoff {
    static let grace: Double = 0.65
    private var lastPencil = -Double.infinity
    private var blocked = Set<Int>()
    private var start: [Int: CGPoint] = [:]
    private var began = 0.0
    mutating func pencilActivity(at time: Double) { lastPencil = time }
    mutating func reset() { blocked.removeAll(); start.removeAll() }
    mutating func update(_ points: [Int: CGPoint], radii: [Int: CGFloat], time: Double,
                         pencilActive: Bool) -> (points: [Int: CGPoint], time: Double)? {
        let ids = Set(points.keys)
        if pencilActive || time - lastPencil < Self.grace {
            blocked.formUnion(ids); blocked.formIntersection(ids); start.removeAll(); return nil
        }
        if !blocked.isEmpty {
            blocked.formIntersection(ids); start.removeAll(); return nil
        }
        if points.count > 2 || radii.values.contains(where: { !$0.isFinite || $0 > 32 }) {
            blocked.formUnion(ids); start.removeAll(); return nil
        }
        if points.isEmpty {
            defer { start.removeAll() }
            guard start.count == 1, time - began >= 0.04, time - began <= 0.4 else { return nil }
            return (start, began)
        }
        if start.isEmpty { start = points; began = time; return nil }
        // Adding a second finger may start scrolling/pinching, but an unrelated
        // replacement contact must start a new intentional gesture.
        guard !Set(start.keys).isDisjoint(with: ids) else { start = points; began = time; return nil }
        for (id, point) in points where start[id] == nil { start[id] = point }
        guard time - began >= 0.06,
              points.contains(where: { id, point in
                  guard let initial = start[id] else { return false }
                  return hypot(point.x - initial.x, point.y - initial.y) >= 10
              }) else { return nil }
        let result = (start.filter { ids.contains($0.key) }, began)
        start.removeAll(); return result
    }
}

struct PencilControlsIdle {
    enum State: Equatable { case hidden, active, dimmed }
    static let dimAfter = 3.0
    static let hideAfter = 18.0 // Remain dimmed for a further 15 seconds.
    private(set) var lastActivity: Double?
    mutating func record(at time: Double) { lastActivity = time }
    func state(at time: Double) -> State {
        guard let lastActivity else { return .hidden }
        let elapsed = max(0, time - lastActivity)
        return elapsed >= Self.hideAfter ? .hidden : elapsed >= Self.dimAfter ? .dimmed : .active
    }
}
