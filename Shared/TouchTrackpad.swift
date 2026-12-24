import Foundation
import CoreGraphics

/// Direct-screen contacts only. Never interprets Pencil or indirect trackpad events.
struct TouchTrackpad {
    enum Mode { case trackpad, laptop }
    private(set) var mode: Mode
    var hasContacts: Bool { !previous.isEmpty }
    init(mode: Mode = .trackpad) { self.mode = mode }
    mutating func setMode(_ mode: Mode) -> [Action] {
        guard self.mode != mode else { return [] }
        let actions = cancel(waitForLift: true)
        self.mode = mode
        return actions
    }
    enum Swipe: Equatable { case up, down, left, right }
    enum Action: Equatable {
        case swipe(Swipe), threeTap(CGPoint), zoom(CGFloat, center: CGPoint)
        case position(CGPoint)
        case move(CGPoint), click(button: Int, count: Int), button(Bool)
        case scroll(CGPoint, phase: Int), fling(CGPoint), pointerFling(CGPoint)
        /// Live three-finger horizontal swipe: total horizontal travel in points and a HID phase
        /// (1 began, 2 changed, 4 ended, 8 cancelled). The Mac turns it into a Spaces swipe.
        case liveSwipe(CGFloat, phase: Int)
    }
    private enum State { case idle, pointer, armed, dragging, twoFinger, scrolling, pinching, threeFinger, waitingForLift }
    private var state = State.idle
    private var previous: [Int: CGPoint] = [:]
    private var origins: [Int: CGPoint] = [:]
    private var began = 0.0
    private var sampled = 0.0
    private var lastMotion = -Double.infinity
    private var travel: CGFloat = 0
    private var velocity = CGPoint.zero
    private var secondTap = false
    private var secondaryPending = false
    private var threeTapPending: CGPoint?
    private var lastTap: (point: CGPoint, time: Double)?
    /// Laptop mode: where the first click of a double tap landed. The second click goes there too.
    private var doubleTapAnchor: CGPoint?
    /// Laptop mode: the current scroll came from one finger, so a second finger may take over.
    private var singleFingerScroll = false
    /// Laptop mode: the Mac answers whether a one-finger touch landed on a window's draggable top bar.
    /// When true, a moving touch waits up to `grabHintWait` for that answer before it scrolls.
    var expectsGrabHint = false
    /// Increases with every new one-finger touch, so a late answer can't apply to the wrong touch.
    private(set) var touchSequence = 0
    private var grabHint: Bool?
    private static let grabHintWait = 0.1
    /// When the Mac can play Spaces swipes live, horizontal three-finger travel streams as `.liveSwipe`.
    var liveHorizontalSwipes = false
    private var liveSwipeTravel: CGFloat?
    /// Longest gap from the first tap's lift to the second touch that still counts as a double tap.
    /// The client sets it from the Mac's double-click speed.
    var doubleTapInterval = 0.35
    /// Short explanation of the last one-finger tap decision, for diagnostics. Read and clear it.
    var tapNote: String?
    var canHoldToDrag: Bool { state == .pointer && travel <= 6 }
    private func center(_ points: [Int: CGPoint]) -> CGPoint {
        guard !points.isEmpty else { return .zero }
        return CGPoint(x: points.values.reduce(0) { $0 + $1.x } / CGFloat(points.count),
                       y: points.values.reduce(0) { $0 + $1.y } / CGFloat(points.count))
    }
    mutating func cancel(waitForLift: Bool = false) -> [Action] {
        var actions: [Action] = []
        if state == .dragging { actions.append(.button(false)) }
        if state == .scrolling { actions.append(.scroll(.zero, phase: 4)) }
        if let travel = liveSwipeTravel { actions.append(.liveSwipe(travel, phase: 8)); liveSwipeTravel = nil }
        state = waitForLift && !previous.isEmpty ? .waitingForLift : .idle
        if !waitForLift { previous = [:] }
        origins = [:]; lastTap = nil; secondTap = false; threeTapPending = nil
        secondaryPending = false; velocity = .zero; singleFingerScroll = false
        return actions
    }
    /// The Mac's answer for touch `sequence`: true when it landed on a window's top bar or toolbar.
    mutating func setGrabHint(_ grab: Bool, for sequence: Int) -> [Action] {
        guard mode == .laptop, sequence == touchSequence, state == .pointer else { return [] }
        grabHint = grab
        // The finger hasn't moved far enough yet; the answer applies when it does.
        guard travel > 6 else { return [] }
        return startLaptopMotion(grab: grab, now: center(previous), time: sampled, delta: .zero, dt: 1)
    }
    private mutating func startLaptopMotion(grab: Bool, now: CGPoint, time: Double, delta: CGPoint, dt: Double) -> [Action] {
        secondTap = false; lastTap = nil
        let start = center(origins)
        if grab {
            state = .dragging
            return [.position(start), .button(true), .position(now)]
        }
        // Touch and move: natural scroll under the finger.
        state = .scrolling; singleFingerScroll = true
        velocity = CGPoint(x: delta.x / dt, y: delta.y / dt); lastMotion = time
        return [.position(start), .scroll(CGPoint(x: now.x - start.x, y: now.y - start.y), phase: 1)]
    }
    mutating func hold(at time: Double) -> [Action] {
        guard canHoldToDrag, time - began >= 0.45 else { return [] }
        lastTap = nil; secondTap = false
        if mode == .laptop {
            // Laptop: a still hold arms a left-button drag. Lifting without moving right-clicks.
            state = .armed
            return []
        }
        state = .dragging
        return [.button(true)]
    }
    mutating func update(_ points: [Int: CGPoint], time: Double) -> [Action] {
        guard time.isFinite, points.values.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else {
            return cancel(waitForLift: true)
        }
        if points.count > 3 { return cancel(waitForLift: true) }
        if state == .threeFinger {
            if let travel = liveSwipeTravel, points.count != 3 || Set(points.keys) != Set(origins.keys) {
                // Any finger lifting or landing ends the live swipe; the Mac decides finish or cancel.
                liveSwipeTravel = nil; threeTapPending = nil
                state = points.isEmpty ? .idle : .waitingForLift
                previous = points
                return [.liveSwipe(travel, phase: 4)]
            }
            guard points.count == 3, Set(points.keys) == Set(origins.keys) else {
                let tap = time - began <= 0.35 && travel <= 10
                threeTapPending = tap ? center(origins) : nil
                state = points.isEmpty ? .idle : .waitingForLift
                previous = points
                if points.isEmpty, let point = threeTapPending {
                    threeTapPending = nil; return [.threeTap(point)]
                }
                return []
            }
            let start = center(origins), current = center(points)
            let dx = current.x - start.x, dy = current.y - start.y
            for (id, point) in points {
                if let origin = origins[id] { travel = max(travel, hypot(point.x - origin.x, point.y - origin.y)) }
            }
            previous = points
            if liveHorizontalSwipes {
                if let travel = liveSwipeTravel {
                    guard dx != travel else { return [] }
                    liveSwipeTravel = dx
                    return [.liveSwipe(dx, phase: 2)]
                }
                // Start once every finger has moved the same way horizontally.
                if abs(dx) >= 15, abs(dx) > abs(dy) * 1.3,
                   points.allSatisfy({ id, point in
                       guard let origin = origins[id] else { return false }
                       return (point.x - origin.x) * (dx > 0 ? 1 : -1) >= 8
                   }) {
                    liveSwipeTravel = dx; threeTapPending = nil; secondaryPending = false; lastTap = nil
                    return [.liveSwipe(dx, phase: 1)]
                }
            }
            // Require coherent travel from every contact, and a dominant axis.
            let horizontal = !liveHorizontalSwipes && abs(dx) > abs(dy) * 1.3
            let vertical = abs(dy) > abs(dx) * 1.3
            guard max(abs(dx), abs(dy)) >= 55, horizontal || vertical,
                  points.allSatisfy({ id, point in
                      guard let origin = origins[id] else { return false }
                      return horizontal ? (point.x - origin.x) * (dx > 0 ? 1 : -1) >= 30
                          : (point.y - origin.y) * (dy > 0 ? 1 : -1) >= 30
                  }) else { return [] }
            state = .waitingForLift; secondaryPending = false; lastTap = nil; threeTapPending = nil
            return [.swipe(horizontal ? (dx > 0 ? .right : .left) : (dy > 0 ? .down : .up))]
        }
        if points.count == 3, state != .waitingForLift {
            var actions: [Action] = []
            if state == .dragging { actions.append(.button(false)) }
            actions.append(.scroll(.zero, phase: 4))
            state = .threeFinger; origins = points; previous = points; began = time; travel = 0; threeTapPending = nil
            lastTap = nil; secondaryPending = false; secondTap = false
            return actions
        }
        if state == .waitingForLift {
            if points.isEmpty {
                let click = secondaryPending && time - began <= 0.35
                let tap = time - began <= 0.45 ? threeTapPending : nil
                state = .idle; previous = [:]; secondaryPending = false; threeTapPending = nil
                if let tap { return [.threeTap(tap)] }
                if click { return (mode == .laptop ? [.position(center(origins))] : []) + [.click(button: 2, count: 1)] }
                return []
            }
            for (id, point) in points {
                if let old = origins[id], hypot(point.x - old.x, point.y - old.y) > 10 { secondaryPending = false; threeTapPending = nil }
            }
            previous = points
            return []
        }
        if points.isEmpty {
            var actions: [Action] = []
            switch state {
            case .pointer:
                if travel <= 6, time - began <= 0.35 {
                    if mode == .laptop { actions.append(.position(secondTap ? doubleTapAnchor ?? center(previous) : center(previous))) }
                    actions.append(.click(button: 1, count: secondTap ? 2 : 1))
                    lastTap = secondTap ? nil : (center(previous), time)
                    tapNote = String(format: "tap count=%d travel=%.1fpt held=%.2fs", secondTap ? 2 : 1, travel, time - began)
                } else {
                    tapNote = String(format: "not a tap: travel=%.1fpt held=%.2fs (limits 6pt, 0.35s)", travel, time - began)
                    lastTap = nil
                    if mode == .trackpad, travel > 6, !secondTap, time - lastMotion < 0.075,
                       hypot(velocity.x, velocity.y) > 180 { actions.append(.pointerFling(velocity)) }
                }
            case .dragging: actions.append(.button(false)); lastTap = nil
            case .armed: actions = [.position(center(origins)), .click(button: 2, count: 1)]; lastTap = nil
            case .twoFinger:
                if travel <= 6, time - began <= 0.35 {
                    if mode == .laptop { actions.append(.position(center(origins))) }
                    actions.append(.click(button: 2, count: 1))
                }
            case .scrolling: actions = finishScroll(time: time)
            default: break
            }
            state = .idle; previous = [:]; origins = [:]; secondTap = false; singleFingerScroll = false
            return actions
        }
        if state == .idle {
            state = points.count == 1 ? .pointer : .twoFinger
            began = time; sampled = time; travel = 0; velocity = .zero; lastMotion = -.infinity
            origins = points; previous = points
            let point = center(points)
            secondTap = points.count == 1 && lastTap.map {
                time >= $0.time && time - $0.time <= doubleTapInterval && hypot(point.x - $0.point.x, point.y - $0.point.y) <= 30
            } == true
            if points.count == 1, !secondTap, let last = lastTap, time - last.time <= 1 {
                tapNote = String(format: "second touch not a double tap: gap=%.2fs distance=%.1fpt (limits %.2fs, 30pt)",
                                 time - last.time, hypot(point.x - last.point.x, point.y - last.point.y), doubleTapInterval)
            }
            doubleTapAnchor = secondTap ? lastTap?.point : nil
            if points.count == 1 { touchSequence += 1; grabHint = nil }
            lastTap = nil
            // A new contact stops any host-side scroll coast without a click.
            return [.scroll(.zero, phase: 4)] + (mode == .laptop && points.count == 1 ? [.position(point)] : [])
        }
        if points.count != previous.count || Set(points.keys) != Set(previous.keys) {
            if points.count == 2, state == .pointer || state == .dragging || state == .armed
                || (state == .scrolling && singleFingerScroll) {
                let actions: [Action] = state == .dragging ? [.button(false)]
                    : state == .scrolling ? [.scroll(.zero, phase: 3)] : []
                singleFingerScroll = false
                state = .twoFinger; began = time; origins = points; previous = points
                sampled = time; travel = 0; velocity = .zero; secondTap = false; lastTap = nil
                return actions
            }
            // Ignore the remaining finger until it lifts: never jump from scroll to pointer.
            let actions: [Action] = state == .scrolling ? finishScroll(time: time)
                : state == .dragging ? [.button(false)] : []
            secondaryPending = state == .twoFinger && travel <= 6 && time - began <= 0.35
            state = .waitingForLift; previous = points; origins = points; lastTap = nil
            return actions
        }
        for (id, point) in points {
            if let origin = origins[id] { travel = max(travel, hypot(point.x - origin.x, point.y - origin.y)) }
        }
        let now = center(points), old = center(previous)
        let delta = CGPoint(x: now.x - old.x, y: now.y - old.y)
        let previousContacts = previous
        previous = points
        let dt = min(0.05, max(0.004, time - sampled)); sampled = time
        if state == .pointer || state == .dragging || state == .armed {
            guard hypot(delta.x, delta.y) > 0 else { return [] }
            if mode == .laptop {
                if state == .dragging { return [.position(now)] }
                guard travel > 6 else { return [] }
                if state == .armed { return startLaptopMotion(grab: true, now: now, time: time, delta: delta, dt: dt) }
                if grabHint == nil, expectsGrabHint, time - began < Self.grabHintWait { return [] }
                return startLaptopMotion(grab: grabHint == true, now: now, time: time, delta: delta, dt: dt)
            }
            if state == .pointer, secondTap, travel > 6 {
                state = .dragging; secondTap = false
                return [.button(true), .move(delta)]
            }
            if state == .pointer {
                velocity = CGPoint(x: velocity.x * 0.35 + delta.x / dt * 0.65,
                                   y: velocity.y * 0.35 + delta.y / dt * 0.65)
                lastMotion = time
            }
            return [.move(delta)]
        }
        let offset = CGPoint(x: now.x - center(origins).x, y: now.y - center(origins).y)
        func span(_ contacts: [Int: CGPoint]) -> CGFloat {
            let values = Array(contacts.values)
            guard values.count == 2 else { return 0 }
            return hypot(values[0].x - values[1].x, values[0].y - values[1].y)
        }
        let initialSpan = span(origins), currentSpan = span(points)
        let previousSpan = span(previousContacts)
        if state == .twoFinger {
            let translation = hypot(offset.x, offset.y)
            let spread = abs(currentSpan - initialSpan)
            let ids = origins.keys.sorted()
            guard ids.count == 2, let a = origins[ids[0]], let b = origins[ids[1]],
                  let currentA = points[ids[0]], let currentB = points[ids[1]] else { return [] }
            let first = CGPoint(x: currentA.x - a.x, y: currentA.y - a.y)
            let second = CGPoint(x: currentB.x - b.x, y: currentB.y - b.y)
            let lengthA = hypot(first.x, first.y), lengthB = hypot(second.x, second.y)
            let coherence = (first.x * second.x + first.y * second.y) / max(1, lengthA * lengthB)
            let radialA = (first.x * (b.x - a.x) + first.y * (b.y - a.y)) / max(1, initialSpan)
            let radialB = (second.x * (b.x - a.x) + second.y * (b.y - a.y)) / max(1, initialSpan)
            let opposed = radialA * radialB < 0 && min(abs(radialA), abs(radialB)) >= 3
            // One late-moving finger is common at scroll start. Require a short
            // settling period plus opposed radial motion before choosing pinch.
            // Anchored-finger pinches are allowed with a longer settling period.
            let anchored = min(lengthA, lengthB) <= 4 && time - began >= 0.22
            if time - began >= 0.09, initialSpan >= 25,
               spread >= max(18, initialSpan * 0.12), spread > translation * (anchored ? 1.8 : 2),
               opposed || anchored {
                state = .pinching
                return [.zoom(max(2, currentSpan) / initialSpan, center: now)]
            }
            // Both fingers must agree on direction before scrolling commits.
            guard translation >= 9, min(lengthA, lengthB) >= 4,
                  coherence >= 0.7, translation > spread * 0.65 else { return [] }
            state = .scrolling
            velocity = CGPoint(x: delta.x / dt, y: delta.y / dt); lastMotion = time
            return (mode == .laptop ? [.position(center(origins))] : []) + [.scroll(offset, phase: 1)]
        }
        if state == .pinching {
            guard previousSpan > 1, currentSpan > 1 else { return [] }
            return [.zoom(currentSpan / previousSpan, center: now)]
        }
        guard state == .scrolling, hypot(delta.x, delta.y) > 0.001 else { return [] }
        velocity = CGPoint(x: velocity.x * 0.35 + delta.x / dt * 0.65,
                           y: velocity.y * 0.35 + delta.y / dt * 0.65)
        lastMotion = time
        return [.scroll(delta, phase: 2)]
    }
    private func finishScroll(time: Double) -> [Action] {
        var actions: [Action] = [.scroll(.zero, phase: 3)]
        if time - lastMotion < 0.15, hypot(velocity.x, velocity.y) > 50 {
            actions.append(.fling(CGPoint(x: min(6000, max(-6000, velocity.x)),
                                         y: min(6000, max(-6000, velocity.y)))))
        }
        return actions
    }
}

