import UIKit
import GameController
import SwiftUI

final class InputVideoView: RemoteVideoView, UIPointerInteractionDelegate {
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    weak var controller: CanvasController?
    let directPencilField = DirectPencilField()
    let pencilTools = PencilTextToolsBubble()
    private lazy var directScribble = UIIndirectScribbleInteraction(delegate: directPencilField)
    private lazy var hardwarePointerInteraction = UIPointerInteraction(delegate: self)
    var hidesPointerForDirectTouch = false {
        didSet {
            guard oldValue != hidesPointerForDirectTouch else { return }
            updateCursor(); hardwarePointerInteraction.invalidate()
        }
    }
    func pointerInteraction(_ interaction: UIPointerInteraction, regionFor request: UIPointerRegionRequest,
                            defaultRegion: UIPointerRegion) -> UIPointerRegion? {
        UIPointerRegion(rect: bounds)
    }
    func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? {
        hidesPointerForDirectTouch ? .hidden() : nil
    }
    private let cursor = CAShapeLayer()
    private let pencilFeedback = CALayer()
    private var pencilFeedbackVisible = false
    private let pencilDot = CAShapeLayer()
    private let pencilShadow = CALayer()
    /// A cached tapered Gaussian footprint. Hover only transforms this texture;
    /// no blur passes or per-frame bitmap allocations are needed.
    private static let pencilShadowImage: CGImage? = {
        let width = 512, height = 192
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue), let data = context.data else { return nil }
        let pixels = data.assumingMemoryBound(to: UInt8.self)
        for x in 0..<width {
            let t = Double(x) / Double(width - 1)
            let sigma = 0.018 + 0.22 * t
            let fade = pow(1 - t, 1.35) * (1 - exp(-t * 50))
            for y in 0..<height {
                let cross = (Double(y) + 0.5) / Double(height) - 0.5
                let alpha = 0.065 * fade * exp(-(cross * cross) / (2 * sigma * sigma))
                let index = (y * width + x) * 4
                pixels[index] = 0; pixels[index + 1] = 0; pixels[index + 2] = 0
                pixels[index + 3] = UInt8(min(255, max(0, alpha * 255)))
            }
        }
        return context.makeImage()
    }()
    private var pencilPose: (point: CGPoint, distance: CGFloat, altitude: CGFloat, azimuth: CGFloat)?
    private var cursorHotspot = CGPoint.zero
    private var cursorData: Data?
    override func configureCursor(_ data: Data) {
        guard cursorData != data, data.count <= 262_144,
              let native = try? JSONDecoder().decode(NativeCursor.self, from: data),
              native.width.isFinite, native.height.isFinite, native.hotX.isFinite, native.hotY.isFinite,
              native.width > 0, native.width <= 128, native.height > 0, native.height <= 128,
              let image = UIImage(data: native.png) else { return }
        CATransaction.begin(); CATransaction.setDisableActions(true)
        cursorData = data; cursor.path = nil; cursor.contents = image.cgImage
        cursor.bounds = CGRect(x: 0, y: 0, width: native.width, height: native.height)
        cursor.anchorPoint = .zero; cursor.contentsScale = image.scale
        cursorHotspot = CGPoint(x: native.hotX, y: native.hotY)
        updateCursor()
        CATransaction.commit()
    }
    var cursorPoint = CGPoint(x: 0.5, y: 0.5)
    var showsTouchCursor = false { didSet { updateCursor() } }
    var showsPencilCursor = false { didSet { updateCursor() } }
    var showsLockedCursor = false { didSet { setNeedsLayout() } }
    var showsRelativeMouseCursor = false { didSet { if oldValue != showsRelativeMouseCursor { setNeedsLayout() } } }
    override init(frame: CGRect) {
        super.init(frame: frame)
        isMultipleTouchEnabled = true
        addInteraction(hardwarePointerInteraction)
        addInteraction(directScribble)
        let path = UIBezierPath()
        path.move(to: .zero); path.addLine(to: CGPoint(x: 0, y: 22))
        path.addLine(to: CGPoint(x: 6, y: 16)); path.addLine(to: CGPoint(x: 11, y: 26))
        path.addLine(to: CGPoint(x: 15, y: 24)); path.addLine(to: CGPoint(x: 10, y: 14))
        path.addLine(to: CGPoint(x: 19, y: 14)); path.close()
        cursor.path = path.cgPath; cursor.fillColor = UIColor.black.cgColor
        cursor.strokeColor = UIColor.white.cgColor; cursor.lineWidth = 1.5
        cursor.zPosition = 100; cursor.isHidden = true; layer.addSublayer(cursor)
        pencilFeedback.zPosition = 101; pencilFeedback.opacity = 0
        layer.addSublayer(pencilFeedback)
        pencilShadow.zPosition = 0
        pencilShadow.contents = Self.pencilShadowImage
        pencilShadow.contentsGravity = .resize
        pencilShadow.minificationFilter = .linear; pencilShadow.magnificationFilter = .linear
        pencilShadow.anchorPoint = CGPoint(x: 0, y: 0.5)
        pencilFeedback.addSublayer(pencilShadow)
        pencilDot.zPosition = 1
        pencilDot.fillColor = UIColor.black.withAlphaComponent(0.9).cgColor
        pencilDot.strokeColor = UIColor.white.withAlphaComponent(0.65).cgColor
        pencilDot.lineWidth = 0.5; pencilFeedback.addSublayer(pencilDot)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        pencilFeedback.frame = bounds; CATransaction.commit()
        updateCursor()
        if let controller {
            directPencilField.sync(client: controller.client, contentRect: contentRect)
            pencilTools.updateAvailable(controller.client.connected && controller.client.pencilMode && controller.client.textFocus.editable, side: controller.client.pencilControlsSide)
        }
    }
    func updateCursor() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        cursor.isHidden = hidesPointerForDirectTouch || controller?.client.pencilMode == true || !(showsLockedCursor || showsRelativeMouseCursor || showsPencilCursor || showsTouchCursor)
        cursor.position = CGPoint(x: contentRect.minX + cursorPoint.x * contentRect.width - cursorHotspot.x,
                                  y: contentRect.minY + cursorPoint.y * contentRect.height - cursorHotspot.y)
        CATransaction.commit()
        updatePencilFeedback()
    }
    func clearPencilHover() { pencilPose = nil; updatePencilFeedback() }
    func showPencilHover(at point: CGPoint, distance: CGFloat, altitude: CGFloat, azimuth: CGFloat) {
        guard point.x.isFinite, point.y.isFinite, distance.isFinite, altitude.isFinite, azimuth.isFinite else {
            clearPencilHover(); return
        }
        pencilPose = (point, min(1, max(0, distance)), min(.pi / 2, max(0, altitude)), azimuth)
        updatePencilFeedback()
    }
    private func setPencilFeedbackVisible(_ visible: Bool) {
        guard pencilFeedbackVisible != visible else { return }
        pencilFeedbackVisible = visible
        let current = pencilFeedback.presentation()?.opacity ?? pencilFeedback.opacity
        let target: Float = visible ? 1 : 0
        pencilFeedback.removeAnimation(forKey: "hoverFade")
        pencilFeedback.opacity = target
        guard !UIAccessibility.isReduceMotionEnabled else { return }
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = current; fade.toValue = target
        fade.duration = visible ? 0.14 : 0.18
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pencilFeedback.add(fade, forKey: "hoverFade")
    }
    private func updatePencilFeedback() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard let pose = pencilPose, controller?.client.pencilMode == true,
              controller?.client.pencilHoverFeedback == true,
              bounds.contains(pose.point), contentRect.contains(pose.point) else {
            setPencilFeedbackVisible(false); return
        }
        setPencilFeedbackVisible(true)
        let radius = 1.25 + pose.distance * 0.55
        pencilDot.bounds = CGRect(x: -radius, y: -radius, width: radius * 2, height: radius * 2)
        pencilDot.path = UIBezierPath(ovalIn: pencilDot.bounds).cgPath
        pencilDot.position = pose.point
        let length = 38 + cos(pose.altitude) * 165 + pose.distance * 25
        let breadth = 68 + pose.distance * 34
        pencilShadow.bounds = CGRect(x: 0, y: 0, width: length, height: breadth)
        pencilShadow.opacity = Float(1 - pose.distance * 0.35)
        let offset = 1 + pose.distance * 5
        pencilShadow.position = CGPoint(x: pose.point.x + cos(pose.azimuth) * offset,
                                        y: pose.point.y + sin(pose.azimuth) * offset)
        pencilShadow.setAffineTransform(CGAffineTransform(rotationAngle: pose.azimuth))
    }
    private var touchButtons: [ObjectIdentifier: Set<Int>] = [:]
    private var fingerIDs: [ObjectIdentifier: Int] = [:]
    private var fingerPoints: [Int: CGPoint] = [:]
    private var fingerRadii: [Int: CGFloat] = [:]
    private var nextFingerID = 0
    private func updateFingers(_ touches: Set<UITouch>, beginning: Bool) {
        var changed = false
        for touch in touches where touch.type == .direct {
            let key = ObjectIdentifier(touch)
            if beginning { nextFingerID += 1; fingerIDs[key] = nextFingerID }
            guard let id = fingerIDs[key] else { continue }
            fingerPoints[id] = touch.location(in: self); fingerRadii[id] = touch.majorRadius; changed = true
        }
        if changed { controller?.fingerContacts(fingerPoints, radii: fingerRadii, time: touches.map(\.timestamp).max() ?? ProcessInfo.processInfo.systemUptime) }
    }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if controller?.client.portraitKeyboardActive != true { controller?.becomeFirstResponder() }
        for touch in touches {
            if touch.type == .direct { continue }
            if touch.type == .pencil {
                controller?.pencilBegan(touch); continue
            }
            let buttons: Set<Int>
            controller?.pointerInputBegan()
            // Indirect trackpad/mouse clicks retain their original capture path.
            buttons = Set((1...16).filter { event?.buttonMask.contains(.button($0)) == true })
            touchButtons[ObjectIdentifier(touch)] = buttons
            for button in buttons { controller?.button(button, down: true) }
        }
        updateFingers(touches, beginning: true)
        super.touchesBegan(touches, with: event)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches {
            if touch.type == .direct { continue }
            if touch.type == .pencil, controller?.client.pencilMode == true { controller?.pencilMoved(touch) }
            else if touch.type == .pencil { controller?.position(touch.location(in: self)) }
        }
        updateFingers(touches, beginning: false)
        super.touchesMoved(touches, with: event)
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches, cancelled: false); super.touchesEnded(touches, with: event) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { end(touches, cancelled: true); super.touchesCancelled(touches, with: event) }
    private func end(_ touches: Set<UITouch>, cancelled: Bool) {
        var fingerEnded = false
        for touch in touches where touch.type == .direct {
            if let id = fingerIDs.removeValue(forKey: ObjectIdentifier(touch)) {
                fingerPoints.removeValue(forKey: id); fingerRadii.removeValue(forKey: id); fingerEnded = true
            }
        }
        if fingerEnded {
            if cancelled { controller?.cancelFingerTrackpad(waitForLift: !fingerPoints.isEmpty) }
            else { controller?.fingerContacts(fingerPoints, radii: fingerRadii, time: touches.map(\.timestamp).max() ?? ProcessInfo.processInfo.systemUptime) }
        }
        for touch in touches {
            if touch.type == .pencil { controller?.pencilEnded(touch, cancelled: cancelled) }
            // Correlate terminal touch with its began phase; UIKit's ended mask can remain set.
            for button in touchButtons.removeValue(forKey: ObjectIdentifier(touch)) ?? [] { controller?.button(button, down: false) }
        }
    }
    func resetTouches() { touchButtons.removeAll(); fingerIDs.removeAll(); fingerPoints.removeAll(); fingerRadii.removeAll() }
}

