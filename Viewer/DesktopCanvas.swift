import AppKit
import SwiftUI

struct DesktopSurface: NSViewRepresentable {
    @ObservedObject var session: DesktopSession
    func makeNSView(context: Context) -> DesktopCanvas {
        let canvas = DesktopCanvas(frame: .zero)
        canvas.session = session; session.canvas = canvas
        return canvas
    }
    func updateNSView(_ canvas: DesktopCanvas, context: Context) {}
    static func dismantleNSView(_ canvas: DesktopCanvas, coordinator: ()) {
        canvas.stopCapture(); canvas.restoreWindowAspect()
    }
}

final class DesktopCanvas: RemoteVideoView {
    weak var session: DesktopSession?
    private final class PointerImageView: NSImageView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
    private lazy var capturedPointer: NSImageView = {
        let view = PointerImageView(frame: .zero)
        view.image = NSCursor.arrow.image
        view.imageScaling = .scaleNone
        view.isHidden = true
        addSubview(view, positioned: .above, relativeTo: nil)
        return view
    }()
    private var tracking: NSTrackingArea?
    private var monitor: Any?
    private var keyboardMonitor: Any?
    private var consumedCommandKeys: Set<UInt16> = []
    private var focusObserver: NSObjectProtocol?
    private var lastPosition = CGPoint(x: 0.5, y: 0.5)
    private var magnification = 0.0
    private var swipeStart: CGPoint?
    private var swipeEnd: CGPoint?
    private var swipeStartTime: TimeInterval = 0
    private var rejectSwipeUntilLift = false
    private var suppressFingerScroll = false
    private var previousContentAspectRatio: NSSize?
    private var fittedRatio: CGFloat?
    private var lastCaptureEscape: TimeInterval?
    private var swallowEscapeRelease = false
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        if monitor != nil { updateCapturedPointer() }
    }
    override func configure(_ data: Data) {
        super.configure(data)
        guard format != nil else { return }
        fitWindowToVideo()
    }

    private func fitWindowToVideo() {
        guard let window, let screen = window.screen,
              !window.styleMask.contains(.fullScreen), videoSize.width > 0, videoSize.height > 0 else { return }
        let aspect = videoSize.width / videoSize.height
        // Encoder tiers can differ by a fraction of a percent after rounding.
        if let fittedRatio, abs(fittedRatio - aspect) < 0.01 { return }
        fittedRatio = aspect
        if previousContentAspectRatio == nil { previousContentAspectRatio = window.contentAspectRatio }
        window.contentAspectRatio = NSSize(width: aspect, height: 1)
        let visible = screen.visibleFrame
        let available = window.contentRect(forFrameRect: visible)
        let current = window.contentRect(forFrameRect: window.frame)
        let minimum = window.contentMinSize
        let height = min(available.height, available.width / aspect,
                         max(current.height, current.width / aspect, minimum.height, minimum.width / aspect))
        guard height > 0 else { return }
        var target = window.frameRect(forContentRect: NSRect(x: 0, y: 0, width: height * aspect, height: height))
        target.origin.x = min(visible.maxX - target.width, max(visible.minX, window.frame.midX - target.width / 2))
        target.origin.y = min(visible.maxY - target.height, max(visible.minY, window.frame.midY - target.height / 2))
        window.setFrame(target, display: true)
    }

    func restoreWindowAspect() {
        if let previousContentAspectRatio { window?.contentAspectRatio = previousContentAspectRatio }
        previousContentAspectRatio = nil
        fittedRatio = nil
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let region = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInKeyWindow, .mouseMoved], owner: self)
        addTrackingArea(region); tracking = region
    }
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stopCapture(); restoreWindowAspect()
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor); self.keyboardMonitor = nil }
        if let focusObserver { NotificationCenter.default.removeObserver(focusObserver); self.focusObserver = nil }
        super.viewWillMove(toWindow: newWindow)
        if let newWindow {
            keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
                guard let self, event.window === self.window else { return event }
                if event.type == .keyUp {
                    return self.consumedCommandKeys.remove(event.keyCode) == nil ? event : nil
                }
                if !event.isARepeat { self.consumedCommandKeys.remove(event.keyCode) }
                guard self.window?.firstResponder === self,
                      event.modifierFlags.contains(.command) else { return event }
                guard self.handleCommand(event) else { return event }
                self.consumedCommandKeys.insert(event.keyCode)
                return nil
            }
            focusObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                object: newWindow, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.stopCapture() } }
        }
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        allowedTouchTypes = [.indirect]
        window?.acceptsMouseMovedEvents = true
        window?.makeFirstResponder(self)
        if format != nil { fitWindowToVideo() }
    }
    func toggleCapture() {
        guard let session else { return }
        if monitor != nil { stopCapture(); return }
        guard window?.isKeyWindow == true else { return }
        window?.makeFirstResponder(self)
        guard CGAssociateMouseAndMouseCursorPosition(0) == .success else {
            session.notice = "macOS refused pointer capture."; return
        }
        NSCursor.hide(); session.locked = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp, .scrollWheel]) { [weak self] event in
            self?.handleCaptured(event)
            return nil
        }
        updateCapturedPointer()
        sendPointer(modifiers: NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue)
    }
    func stopCapture() {
        lastCaptureEscape = nil
        resetTrackpadSwipe()
        if let monitor {
            NSEvent.removeMonitor(monitor); self.monitor = nil
            capturedPointer.isHidden = true
            CGAssociateMouseAndMouseCursorPosition(1); NSCursor.unhide()
        }
        session?.locked = false; session?.input(RemoteInput(kind: "release"))
    }
    override func resignFirstResponder() -> Bool { stopCapture(); return super.resignFirstResponder() }
    private func handleCaptured(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let rect = contentRect
            guard rect.width > 0, rect.height > 0 else { return }
            let edge = CGFloat(1).nextDown
            lastPosition.x = min(edge, max(0, lastPosition.x + event.deltaX / rect.width))
            lastPosition.y = min(edge, max(0, lastPosition.y + event.deltaY / rect.height))
            updateCapturedPointer()
            sendPointer(modifiers: flags(event))
        case .scrollWheel: scrollWheel(with: event)
        default: button(event, down: [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type), position: false)
        }
    }
    private func flags(_ event: NSEvent) -> UInt { event.modifierFlags.intersection(.deviceIndependentFlagsMask).rawValue }
    private func move(_ event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil), rect = contentRect
        guard rect.width > 0, rect.height > 0 else { return }
        // Keep pointer events inside the remote display, including when the
        // letterboxed canvas extends beyond its video edge.
        let farEdge = CGFloat(1).nextDown
        lastPosition = CGPoint(x: min(farEdge, max(0, (point.x - rect.minX) / rect.width)),
                               y: min(farEdge, max(0, (point.y - rect.minY) / rect.height)))
        sendPointer(modifiers: flags(event))
    }
    private func sendPointer(modifiers: UInt) {
        session?.input(RemoteInput(kind: "move", x: lastPosition.x, y: lastPosition.y, modifiers: modifiers))
    }
    private func updateCapturedPointer() {
        let rect = contentRect, arrow = NSCursor.arrow
        capturedPointer.frame = CGRect(
            origin: CGPoint(x: rect.minX + lastPosition.x * rect.width - arrow.hotSpot.x,
                            y: rect.minY + lastPosition.y * rect.height - arrow.hotSpot.y),
            size: arrow.image.size
        )
        capturedPointer.isHidden = false
    }
    private func button(_ event: NSEvent, down: Bool, position: Bool = true) {
        if down { window?.makeFirstResponder(self) }
        if position { move(event) }
        session?.input(RemoteInput(kind: "button", code: event.buttonNumber + 1, down: down, modifiers: flags(event)))
    }
    override func mouseMoved(with event: NSEvent) { move(event) }
    override func mouseDragged(with event: NSEvent) { move(event) }
    override func rightMouseDragged(with event: NSEvent) { move(event) }
    override func otherMouseDragged(with event: NSEvent) { move(event) }
    override func mouseDown(with event: NSEvent) { button(event, down: true) }
    override func mouseUp(with event: NSEvent) { button(event, down: false) }
    override func rightMouseDown(with event: NSEvent) { button(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { button(event, down: false) }
    override func otherMouseDown(with event: NSEvent) { button(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { button(event, down: false) }
    override func touchesBegan(with event: NSEvent) { trackTouches(event, beginning: true) }
    override func touchesMoved(with event: NSEvent) { trackTouches(event) }
    override func touchesEnded(with event: NSEvent) { trackTouches(event) }
    override func touchesCancelled(with event: NSEvent) { resetTrackpadSwipe() }

    private func resetTrackpadSwipe() {
        swipeStart = nil; swipeEnd = nil
        rejectSwipeUntilLift = false; suppressFingerScroll = false
    }

    private func trackTouches(_ event: NSEvent, beginning: Bool = false) {
        guard window?.isKeyWindow == true, let session, session.connected, session.threeFingerSwipes else {
            resetTrackpadSwipe(); return
        }
        let touches = event.touches(matching: .touching, in: self).filter { $0.type == .indirect }
        if touches.count > 3 || (beginning && swipeStart != nil) {
            rejectSwipeUntilLift = true
            swipeStart = nil; swipeEnd = nil
        } else if !rejectSwipeUntilLift && touches.count == 3 {
            let centroid = touches.reduce(CGPoint.zero) { sum, touch in
                CGPoint(x: sum.x + touch.normalizedPosition.x / 3,
                        y: sum.y + touch.normalizedPosition.y / 3)
            }
            if swipeStart == nil {
                swipeStart = centroid; swipeStartTime = event.timestamp
            }
            swipeEnd = centroid
            suppressFingerScroll = true
        } else if let start = swipeStart, let end = swipeEnd, touches.count < 3 {
            swipeStart = nil; swipeEnd = nil; rejectSwipeUntilLift = true
            if event.timestamp - swipeStartTime <= 0.9, let direction = RemoteTrackpadSwipe(from: start, to: end) {
                session.trackpadSwipe(direction)
            }
        }
        if touches.isEmpty { resetTrackpadSwipe() }
    }

    override func scrollWheel(with event: NSEvent) {
        if session?.threeFingerSwipes == true, suppressFingerScroll, event.hasPreciseScrollingDeltas,
           !event.phase.contains(.ended), !event.phase.contains(.cancelled) { return }
        if viewportIsZoomed, event.modifierFlags.contains(.option) {
            panViewport(by: CGPoint(x: event.scrollingDeltaX, y: -event.scrollingDeltaY))
            return
        }
        let phase = event.phase
        let precise = event.hasPreciseScrollingDeltas
        let reverse = precise ? session?.reverseTrackpad == true : session?.reverseMouse == true
        let scale: Double = (precise ? 1 : 12) * (reverse ? -1 : 1)
        session?.input(RemoteInput(kind: precise ? "trackpadScroll" : "scroll",
            x: event.scrollingDeltaX * scale, y: event.scrollingDeltaY * scale,
            code: phase.contains(.began) ? 1 : phase.contains(.ended) ? 3 : phase.contains(.cancelled) ? 4 : 2,
            modifiers: flags(event)))
    }
    override func magnify(with event: NSEvent) {
        if session?.zoomInsideApp == true {
            magnification += event.magnification
            if abs(magnification) >= 0.12 {
                let code = magnification > 0 ? 46 : 45
                session?.input(RemoteInput(kind: "key", code: code, down: true, modifiers: 1 << 20))
                session?.input(RemoteInput(kind: "key", code: code, modifiers: 1 << 20))
                magnification = 0
            }
            if event.phase.contains(.ended) || event.phase.contains(.cancelled) { magnification = 0 }
        } else { zoomViewport(by: 1 + event.magnification, around: convert(event.locationInWindow, from: nil)) }
    }
    override func keyDown(with event: NSEvent) {
        guard !event.isARepeat else { return }
        if event.keyCode == 53 {
            swallowEscapeRelease = false
            if monitor != nil {
                if let previous = lastCaptureEscape, event.timestamp - previous <= 0.35 {
                    swallowEscapeRelease = true
                    stopCapture()
                    return
                }
                lastCaptureEscape = event.timestamp
            }
        } else {
            lastCaptureEscape = nil
        }
        key(event, down: true)
    }
    override func keyUp(with event: NSEvent) {
        if event.keyCode == 53, swallowEscapeRelease {
            swallowEscapeRelease = false
            return
        }
        key(event, down: false)
    }
    private func handleCommand(_ event: NSEvent) -> Bool {
        guard let code = keyCodes[event.keyCode] else { return false }
        guard !event.isARepeat else { return true }
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods == [.command, .shift], event.charactersIgnoringModifiers?.lowercased() == "m" {
            NotificationCenter.default.post(name: .desktopControls, object: nil); return true
        }
        // AppKit can consume the physical key-up for a key equivalent. Send
        // both edges so the remote repeat timer never waits for that key-up.
        let quitRemap = mods == [.command, .option] && event.charactersIgnoringModifiers?.lowercased() == "q"
        session?.desktopShortcut(code, flags: quitRemap ? 1 << 20 : flags(event))
        return true
    }
    override func flagsChanged(with event: NSEvent) {
        guard let code = keyCodes[event.keyCode], code >= 224 || code == 57 else { return }
        let masks: [Int: UInt] = [224: 1, 225: 2, 226: 32, 227: 8, 228: 8192, 229: 4, 230: 64, 231: 16, 57: 1 << 16]
        let down = (masks[code] ?? 0) & event.modifierFlags.rawValue != 0
        key(event, down: down)
    }
    private func key(_ event: NSEvent, down: Bool) {
        guard let code = keyCodes[event.keyCode] else { return }
        session?.input(RemoteInput(kind: "key", code: code, down: down, modifiers: flags(event)))
    }

    func screenshotWindow() {
        let x = min(1, max(0, lastPosition.x)), y = min(1, max(0, lastPosition.y))
        if let data = try? JSONEncoder().encode(RemoteInput(kind: "move", x: x, y: y)) { session?.send(114, data) }
    }
}

extension Notification.Name { static let desktopControls = Notification.Name("MacMirroringViewer.controls") }

private let keyCodes: [UInt16: Int] = [
    0: 4, 11: 5, 8: 6, 2: 7, 14: 8, 3: 9, 5: 10, 4: 11, 34: 12, 38: 13, 40: 14, 37: 15, 46: 16, 45: 17, 31: 18, 35: 19, 12: 20, 15: 21, 1: 22, 17: 23, 32: 24, 9: 25, 13: 26, 7: 27, 16: 28, 6: 29, 18: 30, 19: 31, 20: 32, 21: 33, 23: 34, 22: 35, 26: 36, 28: 37, 25: 38, 29: 39, 36: 40, 53: 41, 51: 42, 48: 43, 49: 44, 27: 45, 24: 46, 33: 47, 30: 48, 42: 49, 41: 51, 39: 52, 50: 53, 43: 54, 47: 55, 44: 56, 57: 57, 122: 58, 120: 59, 99: 60, 118: 61, 96: 62, 97: 63, 98: 64, 100: 65, 101: 66, 109: 67, 103: 68, 111: 69, 114: 73, 115: 74, 116: 75, 117: 76, 119: 77, 121: 78, 124: 79, 123: 80, 125: 81, 126: 82, 59: 224, 56: 225, 58: 226, 55: 227, 62: 228, 60: 229, 61: 230, 54: 231, 63: 255
]