/// Deliberately short pointer glide, unlike the longer two-finger scroll coast.
struct TouchPointerCoast {
    private var velocity: CGPoint
    private var age = 0.0
    init(velocity: CGPoint) {
        let speed = hypot(velocity.x, velocity.y)
        let scale = speed > 1200 ? 1200 / speed : 1
        self.velocity = CGPoint(x: velocity.x * scale, y: velocity.y * scale)
    }
    mutating func step(dt: Double) -> CGPoint? {
        guard dt.isFinite, dt > 0, dt < 0.1, age < 0.28,
              hypot(velocity.x, velocity.y) > 12 else { return nil }
        let elapsed = min(dt, 0.28 - age)
        let decay = exp(-elapsed / 0.09)
        let delta = CGPoint(x: velocity.x * 0.09 * (1 - decay),
                            y: velocity.y * 0.09 * (1 - decay))
        velocity.x *= decay; velocity.y *= decay; age += elapsed
        return delta
    }
}


/// Pace keyboard-based zoom without building a queue of stale zoom commands.
struct AppZoomCadence {
    private var amount: CGFloat = 0
    private var lastStep = -Double.infinity
    mutating func add(_ factor: CGFloat) {
        guard factor.isFinite, factor > 0 else { return }
        let delta = log(factor)
        if delta * amount < 0 { amount = 0 } // Reversal cancels stale intent.
        amount = min(0.28, max(-0.28, amount + delta))
    }
    mutating func next(at time: Double) -> Int? {
        guard time.isFinite, time - lastStep >= 0.12, abs(amount) >= 0.14 else { return nil }
        let direction = amount > 0 ? 1 : -1
        amount -= CGFloat(direction) * 0.14; lastStep = time
        return direction
    }
    mutating func reset() { self = AppZoomCadence() }
}