final class CanvasController: UIViewController, UIGestureRecognizerDelegate, UIPencilInteractionDelegate {
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { client.connected ? .all : [] }
    override var prefersHomeIndicatorAutoHidden: Bool { false }
    let client: ClientModel
    let canvas = InputVideoView(frame: .zero)
    private var fingerTrackpad = TouchTrackpad()
    private var viewportPan = ZoomedViewportPan()
    private var touchHandoff = PencilTouchHandoff()
    private var pencilContactActive = false
    private var pencilHoverActive = false
    private var ignoreDirectTouchUntilLift = false
    private var fingerHold: DispatchWorkItem?
    /// Last Touch Laptop touch the Mac was asked about.
    private var probedTouch = 0
    private var appZoom = AppZoomCadence()
    private var appZoomTimer: DispatchSourceTimer?
    private var threeTapCount = 0
    private var threeTapTime = -Double.infinity
    private var threeTapPoint = CGPoint.zero
    private var threeTapWork: DispatchWorkItem?
    private var gestureShortcut: Task<Void, Never>?
    private var pointerCoastTimer: DispatchSourceTimer?
    private var pointerCoast: TouchPointerCoast?
    private var pointerCoastTime = 0.0
    private var mice: [GCMouse] = []
    private var mouseButtons: [ObjectIdentifier: Set<Int>] = [:]
    private var didReportMouseDevices = false
    private var reportedPhoneMouseEvents = Set<String>()

