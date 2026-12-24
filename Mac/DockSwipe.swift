import CoreGraphics
import Foundation

/// Plays a three-finger Spaces swipe live by posting the Dock's own swipe gesture events, so the
/// desktops follow the fingers and moving back cancels. Undocumented: the values come from Apple's
/// open-source IOHIDFamily headers (IOHIDFamily-1633) and every symbol is checked at runtime.
/// If anything is missing, `isAvailable` is false and the iPad keeps using keyboard shortcuts.
final class DockSwipe {
    // IOHIDEventTypes.h / IOHIDEventFieldDefs.h: a field is (event type << 16) | index.
    private static let typeDockSwipe: UInt32 = 23
    private static let typeVelocity: UInt32 = 9
    private static let fieldMotion = UInt32(23 << 16 | 1)
    private static let fieldProgress = UInt32(23 << 16 | 2)
    private static let fieldFlavor = UInt32(23 << 16 | 5)
    private static let fieldVelocityX = UInt32(9 << 16 | 0)
    private static let fieldVelocityY = UInt32(9 << 16 | 1)
    private static let fieldVelocityZ = UInt32(9 << 16 | 2)
    private static let motionHorizontal = 1      // kIOHIDGestureMotionHorizontalX
    private static let flavorDockPrimary = 3     // kIOHIDGestureFlavorDockPrimary
    private static let phaseShift: UInt32 = 24   // kIOHIDEventEventOptionPhaseShift
    static let began = 1, changed = 2, ended = 4, cancelled = 8
    /// Progress per full iPad-width swipe, and its direction. Tuned on the device; see the log line.
    static var gain = 1.0
    static var direction = 1.0

    private typealias Create = @convention(c) (CFAllocator?, UInt32, UInt64, UInt32) -> Unmanaged<CFTypeRef>?
    private typealias SetInteger = @convention(c) (CFTypeRef, UInt32, Int) -> Void
    private typealias SetFloat = @convention(c) (CFTypeRef, UInt32, Double) -> Void
    private typealias Append = @convention(c) (CFTypeRef, CFTypeRef, UInt32) -> Void
    private typealias Attach = @convention(c) (CGEvent, CFTypeRef) -> Void
    private typealias SetType = @convention(c) (CGEvent, UInt32) -> Void
    private struct API {
        let create: Create, setInteger: SetInteger, setFloat: SetFloat, append: Append, attach: Attach, setType: SetType
    }
    private static let api: API? = {
        guard let iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY),
              let skylight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let graphics = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let create = dlsym(iokit, "IOHIDEventCreate"), let setInteger = dlsym(iokit, "IOHIDEventSetIntegerValue"),
              let setFloat = dlsym(iokit, "IOHIDEventSetFloatValue"), let append = dlsym(iokit, "IOHIDEventAppendEvent"),
              let attach = dlsym(skylight, "SLEventSetIOHIDEvent"), let setType = dlsym(graphics, "CGEventSetType")
        else { return nil }
        return API(create: unsafeBitCast(create, to: Create.self), setInteger: unsafeBitCast(setInteger, to: SetInteger.self),
                   setFloat: unsafeBitCast(setFloat, to: SetFloat.self), append: unsafeBitCast(append, to: Append.self),
                   attach: unsafeBitCast(attach, to: Attach.self), setType: unsafeBitCast(setType, to: SetType.self))
    }()
    static var isAvailable: Bool { api != nil }

    private let post: (CGEvent) -> Void
    private var active = false
    private var progress = 0.0
    private var lastDelta = 0.0
    private var watchdog: DispatchWorkItem?
    private var reposts: [DispatchWorkItem] = []
    init(post: @escaping (CGEvent) -> Void) { self.post = post }

    /// `travel` is the horizontal finger travel as a fraction of the iPad's width. Main thread only.
    func receive(phase: Int, travel: Double) {
        guard Self.isAvailable, travel.isFinite else { return }
        let value = max(-4, min(4, travel * Self.gain * Self.direction))
        switch phase {
        case Self.began:
            if active { finish(asked: Self.cancelled) }
            for item in reposts { item.cancel() }; reposts.removeAll()
            active = true; progress = value; lastDelta = value
            send(phase: Self.began)
            HostLog.write(String(format: "Dock swipe: began, progress %.3f", value))
        case Self.changed:
            guard active, value != progress else { return }
            lastDelta = value - progress; progress = value
            send(phase: Self.changed)
        case Self.ended, Self.cancelled:
            guard active else { return }
            finish(asked: phase)
        default: return
        }
        armWatchdog()
    }
    /// Ends a swipe the iPad can no longer finish (disconnect, release, lost input).
    func cancelIfActive() { if active { finish(asked: Self.cancelled) } }

    private func finish(asked: Int) {
        // Like a trackpad: still moving toward the swipe's direction finishes it; moving back cancels.
        let phase = asked == Self.ended && lastDelta != 0 && (lastDelta > 0) == (progress > 0) ? Self.ended : Self.cancelled
        let exitSpeed = lastDelta * 100
        let event = make(phase: phase, exitSpeed: exitSpeed)
        if let event { post(event) }
        HostLog.write(String(format: "Dock swipe: %@, progress %.3f, last step %.3f", phase == Self.ended ? "finished" : "cancelled", progress, lastDelta))
        active = false; watchdog?.cancel(); watchdog = nil
        // The Dock can miss a single end event; repeat it like Mac Mouse Fix does.
        guard let event else { return }
        for delay in [0.2, 0.5] {
            let item = DispatchWorkItem { [weak self] in self?.post(event) }
            reposts.append(item)
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        }
    }
    private func armWatchdog() {
        watchdog?.cancel(); watchdog = nil
        guard active else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.active else { return }
            HostLog.write("Dock swipe: no update for 1 s, cancelling")
            self.finish(asked: Self.cancelled)
        }
        watchdog = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: item)
    }
    private func send(phase: Int) { if let event = make(phase: phase, exitSpeed: nil) { post(event) } }
    private func make(phase: Int, exitSpeed: Double?) -> CGEvent? {
        guard let api = Self.api, let event = CGEvent(source: nil),
              let hid = api.create(kCFAllocatorDefault, Self.typeDockSwipe, mach_absolute_time(), UInt32(phase) << Self.phaseShift)?.takeRetainedValue()
        else { return nil }
        api.setInteger(hid, Self.fieldMotion, Self.motionHorizontal)
        api.setInteger(hid, Self.fieldFlavor, Self.flavorDockPrimary)
        api.setFloat(hid, Self.fieldProgress, progress)
        if let exitSpeed, let velocity = api.create(kCFAllocatorDefault, Self.typeVelocity, mach_absolute_time(), 0)?.takeRetainedValue() {
            api.setFloat(velocity, Self.fieldVelocityX, exitSpeed)
            api.setFloat(velocity, Self.fieldVelocityY, exitSpeed)
            api.setFloat(velocity, Self.fieldVelocityZ, 0)
            api.append(hid, velocity, 0)
        }
        api.setType(event, 30)
        api.attach(event, hid)
        return event
    }
}
