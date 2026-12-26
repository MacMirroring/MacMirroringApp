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
    /// Fingers on the trackpad now.
    private var fingers = 0 {
        didSet {
            guard fingers != oldValue else { return }
            if fingers == 3 { freezePointer(true) } else if fingers == 0 { freezePointer(false) }
        }
    }
    /// Horizontal finger travel of the Spaces swipe being played on the Mac.
    private var liveSwipe: Double?
    private var pointerFrozen = false
    private var thaw: DispatchWorkItem?
    /// Three-finger drag would otherwise move this Mac's pointer during a swipe.
    private func freezePointer(_ freeze: Bool) {
        thaw?.cancel(); thaw = nil
        guard freeze != pointerFrozen else { return }
        pointerFrozen = freeze
        // A locked pointer is already held still.
        if monitor == nil { CGAssociateMouseAndMouseCursorPosition(freeze ? 0 : 1) }
        guard freeze else { return }
        // Never leave the pointer stuck if the lift is missed.
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.resetTrackpadSwipe() } }
        thaw = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }
    private func sendLiveSwipe(_ phase: Int) {
        guard let liveSwipe else { return }
        // About two thirds of the trackpad crosses one Space.
        session?.input(RemoteInput(kind: "dockSwipe", x: liveSwipe * 1.5, code: phase))
        if phase == 4 || phase == 8 { self.liveSwipe = nil }
    }
    /// macOS turns three fingers into a mouse drag; that press is kept from the remote Mac.
    private var swallowingPress = false
    private func swallows(_ event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown: swallowingPress = fingers == 3 && session?.threeFingerSwipes == true
        case .leftMouseDragged: break
        case .leftMouseUp:
            defer { swallowingPress = false }
            return swallowingPress
        default: return false
        }
        return swallowingPress
    }
    private var previousContentAspectRatio: NSSize?
    private var fittedRatio: CGFloat?
    private var lastCaptureEscape: TimeInterval?
    private var swallowEscapeRelease = false
    private var cursor = NSCursor.arrow
    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }

    func setRemoteCursor(_ data: Data) {
        guard let next = remoteCursor(from: data) else { return }
        cursor = next
        capturedPointer.image = next.image
        if monitor != nil { updateCapturedPointer(); return }
        window?.invalidateCursorRects(for: self)
        guard let window, window.isKeyWindow else { return }
        let location = window.mouseLocationOutsideOfEventStream
        if contentRect.contains(convert(location, from: nil)),
           window.contentView?.hitTest(location) === self { next.set() }
    }
    override func resetCursorRects() {
        addCursorRect(contentRect.intersection(bounds), cursor: cursor)
    }

    override func layout() {
        super.layout()
        window?.invalidateCursorRects(for: self)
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
        registerForDraggedTypes([.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) })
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
        if swallows(event) { return }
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
        let rect = contentRect, arrow = cursor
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
    override func mouseDragged(with event: NSEvent) {
        if swallows(event) { return }
        if !carryOut(event) { move(event) }
    }
    /// Turns a drag of remote files into a drag on this Mac once it reaches the edge.
    private func carryOut(_ event: NSEvent) -> Bool {
        guard let session, session.remoteDrag != nil, let window else { return false }
        let point = convert(event.locationInWindow, from: nil)
        guard dragLeavesViewer(point, video: contentRect.intersection(bounds), bounds: bounds,
                               fullScreen: window.styleMask.contains(.fullScreen)),
              let drag = session.takeRemoteDrag() else { return false }
        beginDraggingSession(with: drag.draggingItems(at: point), event: event, source: self)
        return true
    }
    override func rightMouseDragged(with event: NSEvent) { move(event) }
    override func otherMouseDragged(with event: NSEvent) { move(event) }
    override func mouseDown(with event: NSEvent) {
        if swallows(event) { return }
        session?.forgetRemoteDrag(); button(event, down: true)
    }
    override func mouseUp(with event: NSEvent) {
        if swallows(event) { return }
        session?.forgetRemoteDrag(); button(event, down: false)
    }
    override func rightMouseDown(with event: NSEvent) { button(event, down: true) }
    override func rightMouseUp(with event: NSEvent) { button(event, down: false) }
    override func otherMouseDown(with event: NSEvent) { button(event, down: true) }
    override func otherMouseUp(with event: NSEvent) { button(event, down: false) }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dragOver(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dragOver(sender) }
    private func dragOver(_ sender: NSDraggingInfo) -> NSDragOperation {
        // Files carried out of this window are not dropped back into it.
        guard sender.draggingSource as? DesktopCanvas !== self, let session, session.canUpload, monitor == nil,
              let point = normalizedDropPoint(convert(sender.draggingLocation, from: nil), in: contentRect) else { return [] }
        // The remote pointer follows the drag so the drop target is visible.
        session.input(RemoteInput(kind: "move", x: point.x, y: point.y))
        return .copy
    }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard sender.draggingSource as? DesktopCanvas !== self, let session,
              let point = normalizedDropPoint(convert(sender.draggingLocation, from: nil), in: contentRect) else { return false }
        let board = sender.draggingPasteboard
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ViewerDrop-" + UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return false }
        let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty {
            // Screenshot thumbnails delete their file soon after the drag, so work from a copy.
            let copies = files.enumerated().compactMap { index, file -> URL? in
                let folder = directory.appendingPathComponent("\(index)", isDirectory: true)
                let copy = folder.appendingPathComponent(file.lastPathComponent)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                return (try? FileManager.default.copyItem(at: file, to: copy)) == nil ? nil : copy
            }
            guard copies.count == files.count else {
                try? FileManager.default.removeItem(at: directory)
                session.notice = "Could not read the dropped file."; return false
            }
            session.drop(copies, at: point, removing: directory)
            return true
        }
        let promises = board.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        guard !promises.isEmpty else { try? FileManager.default.removeItem(at: directory); return false }
        let expected = promises.reduce(0) { $0 + max(1, $1.fileTypes.count) }
        var received: [URL] = [], finished = 0
        for promise in promises {
            promise.receivePromisedFiles(atDestination: directory, options: [:], operationQueue: .main) { url, error in
                MainActor.assumeIsolated {
                    finished += 1
                    if error == nil { received.append(url) }
                    guard finished == expected else { return }
                    if received.isEmpty {
                        try? FileManager.default.removeItem(at: directory)
                        session.notice = "Could not read the dropped file."
                    } else { session.drop(received, at: point, removing: directory) }
                }
            }
        }
        return true
    }
    override func touchesBegan(with event: NSEvent) { trackTouches(event, beginning: true) }
    override func touchesMoved(with event: NSEvent) { trackTouches(event) }
    override func touchesEnded(with event: NSEvent) { trackTouches(event) }
    override func touchesCancelled(with event: NSEvent) { resetTrackpadSwipe() }

    private func resetTrackpadSwipe() {
        sendLiveSwipe(8)
        fingers = 0
        swipeStart = nil; swipeEnd = nil
        rejectSwipeUntilLift = false; suppressFingerScroll = false
    }

    private func trackTouches(_ event: NSEvent, beginning: Bool = false) {
        guard window?.isKeyWindow == true, let session, session.connected, session.threeFingerSwipes else {
            resetTrackpadSwipe(); return
        }
        let touches = event.touches(matching: .touching, in: self).filter { $0.type == .indirect }
        fingers = touches.count
        if touches.count > 3 || (beginning && swipeStart != nil) {
            sendLiveSwipe(8)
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
            if let start = swipeStart, session.canDockSwipe {
                let x = centroid.x - start.x, y = centroid.y - start.y
                if liveSwipe != nil {
                    liveSwipe = x; sendLiveSwipe(2)
                } else if abs(x) >= 0.025, abs(x) > 1.3 * abs(y) {
                    liveSwipe = x; sendLiveSwipe(1)
                }
            }
        } else if let start = swipeStart, let end = swipeEnd, touches.count < 3 {
            swipeStart = nil; swipeEnd = nil; rejectSwipeUntilLift = true
            if liveSwipe != nil {
                sendLiveSwipe(4)
            } else if event.timestamp - swipeStartTime <= 0.9, let direction = RemoteTrackpadSwipe(from: start, to: end) {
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

extension DesktopCanvas: NSDraggingSource {
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
}

extension Notification.Name { static let desktopControls = Notification.Name("MacMirroringViewer.controls") }

private let keyCodes: [UInt16: Int] = [
    0: 4, 11: 5, 8: 6, 2: 7, 14: 8, 3: 9, 5: 10, 4: 11, 34: 12, 38: 13, 40: 14, 37: 15, 46: 16, 45: 17, 31: 18, 35: 19, 12: 20, 15: 21, 1: 22, 17: 23, 32: 24, 9: 25, 13: 26, 7: 27, 16: 28, 6: 29, 18: 30, 19: 31, 20: 32, 21: 33, 23: 34, 22: 35, 26: 36, 28: 37, 25: 38, 29: 39, 36: 40, 53: 41, 51: 42, 48: 43, 49: 44, 27: 45, 24: 46, 33: 47, 30: 48, 42: 49, 41: 51, 39: 52, 50: 53, 43: 54, 47: 55, 44: 56, 57: 57, 122: 58, 120: 59, 99: 60, 118: 61, 96: 62, 97: 63, 98: 64, 100: 65, 101: 66, 109: 67, 103: 68, 111: 69, 114: 73, 115: 74, 116: 75, 117: 76, 119: 77, 121: 78, 124: 79, 123: 80, 125: 81, 126: 82, 59: 224, 56: 225, 58: 226, 55: 227, 62: 228, 60: 229, 61: 230, 54: 231, 63: 255
]