/// Used by direct touches after the initial contact has been validated against the image.
enum TouchCoordinateMapper {
    static func normalized(_ point: CGPoint, in rect: CGRect) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite, rect.minX.isFinite, rect.minY.isFinite,
              rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { return nil }
        return CGPoint(x: min(1, max(0, (point.x - rect.minX) / rect.width)),
                       y: min(1, max(0, (point.y - rect.minY) / rect.height)))
    }
}

/// Once viewport panning claims three contacts, consume the remainder of the
/// sequence so lifting one finger cannot trigger remote scrolling or a swipe.
struct ZoomedViewportPan {
    private var ids: Set<Int>?
    private var previous: CGPoint?
    mutating func reset() { ids = nil; previous = nil }
    mutating func update(_ points: [Int: CGPoint], enabled: Bool) -> (consumed: Bool, began: Bool, delta: CGPoint) {
        if let ids {
            defer { if points.isEmpty { reset() } }
            guard enabled, Set(points.keys) == ids, let previous else {
                self.previous = nil; return (true, false, .zero)
            }
            let center = Self.center(points)
            self.previous = center
            return (true, false, CGPoint(x: center.x - previous.x, y: center.y - previous.y))
        }
        guard enabled, points.count == 3 else { return (false, false, .zero) }
        ids = Set(points.keys); previous = Self.center(points)
        return (true, true, .zero)
    }
    private static func center(_ points: [Int: CGPoint]) -> CGPoint {
        CGPoint(x: points.values.reduce(0) { $0 + $1.x } / CGFloat(points.count),
                y: points.values.reduce(0) { $0 + $1.y } / CGFloat(points.count))
    }
}