    private var canUseRelativePhoneMouse: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && running &&
            !client.lockGranted && !hovering && !UIAccessibility.isAssistiveTouchRunning
    }

    private func reportPhoneMouseEvent(_ event: String) {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              reportedPhoneMouseEvents.insert(event).inserted else { return }
        client.reportPiPState("iPhone mouse: received \(event); hover=\(hovering), lock=\(client.lockGranted), relative=\(canUseRelativePhoneMouse)")
    }

    private func showRelativePhoneMouseIfNeeded() {
        guard canUseRelativePhoneMouse, !canvas.showsRelativeMouseCursor else { return }
        canvas.showsRelativeMouseCursor = true
        client.reportPiPState("iPhone mouse: using in-app relative input without system pointer lock")
    }
    private var keyboard: GCKeyboard?
    private var observers: [NSObjectProtocol] = []
    private var heldKeys = Set<Int>()
    private var heldButtons = Set<Int>()
    private var hovering = false
    private var running = false
    private var lastLock = false
    private var consumedEscape = false
    private var localShortcutHeld = false
    private var lastControlToggle = -Double.infinity
    private var pointerDragActive = false
    private var suppressCommandWUp = false
    private var commandWGate = CommandWGate()
    private var pendingScroll: DispatchWorkItem?
    private var pendingScrollDelta = CGPoint.zero
    private var lastUIKitScroll = -Double.infinity
    private var lockObserver: NSObjectProtocol?
    private var pencil = PencilInput()
    private var lastPointerActivity = -Double.infinity
    private var lastPencilHover: CGPoint?
    private var lastPointerHover: CGPoint?
    private func resetHeldForModeChange() {
        cancelFingerTrackpad()
        pendingScroll?.cancel(); pendingScroll = nil; pendingScrollDelta = .zero
        pointerDragActive = false
        heldButtons.removeAll(); heldKeys.removeAll(); mouseButtons.removeAll(); canvas.resetTouches()
        client.send(RemoteInput(kind: "release"))
    }
    private func selectPencilInput() {
        cancelFingerTrackpad(waitForLift: true)
        canvas.showsTouchCursor = false
        if !client.pencilMode || client.lockRequested {
            touchHandoff.reset()
            cancelPencil(); resetHeldForModeChange()
            client.usePencilInput(); lastPencilMode = true; updateLock()
            client.reportPencilText("Input mode: Pencil, responder=\(isFirstResponder)")
        }
    }
    func pointerInputBegan() { selectPointerInput() }
    private func selectPointerInput(showCursor: Bool = true) {
        if !client.remoteInputSuspendedByUI, !client.portraitKeyboardActive,
           client.directPencilWriting || client.textEntryMode == .keyboard || client.textEditorFocused {
            // Finish responder ownership before forwarding the triggering physical input.
            // Waiting for SwiftUI's next sync can leave the hidden editor owning keys.
            client.closeTextEntry()
            canvas.window?.endEditing(true)
            localEditorWasFocused = false
            _ = becomeFirstResponder()
            client.reportPencilText("Hardware handoff: local editor released, responder=\(isFirstResponder)")
        }
        if showCursor { canvas.hidesPointerForDirectTouch = false }
        cancelFingerTrackpad(waitForLift: true)
        canvas.showsTouchCursor = false
        lastPointerActivity = ProcessInfo.processInfo.systemUptime
        if client.pencilMode {
            cancelPencil(); resetHeldForModeChange()
            client.usePointerInput(); lastPencilMode = false; updateLock()
            client.reportPencilText("Input mode: pointer, responder=\(isFirstResponder)")
        } else if !client.explicitlyUnlocked && !client.lockRequested {
            client.usePointerInput(); updateLock()
        }
    }
    private var pencilTouch: ObjectIdentifier?
    private var pencilHold: DispatchWorkItem?
    private var lastPencilMode = true
    private var lastPencilPoint: CGPoint?
    private var squeezeSequence = PencilSqueezeSequence()
    private var squeezeClick: DispatchWorkItem?
    private var squeezeScroll = PencilHoverScroll()
    private var suppressSqueezeEnd = false
    private func endSqueezeScroll(cancelled: Bool) -> Bool {
        let scrolling = squeezeScroll.end()
        if scrolling {
            client.send(RemoteInput(kind: "trackpadScroll", code: cancelled ? 4 : 3, modifiers: modifiers))
            squeezeSequence.cancel(); squeezeClick?.cancel(); squeezeClick = nil
        }
        return scrolling
    }
    private func moveSqueezeScroll(to point: CGPoint) {
        guard client.pencilSqueezeScrolling, canvas.contentRect.contains(point), let movement = squeezeScroll.move(to: point) else { return }
        squeezeSequence.cancel(); squeezeClick?.cancel(); squeezeClick = nil
        client.send(RemoteInput(kind: "trackpadScroll", x: movement.delta.x, y: movement.delta.y,
                                code: movement.began ? 1 : 2, modifiers: modifiers))
        client.pencilSqueezeStatus = "Squeeze and hover: scrolling"
    }
    @available(iOS 17.5, *)
    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        guard running else { return }
        selectPencilInput()
        switch squeeze.phase {
        case .began:
            guard UIPencilInteraction.preferredSqueezeAction != .ignore,
                  UIPencilInteraction.preferredSqueezeAction != .runSystemShortcut else { return }
            suppressSqueezeEnd = false
            if client.pencilSqueezeScrolling, pencilTouch == nil, heldButtons.isEmpty {
                let point = squeeze.hoverPose?.location ?? lastPencilPoint
                squeezeScroll.begin(at: point.flatMap { canvas.contentRect.contains($0) ? $0 : nil })
                if let point, canvas.contentRect.contains(point) { position(point) }
                squeezeClick?.cancel(); squeezeClick = nil
            }
            client.pencilSqueezeStatus = "Squeeze began"
        case .changed:
            if let point = squeeze.hoverPose?.location { moveSqueezeScroll(to: point) }
        case .cancelled:
            _ = endSqueezeScroll(cancelled: true); suppressSqueezeEnd = false
            client.pencilSqueezeStatus = "Squeeze cancelled"; squeezeSequence.cancel()
            squeezeClick?.cancel(); squeezeClick = nil
        case .ended:
            if endSqueezeScroll(cancelled: false) { client.pencilSqueezeStatus = "Squeeze scroll ended"; return }
            if suppressSqueezeEnd { suppressSqueezeEnd = false; squeezeSequence.cancel(); return }
            guard UIPencilInteraction.preferredSqueezeAction != .ignore,
                  UIPencilInteraction.preferredSqueezeAction != .runSystemShortcut else {
                client.pencilSqueezeStatus = "Squeeze is disabled or assigned to a system shortcut in Settings."; return
            }
            guard pencilTouch == nil, heldButtons.isEmpty else { return }
            let point = squeeze.hoverPose?.location ?? lastPencilPoint
            let count = squeezeSequence.register(at: squeeze.timestamp)
            squeezeClick?.cancel(); squeezeClick = nil
            if count == 3 {
                client.toggleControlsByPerson()
                client.pencilSqueezeStatus = "Triple squeeze: session bar toggled"
            } else {
                client.pencilSqueezeStatus = count == 2 ? "Double squeeze reserved" : "Squeeze detected"
                let click = DispatchWorkItem { [weak self] in
                    guard let self, self.running, self.client.pencilMode,
                          self.pencilTouch == nil, self.heldButtons.isEmpty else { return }
                    self.squeezeClick = nil
                    guard self.squeezeSequence.resolve() else { return }
                    guard let point, self.canvas.contentRect.contains(point) else { return }
                    self.position(point); self.button(2, down: true); self.button(2, down: false)
                    self.client.pencilSqueezeStatus = "Single squeeze: right-click sent"
                }
                squeezeClick = click
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.33, execute: click)
            }
        @unknown default: break
        }
    }
    private func applyPencil(_ actions: [PencilInput.Action]) {
        for action in actions {
            switch action {
            case .move(let point):
                let rect = canvas.contentRect
                guard rect.width > 0, rect.height > 0 else { continue }
                position(CGPoint(x: min(rect.maxX - 0.001, max(rect.minX, point.x)), y: min(rect.maxY - 0.001, max(rect.minY, point.y))))
                canvas.updateCursor()
            case .button(let code, let down): button(code, down: down)
            case .countedClick(let point, let count):
                position(point)
                // Pencil points directly at the screen, so the Mac may answer with two-step window controls.
                client.send(RemoteInput(kind: client.hostSupportsWindowControls ? "directClick" : "countedClick",
                                        x: canvas.cursorPoint.x, y: canvas.cursorPoint.y, code: count, modifiers: modifiers))
            }
        }
    }
    func pencilBegan(_ touch: UITouch) {
        canvas.clearPencilHover()
        selectPencilInput()
        guard running, canvas.contentRect.contains(touch.location(in: canvas)) else { return }
        if squeezeScroll.active { suppressSqueezeEnd = true; _ = endSqueezeScroll(cancelled: true) }
        squeezeClick?.cancel(); squeezeClick = nil
        pencilHold?.cancel(); pencilTouch = ObjectIdentifier(touch)
        canvas.showsPencilCursor = true; lastPencilPoint = touch.location(in: canvas); squeezeSequence.cancel()
        applyPencil(pencil.begin(at: touch.location(in: canvas), time: touch.timestamp))
    }
    func pencilMoved(_ touch: UITouch) {
        guard pencilTouch == ObjectIdentifier(touch) else { return }
        lastPencilPoint = touch.location(in: canvas)
        applyPencil(pencil.move(to: touch.location(in: canvas)))
    }
    func pencilEnded(_ touch: UITouch, cancelled: Bool) {
        guard pencilTouch == ObjectIdentifier(touch) else { return }
        pencilHold?.cancel(); pencilHold = nil; pencilTouch = nil
        applyPencil(cancelled ? pencil.cancel() : pencil.end(at: touch.location(in: canvas), time: touch.timestamp))
        canvas.showsPencilCursor = false
    }
    private func cancelPencil() {
        canvas.clearPencilHover()
        _ = endSqueezeScroll(cancelled: true); suppressSqueezeEnd = false
        pencilHold?.cancel(); pencilHold = nil; pencilTouch = nil
        applyPencil(pencil.cancel()); canvas.showsPencilCursor = false
        squeezeSequence.cancel(); lastPencilPoint = nil
        squeezeClick?.cancel(); squeezeClick = nil
    }
    init(client: ClientModel) { self.client = client; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError() }
    override var canBecomeFirstResponder: Bool { true }
    override var prefersPointerLocked: Bool { client.lockRequested && running && client.textEntryMode == nil && view.window?.windowScene?.activationState == .foregroundActive }
    override var keyCommands: [UIKeyCommand]? {
        guard running, !client.textEditorFocused else { return [] }
        let command = UIKeyCommand(input: "w", modifierFlags: .command, action: #selector(closeRemoteWindow(_:)))
        command.discoverabilityTitle = "Close Mac Window"
        command.wantsPriorityOverSystemBehavior = true
        let controls = ["m", "M"].map { input in
            let shortcut = UIKeyCommand(input: input, modifierFlags: [.command, .shift], action: #selector(toggleControlOverlay(_:)))
            shortcut.discoverabilityTitle = "Show or Hide Remote Controls"
            shortcut.wantsPriorityOverSystemBehavior = true
            return shortcut
        }
        return [command] + controls
    }
    private func toggleControls() {
        let now = ProcessInfo.processInfo.systemUptime
        // UIKit key-command and GCKeyboard callbacks can describe the same press.
        guard now - lastControlToggle > 0.15 else { return }
        lastControlToggle = now; client.toggleControlsByPerson()
    }
    @objc private func toggleControlOverlay(_ command: UIKeyCommand) { if running { selectPointerInput(showCursor: false); toggleControls() } }
    @objc private func closeRemoteWindow(_ command: UIKeyCommand) {
        selectPointerInput(showCursor: false)
        guard running, commandWGate.command(time: ProcessInfo.processInfo.systemUptime) else { return }
        sendCloseWindow(flags: modifiers | (1 << 20))
    }
    private func sendCloseWindow(flags: UInt) {
        client.send(RemoteInput(kind: "key", code: 26, down: true, modifiers: flags))
        client.send(RemoteInput(kind: "key", code: 26, down: false, modifiers: flags))
    }
    override func loadView() { canvas.controller = self; view = canvas }
    override func viewDidLoad() {
        super.viewDidLoad()
        let edge = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(bottomEdgeGesture(_:)))
        edge.edges = .bottom; edge.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        edge.cancelsTouchesInView = false; edge.delegate = self
        canvas.addGestureRecognizer(edge)
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        client.portraitTrackpadHandler = { [weak self] actions in
            guard let self, !self.client.remoteInputSuspendedByUI else { return }
            self.canvas.showsTouchCursor = true
            self.canvas.hidesPointerForDirectTouch = false
            self.stopPointerCoast()
            let mapped = actions.map { action -> TouchTrackpad.Action in
                switch action {
                case .zoom(let factor, _): return .zoom(factor, center: CGPoint(x: self.canvas.contentRect.midX, y: self.canvas.contentRect.midY))
                case .threeTap: return .threeTap(CGPoint(x: self.canvas.contentRect.minX + self.canvas.cursorPoint.x * self.canvas.contentRect.width,
                                                       y: self.canvas.contentRect.minY + self.canvas.cursorPoint.y * self.canvas.contentRect.height))
                default: return action
                }
            }
            self.applyFingerActions(mapped, isPortraitPad: true)
        }
        client.video = canvas
        if let info = client.hostConfiguration {
            canvas.setPhoneDesktopSize(width: info.logicalWidth, height: info.logicalHeight)
        }
        client.hardwareKeyHandler = { [weak self] code, down, flags in self?.key(code, down: down, reportedModifiers: flags) }
        canvas.addSubview(canvas.directPencilField)
        canvas.addSubview(canvas.pencilTools)
        canvas.pencilTools.onKey = { [weak self] code in self?.client.pencilTextKey(code) }
        client.touchProbeHandler = { [weak self] answer in
            guard let self, self.running else { return }
            self.applyFingerActions(self.fingerTrackpad.setGrabHint(answer.grab, for: answer.id))
        }
        DispatchQueue.main.async { [weak self] in
            guard let self, self.client.connected else { return }
            self.client.pictureInPicture.attach(video: self.canvas, client: self.client)
        }
        let pencilPresence = PencilPresenceGesture(target: nil, action: nil)
        pencilPresence.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        pencilPresence.cancelsTouchesInView = false
        pencilPresence.delaysTouchesBegan = false; pencilPresence.delaysTouchesEnded = false
        pencilPresence.activity = { [weak self] active in
            guard let self else { return }
            self.pencilContactActive = active
            if self.client.directPencilWriting { self.canvas.pencilTools.noteWritingActivity() }
            if active { self.pencilHoverActive = false }
            self.touchHandoff.pencilActivity(at: ProcessInfo.processInfo.systemUptime)
        }
        canvas.addGestureRecognizer(pencilPresence)
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(hover(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        canvas.addGestureRecognizer(hover)
        let pencilHover = UIHoverGestureRecognizer(target: self, action: #selector(pencilHover(_:)))
        pencilHover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        canvas.addGestureRecognizer(pencilHover)
        if #available(iOS 17.5, *) { canvas.addInteraction(UIPencilInteraction(delegate: self)) }
        for (name, mask) in [("trackpadScroll", UIScrollTypeMask.continuous), ("wheelScroll", UIScrollTypeMask.discrete)] {
            let scroll = UIPanGestureRecognizer(target: self, action: #selector(scroll(_:)))
            scroll.name = name; scroll.allowedScrollTypesMask = mask
            scroll.allowedTouchTypes = []; scroll.delegate = self
            canvas.addGestureRecognizer(scroll)
        }
        let drag = UIPanGestureRecognizer(target: self, action: #selector(pointerDrag(_:)))
        drag.name = "pointerDrag"; drag.allowedScrollTypesMask = []
        drag.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        drag.cancelsTouchesInView = false; drag.delegate = self
        canvas.addGestureRecognizer(drag)
        for name in [Notification.Name.GCMouseDidConnect, .GCMouseDidDisconnect, .GCKeyboardDidConnect, .GCKeyboardDidDisconnect] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.configureDevices()
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.pause()
        })
        observers.append(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in self?.resume() })
        lockObserver = NotificationCenter.default.addObserver(forName: UIPointerLockState.didChangeNotification, object: nil, queue: .main) { [weak self] _ in self?.readLock() }
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        client.updateDisplayOrientation()
        client.reportPhoneViewport()
    }
    override func viewDidAppear(_ animated: Bool) { super.viewDidAppear(animated); canvasVisible = true; resume() }
    override func viewWillDisappear(_ animated: Bool) { super.viewWillDisappear(animated); canvasVisible = false; pause() }
    private var canvasVisible = false
    private var localEditorWasFocused = false
    @objc private func bottomEdgeGesture(_ gesture: UIScreenEdgePanGestureRecognizer) {
        // Competing bottom-edge gesture supports UIKit's gaming-style system
        // deferral. Existing canvas touch handling still owns remote input.
        if gesture.state == .began { setNeedsUpdateOfScreenEdgesDeferringSystemGestures() }
    }
    func updateInputAvailability() {
        canvas.pencilTools.updateAvailable(client.connected && client.pencilMode && client.textFocus.editable, side: client.pencilControlsSide)
        canvas.directPencilField.sync(client: client, contentRect: canvas.contentRect)
        if fingerTrackpad.mode != client.touchInputMode {
            canvas.hidesPointerForDirectTouch = false
            cancelFingerTrackpad(waitForLift: true)
            applyFingerActions(fingerTrackpad.setMode(client.touchInputMode))
        }
        canvas.updateCursor()
        if localEditorWasFocused != client.textEditorFocused {
            localEditorWasFocused = client.textEditorFocused
            if localEditorWasFocused {
                cancelFingerTrackpad(); cancelPencil()
                heldKeys.removeAll(); heldButtons.removeAll(); mouseButtons.removeAll()
                commandWGate = CommandWGate(); suppressCommandWUp = false
                consumedEscape = false; localShortcutHeld = false
                client.send(RemoteInput(kind: "release"))
            }
        }
        // Reconcile current conditions on every update. A one-shot dismissal edge can
        // arrive before UIKit becomes active/visible and leave input paused forever.
        if client.remoteInputSuspendedByUI {
            if running { pause() }
        } else if !running { resume() }
        else if canvasVisible, !client.textEditorFocused, !client.portraitKeyboardActive, !isFirstResponder,
                view.window?.windowScene?.activationState == .foregroundActive {
            _ = becomeFirstResponder()
        }
    }
    func updateLock() {
        if lastPencilMode != client.pencilMode {
            cancelFingerTrackpad(); canvas.resetTouches(); canvas.showsTouchCursor = false
            cancelPencil(); lastPencilMode = client.pencilMode
        }
        if !canUseRelativePhoneMouse { canvas.showsRelativeMouseCursor = false }
        canvas.updateCursor()
        view.window?.rootViewController?.setNeedsUpdateOfPrefersPointerLocked(); setNeedsUpdateOfPrefersPointerLocked(); DispatchQueue.main.async { [weak self] in self?.readLock() } }
    private func readLock() {
        let value = running && view.window?.windowScene?.activationState == .foregroundActive
            && (view.window?.windowScene?.pointerLockState?.isLocked ?? false)
        if client.lockGranted != value { client.lockGranted = value }
        canvas.showsLockedCursor = value
        if value { canvas.showsRelativeMouseCursor = false }
        if value != lastLock {
            if !client.pencilMode { cancelPencil() }
            lastLock = value
            if value { pointerDragActive = false; positionLockedCursor() }
            // Acquiring a lock must not release the first key/click that caused
            // automatic switching. Pause and explicit unlock perform cleanup.
            if !value, client.explicitlyUnlocked { resetHeldForModeChange() }
        }
    }
    func resume() {
        guard client.connected, canvasVisible, !client.remoteInputSuspendedByUI,
              view.window?.windowScene?.activationState == .foregroundActive else { return }
        guard !running else { updateLock(); return }; running = true; client.inputActive = true
        if !client.textEditorFocused && !client.portraitKeyboardActive { _ = becomeFirstResponder() }
        configureDevices(); updateLock()
    }
    func pause() {
        viewportPan.reset()
        pencilContactActive = false; pencilHoverActive = false; touchHandoff.reset()
        touchHandoff.pencilActivity(at: ProcessInfo.processInfo.systemUptime)
        cancelFingerTrackpad(); canvas.showsTouchCursor = false
        cancelPencil()
        pendingScroll?.cancel(); pendingScroll = nil; pendingScrollDelta = .zero; suppressCommandWUp = false; commandWGate = CommandWGate()
        didReportMouseDevices = false; reportedPhoneMouseEvents.removeAll(); canvas.showsRelativeMouseCursor = false
        running = false; hovering = false; pointerDragActive = false; heldKeys.removeAll(); heldButtons.removeAll(); consumedEscape = false; localShortcutHeld = false; canvas.showsLockedCursor = false; canvas.resetTouches()
        // Suspend capture, not the user's preference. Control Center and sheets
        // must not silently turn the requested lock off.
        client.inputActive = false; client.lockGranted = false
        view.window?.rootViewController?.setNeedsUpdateOfPrefersPointerLocked()
        setNeedsUpdateOfPrefersPointerLocked()
        detach(); client.send(RemoteInput(kind: "release")); _ = resignFirstResponder()
    }
    func stop() {
        canvasVisible = false
        pause()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }; observers.removeAll()
        if let lockObserver { NotificationCenter.default.removeObserver(lockObserver) }; lockObserver = nil
        client.video = nil; client.portraitTrackpadHandler = nil
    }
    private func detach() {
        for mouse in mice {
            guard let input = mouse.mouseInput else { continue }
            input.mouseMovedHandler = nil; input.scroll.valueChangedHandler = nil
            for button in [input.leftButton, input.rightButton, input.middleButton].compactMap({ $0 }) + (input.auxiliaryButtons ?? []) { button.pressedChangedHandler = nil }
        }
        keyboard?.keyboardInput?.keyChangedHandler = nil; mice = []; keyboard = nil; mouseButtons.removeAll()
    }
    private func configureDevices() {
        guard running else { return }
        let hardwareKeyboard = GCKeyboard.coalesced != nil
        if client.keyboardConnected != hardwareKeyboard { client.keyboardConnected = hardwareKeyboard }
        let connected = GCMouse.mice()
        let ids = Set(connected.map(ObjectIdentifier.init))
        if UIDevice.current.userInterfaceIdiom == .phone && (!didReportMouseDevices || ids != Set(mice.map(ObjectIdentifier.init))) {
            didReportMouseDevices = true
            let auxiliary = connected.reduce(0) { $0 + ($1.mouseInput?.auxiliaryButtons?.count ?? 0) }
            client.reportPiPState("iPhone mouse: GameController devices=\(connected.count), auxiliary buttons=\(auxiliary), AssistiveTouch=\(UIAccessibility.isAssistiveTouchRunning)")
        }
        if connected.isEmpty { canvas.showsRelativeMouseCursor = false }
        for mouse in mice where !ids.contains(ObjectIdentifier(mouse)) {
            let id = ObjectIdentifier(mouse)
            for code in mouseButtons.removeValue(forKey: id) ?? [] { button(code, down: false) }
            if let input = mouse.mouseInput {
                input.mouseMovedHandler = nil; input.scroll.valueChangedHandler = nil
                for button in [input.leftButton, input.rightButton, input.middleButton].compactMap({ $0 }) + (input.auxiliaryButtons ?? []) { button.pressedChangedHandler = nil }
            }
        }
        mice = connected
        // Rebind on a device notification in case the mouse profile became
        // available after the first connection callback.
        for mouse in connected {
            let id = ObjectIdentifier(mouse)
            mouse.handlerQueue = .main
            guard let input = mouse.mouseInput else { continue }
            input.mouseMovedHandler = { [weak self] _, x, y in
                guard let self, self.running else { return }
                if hypot(x, y) > 0.5 { self.reportPhoneMouseEvent("movement"); self.selectPointerInput() }
                let relative = self.client.lockGranted || self.canUseRelativePhoneMouse
                guard relative || !self.heldButtons.isEmpty else { return }
                if !relative && self.pointerDragActive { return }
                if relative {
                    self.showRelativePhoneMouseIfNeeded()
                    let rect = self.canvas.contentRect
                    guard rect.width > 0, rect.height > 0 else { return }
                    self.canvas.cursorPoint.x = min(1, max(0, self.canvas.cursorPoint.x + CGFloat(x) / rect.width))
                    self.canvas.cursorPoint.y = min(1, max(0, self.canvas.cursorPoint.y - CGFloat(y) / rect.height))
                    self.positionLockedCursor()
                } else {
                    self.client.send(RemoteInput(kind: "relative", x: Double(x), y: Double(y), modifiers: self.modifiers))
                }
            }
            var buttons = [(1, input.leftButton)]
            if let right = input.rightButton { buttons.append((2, right)) }
            if let middle = input.middleButton { buttons.append((3, middle)) }
            buttons += (input.auxiliaryButtons ?? []).enumerated().map { ($0.offset + 4, $0.element) }
            for (code, button) in buttons {
                button.pressedChangedHandler = { [weak self] _, _, down in
                    guard let self, self.running else { return }
                    if down { self.reportPhoneMouseEvent("button \(code)"); self.selectPointerInput() }
                    if down {
                        guard self.hovering || self.client.lockGranted || self.canUseRelativePhoneMouse else { return }
                        if self.canUseRelativePhoneMouse {
                            self.showRelativePhoneMouseIfNeeded()
                            self.positionLockedCursor()
                        }
                        self.mouseButtons[id, default: []].insert(code)
                    } else {
                        guard self.mouseButtons[id]?.remove(code) != nil else { return }
                    }
                    self.button(code, down: down)
                }
            }
            input.scroll.valueChangedHandler = { [weak self] _, x, y in
                guard let self, self.running else { return }
                if x != 0 || y != 0 { self.reportPhoneMouseEvent("scroll"); self.selectPointerInput() }
                guard self.client.lockGranted || self.canUseRelativePhoneMouse else { return }
                self.showRelativePhoneMouseIfNeeded()
                // Prefer UIKit's pixel scrolling when it also delivers this input.
                guard ProcessInfo.processInfo.systemUptime - self.lastUIKitScroll > 0.06 else { return }
                self.pendingScrollDelta.x += Double(x) * 10
                self.pendingScrollDelta.y += Double(y) * 10
                guard self.pendingScroll == nil else { return }
                let task = DispatchWorkItem { [weak self] in
                    guard let self else { return }
                    let delta = self.pendingScrollDelta
                    self.pendingScrollDelta = .zero; self.pendingScroll = nil
                    guard self.running, self.client.lockGranted || self.canUseRelativePhoneMouse else { return }
                    let direction = self.client.scrollingDirection(continuous: false)
                    self.client.send(RemoteInput(kind: "scroll", x: delta.x * direction, y: delta.y * direction, modifiers: self.modifiers))
                }
                self.pendingScroll = task
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: task)
            }
        }
        if keyboard !== GCKeyboard.coalesced {
            for code in Array(heldKeys) { key(code, down: false) }
            keyboard?.keyboardInput?.keyChangedHandler = nil
            keyboard = GCKeyboard.coalesced; keyboard?.handlerQueue = .main
            keyboard?.keyboardInput?.keyChangedHandler = { [weak self] _, _, code, down in self?.key(code.rawValue, down: down) }
        }
    }
    private func positionLockedCursor() {
        canvas.updateCursor()
        client.send(RemoteInput(kind: "move", x: canvas.cursorPoint.x, y: canvas.cursorPoint.y, modifiers: modifiers))
    }
    func position(_ point: CGPoint) {
        let rect = canvas.contentRect
        guard rect.width > 0, rect.height > 0, rect.contains(point), running else { return }
        canvas.cursorPoint = CGPoint(x: (point.x - rect.minX) / rect.width, y: (point.y - rect.minY) / rect.height)
        client.send(RemoteInput(kind: "move", x: canvas.cursorPoint.x, y: canvas.cursorPoint.y, modifiers: modifiers))
    }
    func fingerContacts(_ points: [Int: CGPoint], radii: [Int: CGFloat] = [:], time: Double) {
        guard running else { return }
        if client.pencilMode {
            guard let handoff = touchHandoff.update(points, radii: radii, time: time,
                pencilActive: pencilContactActive || pencilHoverActive) else { return }
            cancelPencil(); resetHeldForModeChange()
            client.usePointerInput(); lastPencilMode = false; updateLock()
            // Seed the original contact so the gesture which selected touch mode
            // also performs its tap/drag in the user's selected trackpad/laptop mode.
            applyFingerActions(fingerTrackpad.update(handoff.points, time: handoff.time))
        }
        let pan = viewportPan.update(points, enabled: client.pinchZoomMode == "screen" && canvas.viewportIsZoomed)
        if pan.consumed {
            if pan.began { cancelFingerTrackpad() }
            canvas.panViewport(by: pan.delta)
            return
        }
        if ignoreDirectTouchUntilLift {
            if points.isEmpty { ignoreDirectTouchUntilLift = false }
            return
        }
        if fingerTrackpad.mode == .laptop, !fingerTrackpad.hasContacts, !points.isEmpty,
           !points.values.allSatisfy({ canvas.contentRect.contains(canvas.menuMappedTouch($0)) }) {
            cancelFingerTrackpad(); ignoreDirectTouchUntilLift = true; return
        }
        lastPointerActivity = ProcessInfo.processInfo.systemUptime
        if !points.isEmpty { stopPointerCoast() }
        pendingScroll?.cancel(); pendingScroll = nil; pendingScrollDelta = .zero
        if !points.isEmpty { canvas.hidesPointerForDirectTouch = fingerTrackpad.mode == .laptop }
        canvas.showsTouchCursor = true
        fingerTrackpad.expectsGrabHint = client.hostSupportsTouchProbe
        fingerTrackpad.doubleTapInterval = client.hostDoubleClickInterval
        fingerTrackpad.liveHorizontalSwipes = client.hostSupportsDockSwipe
        let mappedPoints = fingerTrackpad.mode == .laptop && points.count == 1
            ? points.mapValues { canvas.menuMappedTouch($0) } : points
        applyFingerActions(fingerTrackpad.update(mappedPoints, time: time))
        // Touch Laptop: ask the Mac whether this touch is on a window's top bar, so a drag there moves the window.
        if fingerTrackpad.mode == .laptop, points.count == 1, fingerTrackpad.touchSequence != probedTouch {
            probedTouch = fingerTrackpad.touchSequence
            if client.hostSupportsTouchProbe {
                client.send(RemoteInput(kind: "touchProbe", x: canvas.cursorPoint.x, y: canvas.cursorPoint.y, code: probedTouch))
            }
        }
        if let note = fingerTrackpad.tapNote {
            fingerTrackpad.tapNote = nil
            client.reportPiPState("Touch tap: \(note)")
        }
        if points.count != 2 { stopAppZoom() }
        fingerHold?.cancel(); fingerHold = nil
        if points.count == 1, fingerTrackpad.canHoldToDrag {
            let hold = DispatchWorkItem { [weak self] in
                guard let self, self.running, !self.client.pencilMode else { return }
                self.applyFingerActions(self.fingerTrackpad.hold(at: ProcessInfo.processInfo.systemUptime))
            }
            fingerHold = hold
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.46, execute: hold)
        }
    }
    func cancelFingerTrackpad(waitForLift: Bool = false) {
        if !waitForLift { ignoreDirectTouchUntilLift = false }
        stopAppZoom()
        stopPointerCoast()
        threeTapWork?.cancel(); threeTapWork = nil; threeTapCount = 0
        gestureShortcut?.cancel(); gestureShortcut = nil
        fingerHold?.cancel(); fingerHold = nil
        applyFingerActions(fingerTrackpad.cancel(waitForLift: waitForLift))
    }
    private func applyFingerActions(_ actions: [TouchTrackpad.Action], isPortraitPad: Bool = false) {
        guard running else { return }
        // Finger scrolling stays natural in both touch modes, independent of the mouse override.
        let direction = client.reverseTrackpad ? -1.0 : 1.0
        for action in actions {
            switch action {
            case .position(let point):
                guard let normalized = TouchCoordinateMapper.normalized(point, in: canvas.contentRect) else { continue }
                canvas.cursorPoint = normalized; positionLockedCursor()
            case .zoom(let factor, let center):
                guard factor.isFinite, factor > 0 else { continue }
                threeTapWork?.cancel(); threeTapWork = nil; threeTapCount = 0
                if client.pinchZoomMode == "screen" {
                    canvas.zoomViewport(by: factor, around: center)
                } else {
                    canvas.resetViewport()
                    if heldKeys.isEmpty && heldButtons.isEmpty { queueAppZoom(factor) }
                }
            case .threeTap(let point): singleTapSequence = nil; handleThreeTap(point)
            case .swipe(let direction):
                threeTapWork?.cancel(); threeTapWork = nil; threeTapCount = 0
                let code: Int
                let modifier: Int?
                let flags: UInt
                switch direction {
                case .up: code = 82; modifier = 224; flags = 1 << 18
                case .down: code = 68; modifier = nil; flags = 1 << 23
                case .left: code = 79; modifier = 224; flags = 1 << 18
                case .right: code = 80; modifier = 224; flags = 1 << 18
                }
                client.reportPiPState("Touch swipe \(direction)")
                runGestureShortcut(code: code, modifier: modifier, flags: flags)
            case .move(let rawDelta):
                let gain: CGFloat = isPortraitPad ? 1.8 : 1
                let delta = CGPoint(x:rawDelta.x * gain,y:rawDelta.y * gain)
                let rect = canvas.contentRect
                guard rect.width > 0, rect.height > 0 else { continue }
                canvas.cursorPoint.x = min(1, max(0, canvas.cursorPoint.x + delta.x / rect.width))
                canvas.cursorPoint.y = min(1, max(0, canvas.cursorPoint.y + delta.y / rect.height))
                canvas.updateCursor(); positionLockedCursor()
            case .click(let code, let count):
                if code == 1 {
                    if !isPortraitPad { client.notePhoneKeyboardTarget(canvas.cursorPoint.y) }
                    if !isPortraitPad && selectAllOnTripleTap(count: count) { continue }
                    // Touch Laptop taps land where the finger is, so they count as direct for window controls.
                    let direct = !isPortraitPad && fingerTrackpad.mode == .laptop && client.hostSupportsWindowControls
                    client.send(RemoteInput(kind: direct ? "directClick" : "countedClick", x: canvas.cursorPoint.x,
                        y: canvas.cursorPoint.y, code: count, modifiers: modifiers))
                } else {
                    singleTapSequence = nil
                    positionLockedCursor(); button(code, down: true); button(code, down: false)
                }
            case .button(let down):
                singleTapSequence = nil
                if down { positionLockedCursor() }
                button(1, down: down)
            case .scroll(let delta, let phase):
                if phase == 4 { stopAppZoom() }
                if phase == 1, client.scrollSource != "iPad touchscreen trackpad" {
                    client.scrollSource = "iPad touchscreen trackpad"
                }
                client.send(RemoteInput(kind: "trackpadScroll", x: delta.x * direction,
                    y: delta.y * direction, code: phase, modifiers: modifiers))
            case .pointerFling(let velocity):
                let gain: CGFloat = isPortraitPad ? 1.8 : 1
                startPointerCoast(CGPoint(x:velocity.x * gain,y:velocity.y * gain))
            case .liveSwipe(let travel, let phase):
                threeTapWork?.cancel(); threeTapWork = nil; threeTapCount = 0
                let width = max(1, view.bounds.width)
                client.send(RemoteInput(kind: "dockSwipe", x: Double(travel / width), code: phase))
                if phase == 1 { client.reportPiPState("Touch live swipe began") }
            case .fling(let velocity):
                if client.trackpadMomentum {
                    client.send(RemoteInput(kind: "trackpadFling", x: velocity.x * direction,
                        y: velocity.y * direction, modifiers: modifiers))
                }
            }
        }
    }
    private var singleTapSequence: (count: Int, time: Double, point: CGPoint)?
    private func selectAllOnTripleTap(count: Int) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let now = ProcessInfo.processInfo.systemUptime
        let point = canvas.cursorPoint
        let previous = singleTapSequence
        let nearby = previous.map {
            let rect = canvas.contentRect
            return now - $0.time < 0.4 &&
                hypot((point.x - $0.point.x) * rect.width, (point.y - $0.point.y) * rect.height) <= 36
        } ?? false
        if count == 1, nearby, previous?.count == 2 {
            singleTapSequence = nil
            client.portraitKeyboardEpoch = UUID()
            runGestureShortcut(code: 4, modifier: 227, flags: 1 << 20)
            return true
        }
        singleTapSequence = (count == 2 && nearby ? 2 : 1, now, point)
        return false
    }
    private func stopAppZoom() {
        appZoomTimer?.cancel(); appZoomTimer = nil; appZoom.reset()
    }
    private func queueAppZoom(_ factor: CGFloat) {
        appZoom.add(factor)
        guard appZoomTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: 1.0 / 60)
        timer.setEventHandler { [weak self] in
            guard let self, self.running, !self.client.pencilMode,
                  self.client.pinchZoomMode == "app", self.heldKeys.isEmpty, self.heldButtons.isEmpty else {
                self?.stopAppZoom(); return
            }
            guard let direction = self.appZoom.next(at: ProcessInfo.processInfo.systemUptime) else { return }
            for down in [true, false] {
                self.client.send(RemoteInput(kind: "key", code: direction > 0 ? 46 : 45,
                                             down: down, modifiers: 1 << 20))
            }
        }
        appZoomTimer = timer; timer.resume()
    }
    private func handleThreeTap(_ point: CGPoint) {
        let now = ProcessInfo.processInfo.systemUptime
        if now - threeTapTime > 0.4 || hypot(point.x - threeTapPoint.x, point.y - threeTapPoint.y) > 70 {
            threeTapCount = 0
        }
        threeTapWork?.cancel(); threeTapWork = nil
        threeTapCount += 1; threeTapTime = now; threeTapPoint = point
        if threeTapCount == 3 {
            threeTapCount = 0
            guard !client.pencilMode else { return }
            screenshotWindow(at: point)
        } else if threeTapCount == 2 {
            // Wait briefly: a third tap makes this a screenshot instead.
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.running else { return }
                self.threeTapCount = 0; self.threeTapWork = nil
                self.toggleControls()
                self.client.reportPiPState("Touch double three-finger tap: controls")
            }
            threeTapWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
    }
    private func runGestureShortcut(code: Int, modifier: Int?, flags: UInt) {
        guard gestureShortcut == nil, heldKeys.isEmpty, heldButtons.isEmpty else { return }
        gestureShortcut = Task { [weak self] in
            guard let self else { return }
            defer { self.gestureShortcut = nil }
            if let modifier { self.client.send(RemoteInput(kind: "key", code: modifier, down: true, modifiers: flags)) }
            self.client.send(RemoteInput(kind: "key", code: code, down: true, modifiers: flags))
            try? await Task.sleep(for: .milliseconds(80))
            self.client.send(RemoteInput(kind: "key", code: code, down: false, modifiers: flags))
            if let modifier { self.client.send(RemoteInput(kind: "key", code: modifier, down: false)) }
        }
    }
    private func screenshotWindow(at point: CGPoint) {
        guard gestureShortcut == nil, heldKeys.isEmpty, heldButtons.isEmpty else { return }
        let rect = canvas.contentRect
        guard rect.contains(point), rect.width > 0, rect.height > 0 else { return }
        let x = (point.x - rect.minX) / rect.width, y = (point.y - rect.minY) / rect.height
        if client.hostSupportsWindowScreenshot {
            client.screenshotTappedWindow(x:x,y:y)
            client.reportPiPState("Touch double three-finger tap: isolated window screenshot requested")
            return
        }
        gestureShortcut = Task { [weak self] in
            guard let self else { return }
            defer { self.gestureShortcut = nil }
            let flags: UInt = (1 << 20) | (1 << 17)
            // Invoke Apple's window picker, then select the window under the tap.
            self.client.send(RemoteInput(kind: "move", x: x, y: y))
            self.client.send(RemoteInput(kind: "key", code: 33, down: true, modifiers: flags))
            self.client.send(RemoteInput(kind: "key", code: 33, down: false, modifiers: flags))
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard self.running, self.client.connected else { return }
            self.client.send(RemoteInput(kind: "key", code: 44, down: true))
            self.client.send(RemoteInput(kind: "key", code: 44, down: false))
            do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
            guard self.running, self.client.connected else { return }
            self.client.send(RemoteInput(kind: "countedClick", x: x, y: y, code: 1))
            self.client.reportPiPState("Touch double three-finger tap: native window screenshot requested")
        }
    }
    private func stopPointerCoast() {
        pointerCoastTimer?.cancel(); pointerCoastTimer = nil; pointerCoast = nil
    }
    private func startPointerCoast(_ velocity: CGPoint) {
        stopPointerCoast()
        guard running, !client.pencilMode, heldButtons.isEmpty else { return }
        pointerCoast = TouchPointerCoast(velocity: velocity)
        pointerCoastTime = ProcessInfo.processInfo.systemUptime
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0 / 60, repeating: 1.0 / 60)
        timer.setEventHandler { [weak self] in
            guard let self, self.running, !self.client.pencilMode, self.heldButtons.isEmpty else {
                self?.stopPointerCoast(); return
            }
            let now = ProcessInfo.processInfo.systemUptime
            let delta = self.pointerCoast?.step(dt: now - self.pointerCoastTime)
            self.pointerCoastTime = now
            guard let delta else { self.stopPointerCoast(); return }
            let before = self.canvas.cursorPoint
            self.applyFingerActions([.move(delta)])
            if before == self.canvas.cursorPoint { self.stopPointerCoast() }
        }
        pointerCoastTimer = timer; timer.resume()
    }
    func button(_ code: Int, down: Bool) {
        guard running else { return }
        if down { stopPointerCoast() }
        if down { guard heldButtons.insert(code).inserted else { return } }
        else { guard heldButtons.remove(code) != nil else { return } }
        client.send(RemoteInput(kind: "button", code: code, down: down, modifiers: modifiers))
        if code == 1 && !down { client.notePhoneKeyboardTarget(canvas.cursorPoint.y) }
    }
    @objc private func pencilHover(_ gesture: UIHoverGestureRecognizer) {
        guard running else { pencilHoverActive = false; canvas.clearPencilHover(); return }
        let point = gesture.location(in: canvas)
        let active = pencilTouch == nil && gesture.state != .ended && gesture.state != .cancelled && canvas.contentRect.contains(point)
        pencilHoverActive = active
        touchHandoff.pencilActivity(at: ProcessInfo.processInfo.systemUptime)
        guard pencilTouch == nil else { canvas.clearPencilHover(); return }
        canvas.showsPencilCursor = active
        if active {
            let moved = lastPencilHover.map { hypot(point.x - $0.x, point.y - $0.y) > 3 } ?? true
            if !heldKeys.isEmpty || ProcessInfo.processInfo.systemUptime - lastPointerActivity <= 1 {
                // Establish a fresh baseline during keyboard/mouse activity;
                // merely holding a stationary Pencil nearby must not win later.
                lastPencilHover = point
            } else if moved { selectPencilInput(); lastPencilHover = point }
            guard client.pencilMode else { canvas.clearPencilHover(); return }
            canvas.showPencilHover(at: point, distance: gesture.zOffset,
                                   altitude: gesture.altitudeAngle, azimuth: gesture.azimuthAngle(in: canvas))
            lastPencilPoint = point
            if squeezeScroll.active { moveSqueezeScroll(to: point) } else { position(point) }
            canvas.updateCursor()
        } else {
            canvas.clearPencilHover()
            if squeezeScroll.active { suppressSqueezeEnd = true; _ = endSqueezeScroll(cancelled: true) }
        }
    }
    @objc private func hover(_ gesture: UIHoverGestureRecognizer) {
        hovering = gesture.state != .ended && gesture.state != .cancelled && canvas.contentRect.contains(gesture.location(in: canvas))
        if hovering {
            canvas.showsRelativeMouseCursor = false
            let point = gesture.location(in: canvas)
            if let previous = lastPointerHover {
                if hypot(point.x - previous.x, point.y - previous.y) > 1 { selectPointerInput(); lastPointerHover = point }
            } else { lastPointerHover = point }
        } else { lastPointerHover = nil }
        if hovering && !client.lockGranted && heldButtons.isEmpty { position(gesture.location(in: canvas)) }
    }
    @objc private func pointerDrag(_ gesture: UIPanGestureRecognizer) {
        guard running, !client.lockGranted else { return }
        pointerDragActive = gesture.state == .began || gesture.state == .changed
        let rect = canvas.contentRect
        let point = gesture.location(in: canvas)
        position(CGPoint(x: min(rect.maxX - 0.001, max(rect.minX, point.x)),
                         y: min(rect.maxY - 0.001, max(rect.minY, point.y))))
    }
    private var scrollVelocity = CGPoint.zero
    private var scrollSampleTime = -Double.infinity
    private var scrollMotionTime = -Double.infinity
    @objc private func scroll(_ gesture: UIPanGestureRecognizer) {
        let delta = gesture.translation(in: canvas); gesture.setTranslation(.zero, in: canvas)
        guard running else { return }
        if gesture.state == .began || (gesture.state == .changed && hypot(delta.x, delta.y) > 0) { selectPointerInput() }
        pendingScroll?.cancel(); pendingScroll = nil; pendingScrollDelta = .zero
        lastUIKitScroll = ProcessInfo.processInfo.systemUptime
        let continuous = gesture.name == "trackpadScroll"
        if continuous { client.scrollSource = "Continuous scrolling (trackpad or smooth-scroll device)" }
        else { client.scrollSource = "Mouse wheel" }
        let direction = client.scrollingDirection(continuous: continuous)
        let now = ProcessInfo.processInfo.systemUptime
        if gesture.state == .began { scrollVelocity = .zero; scrollSampleTime = now; scrollMotionTime = -.infinity }
        if continuous, gesture.state == .began || gesture.state == .changed, hypot(delta.x, delta.y) > 0.01 {
            let reported = gesture.velocity(in: canvas)
            let dt = gesture.state == .began ? 1.0 / 60 : min(0.05, max(0.004, now - scrollSampleTime))
            let measured = hypot(reported.x, reported.y) > 1 ? reported : CGPoint(x: delta.x / dt, y: delta.y / dt)
            scrollVelocity = CGPoint(x: scrollVelocity.x * 0.35 + measured.x * 0.65,
                                     y: scrollVelocity.y * 0.35 + measured.y * 0.65)
            scrollMotionTime = now
        }
        scrollSampleTime = now
        let phase = gesture.state == .began ? 1 : gesture.state == .ended ? 3 : gesture.state == .cancelled ? 4 : 2
        client.send(RemoteInput(kind: continuous ? "trackpadScroll" : "scroll", x: delta.x * direction,
                                y: delta.y * direction, code: phase, modifiers: modifiers))
        if continuous, gesture.state == .ended, client.trackpadMomentum, client.scrollDevice != "mouse",
           now - scrollMotionTime < 0.15 {
            client.send(RemoteInput(kind: "trackpadFling", x: scrollVelocity.x * direction,
                                    y: scrollVelocity.y * direction, modifiers: modifiers))
        }
        if gesture.state == .ended || gesture.state == .cancelled { scrollVelocity = .zero }
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        guard running else { return false }
        if gestureRecognizer is UIScreenEdgePanGestureRecognizer { return event.type == .touches }
        if gestureRecognizer.name == "pointerDrag" {
            return event.allTouches?.contains(where: { $0.type == .indirectPointer }) == true && !client.lockGranted
        }
        return event.type == .scroll
    }
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        return true
    }
    private var modifiers: UInt {
        var result: UInt = 0
        if !heldKeys.isDisjoint(with: [227,231]) { result |= 1 << 20 }
        if !heldKeys.isDisjoint(with: [225,229]) { result |= 1 << 17 }
        if !heldKeys.isDisjoint(with: [224,228]) { result |= 1 << 18 }
        if !heldKeys.isDisjoint(with: [226,230]) { result |= 1 << 19 }
        return result
    }
    private func key(_ code: Int, down: Bool, reportedModifiers: UIKeyModifierFlags = []) {
        guard running else { return }
        guard !client.remoteInputSuspendedByUI else { return }
        if down { client.keyboardConnected = true; selectPointerInput(showCursor: false) }
        guard !client.textEditorFocused || client.rawSoftwareKeyboardActive else { return }
        // Forward raw Command-W as well: UIKit's shortcut action may never run.
        if code == 26 {
            let command = modifiers & (1 << 20) != 0 || reportedModifiers.contains(.command)
            if down && command {
                suppressCommandWUp = true
                if commandWGate.raw(down: true, time: ProcessInfo.processInfo.systemUptime) {
                    var flags = modifiers | (1 << 20)
                    if reportedModifiers.contains(.shift) { flags |= 1 << 17 }
                    if reportedModifiers.contains(.alternate) { flags |= 1 << 19 }
                    if reportedModifiers.contains(.control) { flags |= 1 << 18 }
                    sendCloseWindow(flags: flags)
                }
                return
            }
            if !down && suppressCommandWUp {
                suppressCommandWUp = false
                _ = commandWGate.raw(down: false, time: ProcessInfo.processInfo.systemUptime)
                return
            }
        }
        // Command-Shift-M controls this app. HID M is case-independent; consume both API deliveries and its key-up.
        if code == 16 {
            if down && !localShortcutHeld && modifiers & (1 << 20) != 0 && modifiers & (1 << 17) != 0 {
                localShortcutHeld = true
                toggleControls()
                return
            }
            if localShortcutHeld {
                if !down { localShortcutHeld = false }
                return
            }
        }
        if code == 41 {
            if !down && consumedEscape { consumedEscape = false; return }
            if down && (client.lockRequested || !client.controlsVisible || consumedEscape) {
                consumedEscape = true; client.controlsOpenedByPerson = true; client.controlsVisible = true; client.setPointerLockByUser(false); updateLock(); return
            }
        }
        // Deduplicate GCKeyboard and UIKit delivery.
        if down { guard heldKeys.insert(code).inserted else { return } }
        else { guard heldKeys.remove(code) != nil else { return } }
        client.send(RemoteInput(kind: "key", code: code, down: down, modifiers: modifiers))
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !client.textEditorFocused else { super.pressesBegan(presses, with: event); return }
        for press in presses {
            if let k = press.key {
                if !client.keyboardConnected { client.keyboardConnected = true }
                key(Int(k.keyCode.rawValue), down: true, reportedModifiers: k.modifierFlags)
            }
        }
        let unhandled = Set(presses.filter { $0.key == nil })
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard !client.textEditorFocused else { super.pressesEnded(presses, with: event); return }
        for press in presses { if let k = press.key { key(Int(k.keyCode.rawValue), down: false, reportedModifiers: k.modifierFlags) } }
        let unhandled = Set(presses.filter { $0.key == nil })
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }
    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) { pressesEnded(presses, with: event) }
}

