import AppKit
import ApplicationServices
import CoreAudio
import OSLog

final class MacInput {
    var bounds = CGDisplayBounds(CGMainDisplayID())
    private var position = CGPoint.zero
    private var buttons = Set<Int>()
    private var keys = Set<CGKeyCode>()
    private var flags: CGEventFlags = []
    private var repeatTimer: DispatchSourceTimer?
    private var momentumTimer: DispatchSourceTimer?
    private var coast: TrackpadCoast?
    private var momentumTime = 0.0
    private var momentumStart = 0.0
    private var momentumFlags: CGEventFlags = []
    private var momentumPosition = CGPoint.zero
    private var momentumBegan = false
    private var repeatingKey: CGKeyCode?
    private var repeatOrder: [CGKeyCode] = []
    private var lastKeyboardHeartbeat = -Double.infinity
    private var repeatEnabled = false
    func keyboardHeartbeat() {
        lastKeyboardHeartbeat = now()
        repeatEnabled = true
    }
    private func scheduleRepeat() {
        repeatTimer?.cancel(); repeatTimer = nil
        guard repeatEnabled, let code = repeatOrder.last else { repeatingKey = nil; return }
        repeatingKey = code
        let delay = NSEvent.keyRepeatDelay, interval = NSEvent.keyRepeatInterval
        // A disabled repeat setting may report an effectively infinite delay.
        guard delay.isFinite, interval.isFinite, delay < 60, interval > 0 else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + max(0.05, delay), repeating: max(0.01, interval))
        timer.setEventHandler { [weak self] in self?.repeatHeldKey() }
        repeatTimer = timer; timer.resume()
    }
    func repeatHeldKey() {
        guard repeatEnabled, now() - lastKeyboardHeartbeat < 3, trusted() else { release(); return }
        guard let code = repeatingKey, keys.contains(code) else { return }
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true)
        event?.flags = flags
        event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
        post(event)
    }
    deinit { repeatTimer?.cancel(); momentumTimer?.cancel() }
    private var previousPosition = CGPoint.zero
    private var scrollRemainder = CGPoint.zero
    private var lastClick: [Int: (TimeInterval, CGPoint, Int)] = [:]
    private let postEvent: (CGEvent) -> Void
    private let trusted: () -> Bool
    private let now: () -> TimeInterval
    init(postEvent: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }, trusted: @escaping () -> Bool = { AXIsProcessTrusted() }, now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.postEvent = postEvent; self.trusted = trusted; self.now = now
    }
    private func post(_ event: CGEvent?) { if let event { postEvent(event) } }
    private lazy var dockSwipe = DockSwipe(post: postEvent)
    private static let clickLogQueue = DispatchQueue(label: "com.macmirroring.click-log", qos: .utility)
    /// Diagnostics for touch clicks: what was posted, where, and the Accessibility role under it.
    private func logClick(_ text: String, at point: CGPoint) {
        let stamp = String(format: "%@ at (%.0f, %.0f)", text, point.x, point.y)
        Self.clickLogQueue.async { HostLog.write("Click: \(stamp) • under: \(WindowGrabProbe.describe(at: point))") }
    }
    /// Same trusted HID event sink as physical keys. No AX focus/field query.
    @discardableResult func receiveKeyboard(_ edit: RemoteKeyboardEdit) -> Bool {
        guard edit.valid, trusted(), let source = CGEventSource(stateID: .hidSystemState) else { return false }
        func tap(_ code: CGKeyCode) {
            for down in [true,false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                event?.flags = flags; post(event)
            }
        }
        for _ in 0..<edit.backspaces { tap(51) }
        func unicode(_ text: String) {
            let letters = Array("abcdefghijklmnopqrstuvwxyz")
            let digits = Array("1234567890")
            let punctuation: [Character:CGKeyCode] = [" ":49,"-":27,"_":27,"=":24,"+":24,"[":33,"{":33,
                "]":30,"}":30,"\\":42,"|":42,";":41,":":41,"'":39,"\"":39,"`":50,"~":50,",":43,"<":43,".":47,">":47,"/":44,"?":44]
            for character in text {
                let lower = String(character).lowercased()
                let code: CGKeyCode
                if lower.count == 1, let first = lower.first, let index = letters.firstIndex(of:first) { code = Self.keyMap[index + 4] ?? 0 }
                else if let index = digits.firstIndex(of:character) { code = Self.keyMap[index + 30] ?? 0 }
                else { code = punctuation[character] ?? 0 }
                for units in UnicodeTextChunks.make(String(character)) {
                    units.withUnsafeBufferPointer { pointer in
                        for down in [true,false] {
                            guard let event = CGEvent(keyboardEventSource: source, virtualKey:code, keyDown:down) else { continue }
                            event.flags = flags
                            event.keyboardSetUnicodeString(stringLength:units.count, unicodeString:pointer.baseAddress!)
                            post(event)
                        }
                    }
                }
            }
        }
        var pending = ""
        for character in edit.text {
            if character == "\n" || character == "\r" || character == "\t" {
                unicode(pending); pending = ""; tap(character == "\t" ? 48 : 36)
            } else { pending.append(character) }
        }
        unicode(pending)
        return true
    }
    /// Puts the dragged items back: Escape ends the drag, then the button is let go.
    func cancelDrag() {
        guard trusted(), buttons.contains(1) else { return }
        for down in [true, false] {
            if let event = CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: down) { post(event) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            MainActor.assumeIsolated { self?.receive(RemoteInput(kind: "button", code: 1)) }
        }
    }
    func pasteClipboard() -> Bool {
        guard trusted(), let source = CGEventSource(stateID: .hidSystemState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 9, keyDown: false) else { return false }
        for event in [down, up] {
            event.flags = .maskCommand
            post(event)
        }
        return true
    }

    func receive(_ input: RemoteInput) {
        let allowed = trusted()
        if input.kind == "key", input.code == 26 {
            Logger(subsystem: "com.macmirroring", category: "shortcut-test").notice("W received: down=\(input.down, privacy: .public) command=\((input.modifiers & (1 << 20)) != 0, privacy: .public) inputAllowed=\(allowed, privacy: .public)")
        }
        guard allowed else { return }
        flags = CGEventFlags(rawValue: UInt64(input.modifiers))
        switch input.kind {
        case "move":
            position = CGPoint(x: bounds.minX + min(1, max(0, input.x)) * bounds.width,
                               y: bounds.minY + min(1, max(0, input.y)) * bounds.height)
            move()
        case "relative":
            position.x = min(bounds.maxX - 1, max(bounds.minX, position.x + input.x))
            position.y = min(bounds.maxY - 1, max(bounds.minY, position.y - input.y)); move()
        case "countedClick", "directClick":
            let target = CGPoint(x: bounds.minX + min(1, max(0, input.x)) * bounds.width,
                                 y: bounds.minY + min(1, max(0, input.y)) * bounds.height)
            // Direct touch and Pencil taps get the two-step window controls; anything else closes them.
            if input.kind == "directClick", buttons.isEmpty,
               MainActor.assumeIsolated({ WindowControlsPopup.shared.handleDirectTap(at: target, count: input.code) }) {
                logClick("direct tap used by window controls", at: target)
                return
            }
            if input.kind == "countedClick" { MainActor.assumeIsolated { WindowControlsPopup.shared.dismiss("mouse click") } }
            guard buttons.isEmpty, (1...2).contains(input.code) else {
                logClick("IGNORED count=\(input.code), held buttons \(buttons.sorted())", at: target)
                return
            }
            position = target
            logClick("count=\(input.code) posted", at: target)
            move()
            for down in [true, false] {
                let event = CGEvent(mouseEventSource: nil, mouseType: down ? .leftMouseDown : .leftMouseUp,
                                    mouseCursorPosition: position, mouseButton: .left)
                event?.flags = flags
                event?.setIntegerValueField(.mouseEventClickState, value: Int64(input.code))
                post(event)
            }
            lastClick[1] = nil
        case "button":
            if input.down { cancelMomentum(); MainActor.assumeIsolated { WindowControlsPopup.shared.dismiss("mouse button") } }
            guard (1...16).contains(input.code), let button = CGMouseButton(rawValue: UInt32(input.code - 1)) else { return }
            if input.down { buttons.insert(input.code) } else { buttons.remove(input.code) }
            if input.code <= 2 { logClick("button \(input.code) \(input.down ? "down" : "up")", at: position) }
            let type: CGEventType = input.code == 1 ? (input.down ? .leftMouseDown : .leftMouseUp) : input.code == 2 ? (input.down ? .rightMouseDown : .rightMouseUp) : (input.down ? .otherMouseDown : .otherMouseUp)
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position, mouseButton: button)
            event?.flags = flags
            event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(input.code - 1))
            let previous = lastClick[input.code]
            let now = ProcessInfo.processInfo.systemUptime
            if input.down {
                let count = previous.map { now - $0.0 < NSEvent.doubleClickInterval && hypot(position.x - $0.1.x, position.y - $0.1.y) < 4 ? min(3, $0.2 + 1) : 1 } ?? 1
                lastClick[input.code] = (now, position, count)
            }
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(lastClick[input.code]?.2 ?? 1))
            post(event)
        case "trackpadFling":
            startMomentum(x: input.x, y: input.y)
        case "scroll", "trackpadScroll":
            cancelMomentum()
            let smooth = input.kind == "trackpadScroll"
            if smooth && input.code == 1 { scrollRemainder = .zero }
            let x = max(-10000, min(10000, input.x)) + (smooth ? scrollRemainder.x : 0)
            let y = max(-10000, min(10000, input.y)) + (smooth ? scrollRemainder.y : 0)
            let dx = Int32(x), dy = Int32(y)
            if smooth { scrollRemainder = CGPoint(x: x - Double(dx), y: y - Double(dy)) }
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                wheel1: dy, wheel2: dx, wheel3: 0)
            event?.flags = flags
            if smooth {
                event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                let phase: Int64 = input.code == 1 ? 1 : input.code == 3 ? 4 : input.code == 4 ? 8 : 2
                event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            }
            post(event)
        case "key":
            guard let code = Self.keyMap[input.code] else { return }
            if input.down {
                // A second down for a held key means its release was lost: release, then press again,
                // rather than silently dropping the new tap.
                if !keys.insert(code).inserted {
                    let release = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
                    release?.flags = flags; post(release)
                }
            } else { guard keys.remove(code) != nil else { return } }
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: input.down)
            event?.flags = flags; post(event)
            // Modifiers and Caps Lock stay held; they do not autorepeat.
            if input.code < 224 && input.code != 57 {
                repeatOrder.removeAll { $0 == code }
                if input.down { repeatOrder.append(code) }
                if input.down || repeatingKey == code { scheduleRepeat() }
            }
        case "release": release()
        case "dockSwipe": dockSwipe.receive(phase: input.code, travel: input.x)
        default: break
        }
    }
    private func startMomentum(x: Double, y: Double) {
        cancelMomentum()
        let velocity = CGPoint(x: max(-6000, min(6000, x)), y: max(-6000, min(6000, y)))
        guard hypot(velocity.x, velocity.y) >= 80 else { return }
        coast = TrackpadCoast(velocity: velocity)
        momentumStart = now(); momentumTime = momentumStart
        momentumFlags = flags; momentumPosition = position; momentumBegan = false
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1.0 / 60, repeating: 1.0 / 60, leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in self?.tickMomentum() }
        momentumTimer = timer; timer.resume()
    }
    func tickMomentum() {
        guard var coast else { return }
        guard trusted(), now() - momentumStart <= 2 else { cancelMomentum(); return }
        let elapsed = max(0, now() - momentumTime); momentumTime = now()
        // Do not replay a large chunk of stale motion after a stalled main queue.
        guard elapsed <= 0.1 else { cancelMomentum(); return }
        let delta = coast.step(seconds: elapsed); self.coast = coast
        postMomentum(delta, phase: momentumBegan ? 2 : 1)
        momentumBegan = true
        if coast.finished { cancelMomentum() }
    }
    private func postMomentum(_ delta: CGPoint, phase: Int64) {
        let x = delta.x + scrollRemainder.x, y = delta.y + scrollRemainder.y
        let dx = Int32(x), dy = Int32(y)
        scrollRemainder = CGPoint(x: x - Double(dx), y: y - Double(dy))
        let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                            wheel1: dy, wheel2: dx, wheel3: 0)
        event?.flags = momentumFlags; event?.location = momentumPosition
        event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: 0)
        event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: phase)
        post(event)
    }
    func cancelMomentum() {
        momentumTimer?.cancel(); momentumTimer = nil; coast = nil
        if momentumBegan { postMomentum(.zero, phase: 3) }
        momentumBegan = false
    }
    private func move() {
        let button = buttons.sorted().first ?? 1
        let type: CGEventType = buttons.isEmpty ? .mouseMoved : button == 1 ? .leftMouseDragged : button == 2 ? .rightMouseDragged : .otherMouseDragged
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: position,
                            mouseButton: CGMouseButton(rawValue: UInt32(button - 1)) ?? .left)
        event?.flags = flags
        event?.setIntegerValueField(.mouseEventButtonNumber, value: Int64(button - 1))
        event?.setIntegerValueField(.mouseEventDeltaX, value: Int64((position.x - previousPosition.x).rounded()))
        event?.setIntegerValueField(.mouseEventDeltaY, value: Int64((position.y - previousPosition.y).rounded()))
        previousPosition = position
        post(event)
    }
    func release() {
        MainActor.assumeIsolated { WindowControlsPopup.shared.dismiss("session released") }
        cancelMomentum()
        dockSwipe.cancelIfActive()
        repeatTimer?.cancel(); repeatTimer = nil; repeatingKey = nil; repeatOrder.removeAll()
        for button in Array(buttons) { receive(RemoteInput(kind: "button", code: button, down: false)) }
        for key in keys { post(CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: false)) }
        buttons.removeAll(); keys.removeAll(); flags = []; scrollRemainder = .zero
    }
    // USB HID usages -> macOS virtual key codes (physical layout; text follows the Mac layout).
    static let keyMap: [Int: CGKeyCode] = [
        4:0,5:11,6:8,7:2,8:14,9:3,10:5,11:4,12:34,13:38,14:40,15:37,16:46,
        17:45,18:31,19:35,20:12,21:15,22:1,23:17,24:32,25:9,26:13,27:7,28:16,29:6,
        30:18,31:19,32:20,33:21,34:23,35:22,36:26,37:28,38:25,39:29,
        40:36,41:53,42:51,43:48,44:49,45:27,46:24,47:33,48:30,49:42,51:41,52:39,53:50,54:43,55:47,56:44,57:57,
        58:122,59:120,60:99,61:118,62:96,63:97,64:98,65:100,66:101,67:109,68:103,69:111,
        73:114,74:115,75:116,76:117,77:119,78:121,79:124,80:123,81:125,82:126,
        224:59,225:56,226:58,227:55,228:62,229:60,230:61,231:54,255:63
    ]
}