/// Observes activity without recognizing or cancelling a handwriting gesture.
private final class PencilPresenceGesture: UIGestureRecognizer {
    var activity: ((Bool) -> Void)?
    private var contacts = Set<ObjectIdentifier>()
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        for touch in touches where touch.type == .pencil { contacts.insert(ObjectIdentifier(touch)) }
        activity?(!contacts.isEmpty)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { activity?(!contacts.isEmpty) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { end(touches) }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { end(touches) }
    private func end(_ touches: Set<UITouch>) {
        for touch in touches { contacts.remove(ObjectIdentifier(touch)) }
        activity?(!contacts.isEmpty)
        if contacts.isEmpty { state = .failed }
    }
    override func reset() { super.reset(); contacts.removeAll(); activity?(false) }
}

/// A separate relative touch surface; never creates another stream/controller.
struct PortraitTouchSurface: UIViewRepresentable {
    @ObservedObject var client: ClientModel
    /// Called whenever the touches on this surface produce scrolling (including a fling's momentum).
    var onScroll: (() -> Void)? = nil
    func makeUIView(context: Context) -> Pad { Pad() }
    func updateUIView(_ view: Pad, context: Context) {
        view.send = { [weak client] actions in
            client?.portraitTrackpadHandler?(actions)
            if actions.contains(where: { if case .scroll = $0 { return true }; if case .fling = $0 { return true }; return false }) { onScroll?() }
        }
        view.doubleClickInterval = client.hostDoubleClickInterval
        view.liveSwipes = client.hostSupportsDockSwipe
        let trackpadShown = (client.portraitWorkspaceActive && client.portraitInput == "trackpad") || client.halfFoldActive
        view.suspended = !client.connected || !trackpadShown || client.remoteInputSuspendedByUI
    }
    static func dismantleUIView(_ view: Pad, coordinator: ()) { view.cancel(); view.send = nil }
    final class Pad: UIView {
        var send: (([TouchTrackpad.Action]) -> Void)?
        var doubleClickInterval = 0.5
        var liveSwipes = false
        var suspended = false { didSet { if suspended && !oldValue { cancel() } } }
        private var policy = TouchTrackpad()
        private var contacts: [ObjectIdentifier: (id: Int, point: CGPoint)] = [:]
        private var nextID = 0
        private var hold: DispatchWorkItem?
        override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
        override init(frame: CGRect) {
            super.init(frame: frame); isMultipleTouchEnabled = true
            backgroundColor = .secondarySystemBackground
            layer.borderColor = UIColor.separator.cgColor; layer.borderWidth = 0.5
            isAccessibilityElement = true; accessibilityLabel = "Remote Mac multitouch trackpad"
            accessibilityHint = "Move one finger to move the pointer. Tap to click. Use two fingers to scroll or pinch."
        }
        required init?(coder: NSCoder) { fatalError() }
        func cancel() {
            hold?.cancel(); hold = nil
            send?(policy.cancel()); contacts.removeAll()
        }
        private func update(_ touches: Set<UITouch>, ending: Bool = false) {
            guard !suspended else { return }
            for touch in touches where touch.type == .direct {
                let key = ObjectIdentifier(touch)
                if ending { contacts[key] = nil }
                else if let contact = contacts[key] { contacts[key] = (contact.id, touch.location(in: self)) }
            }
            policy.doubleTapInterval = doubleClickInterval; policy.liveHorizontalSwipes = liveSwipes
            let points = Dictionary(uniqueKeysWithValues: contacts.values.map { ($0.id, $0.point) })
            send?(policy.update(points, time: ProcessInfo.processInfo.systemUptime))
            if !policy.canHoldToDrag { hold?.cancel(); hold = nil }
        }
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard !suspended else { return }
            for touch in touches where touch.type == .direct {
                nextID += 1; contacts[ObjectIdentifier(touch)] = (nextID, touch.location(in: self))
            }
            update(touches)
            if contacts.count == 1 && policy.canHoldToDrag {
                hold?.cancel()
                let work = DispatchWorkItem { [weak self] in
                    guard let self, !self.suspended else { return }
                    self.send?(self.policy.hold(at: ProcessInfo.processInfo.systemUptime))
                }
                hold = work; DispatchQueue.main.asyncAfter(deadline: .now() + 0.46, execute: work)
            }
        }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches) }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) { update(touches, ending: true) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancel() }
    }
}