final class LocalAudioMute {
    static func defaultOutputName() -> String {
        var device = AudioDeviceID(0)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr else { return "Unknown" }
        address.mSelector = kAudioObjectPropertyName
        var name: Unmanaged<CFString>?
        size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &name) == noErr, let name else { return "Unknown" }
        return name.takeRetainedValue() as String
    }
    private var device = AudioDeviceID(0)
    private var original: UInt32?
    private var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    func begin() -> Bool {
        var output = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &output, 0, nil, &size, &device) == noErr,
              AudioObjectHasProperty(device, &address) else { return false }
        var writable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &address, &writable) == noErr, writable.boolValue else { return false }
        var value: UInt32 = 0; size = 4
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return false }
        original = value
        var mute: UInt32 = 1
        return AudioObjectSetPropertyData(device, &address, 0, nil, 4, &mute) == noErr
    }
    func restore() {
        guard let original else { return }
        self.original = nil
        var current: UInt32 = 0; var size: UInt32 = 4
        // Restore only a mute this session applied; do not override a user's later unmute.
        guard original == 0, AudioObjectGetPropertyData(device, &address, 0, nil, &size, &current) == noErr, current == 1 else { return }
        var value = original
        _ = AudioObjectSetPropertyData(device, &address, 0, nil, 4, &value)
    }
}


/// Public-event momentum approximation: exponential pixel velocity decay, not raw
/// macOS finger tracking. Exact integration keeps travel consistent across ticks.
struct TrackpadCoast {
    private(set) var velocity: CGPoint
    private let decay = -log(0.998) * 1000
    var finished: Bool { hypot(velocity.x, velocity.y) < 10 }
    mutating func step(seconds: Double) -> CGPoint {
        let dt = min(0.1, max(0, seconds)), attenuation = exp(-decay * dt)
        let travel = (1 - attenuation) / decay
        let delta = CGPoint(x: velocity.x * travel, y: velocity.y * travel)
        velocity.x *= attenuation; velocity.y *= attenuation
        return delta
    }
}
