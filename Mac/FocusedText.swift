import AppKit
import ApplicationServices

/// Session-only metadata. Never reads field values, selected text or passwords.
final class FocusedTextBridge: @unchecked Sendable {
    private let queue = DispatchQueue(label: "BareRemote.focusedText", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var monitoring = true
    private var displayBounds = CGRect.zero
    private weak var link: RemoteLink?
    private var element: AXUIElement?
    private var token: String?
    private var last: RemoteTextFocus?
    private var lastLookupRoute: String?
    private var handled = Set<String>()
    func start(_ link: RemoteLink, displayBounds: CGRect) {
        queue.async { [self] in
            self.displayBounds = displayBounds
            timer?.cancel(); self.link = link; element = nil; token = nil; last = nil; handled.removeAll()
            if monitoring { startTimer() }
        }
    }
    private func startTimer() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.update() }
        self.timer = timer; timer.resume()
    }
    func setMonitoring(_ active: Bool) {
        queue.async { [self] in
            monitoring = active; timer?.cancel(); timer = nil
            if active, link != nil { startTimer() }
        }
    }
    func stop() { queue.async { [self] in timer?.cancel(); timer = nil; link = nil; element = nil; token = nil; last = nil; handled.removeAll(); monitoring = true } }
    private func attribute(_ element: AXUIElement, _ key: CFString) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, key, &value) == .success ? value : nil
    }
    private struct FocusedField { let element: AXUIElement; let secure: Bool }
    /// Chromium and Electron apps (Slack, VS Code) build their accessibility tree only
    /// once an assistive client asks, so their web text boxes are invisible until then.
    /// AXManualAccessibility is the narrow switch for that; once per app launch.
    private var accessibilityRequested = Set<pid_t>()
    private func requestWebAccessibility(_ app: AXUIElement, pid: pid_t) {
        guard accessibilityRequested.insert(pid).inserted else { return }
        let result = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        HostLog.write("Text focus: requested web accessibility pid=\(pid) result=\(result.rawValue)")
    }
    private func focusedEditable() -> FocusedField? {
        guard AXIsProcessTrusted(), let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }

        // The login window and password prompts belong to another process than the frontmost
        // app, so the system-wide route may return them; only a password field may.
        func elementAttribute(_ owner: AXUIElement, _ key: String, anyProcess: Bool = false) -> AXUIElement? {
            guard let value = attribute(owner, key as CFString), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            let candidate = unsafeBitCast(value, to: AXUIElement.self)
            var candidatePID: pid_t = 0
            guard AXUIElementGetPid(candidate, &candidatePID) == .success, anyProcess || candidatePID == pid else { return nil }
            AXUIElementSetMessagingTimeout(candidate, 0.1)
            return candidate
        }

        func editableAncestor(of focused: AXUIElement?, anyProcess: Bool = false) -> FocusedField? {
            var candidate = focused
            for _ in 0..<4 {
                guard let field = candidate else { return nil }
                let role = attribute(field, kAXRoleAttribute as CFString) as? String ?? ""
                let subrole = attribute(field, kAXSubroleAttribute as CFString) as? String ?? ""
                if subrole.localizedCaseInsensitiveContains("secure") {
                    // Position only. Never editable, never given a token, value never read.
                    return role == "AXTextField" ? FocusedField(element: field, secure: true) : nil
                }
                if TextFieldPolicy.supports(role: role, subrole: subrole,
                    enabled: (attribute(field, kAXEnabledAttribute as CFString) as? Bool) != false) {
                    var writable = DarwinBoolean(false)
                    if AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success, writable.boolValue {
                        return FocusedField(element: field, secure: false)
                    }
                    writable = false
                    if AXUIElementIsAttributeSettable(field, kAXValueAttribute as CFString, &writable) == .success, writable.boolValue {
                        return FocusedField(element: field, secure: false)
                    }
                    if (attribute(field, kAXIsEditableAttribute as CFString) as? Bool) == true { return FocusedField(element: field, secure: false) }
                    return nil
                }
                candidate = elementAttribute(field, kAXParentAttribute, anyProcess: anyProcess)
            }
            return nil
        }

        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        requestWebAccessibility(app, pid: pid)
        let field: FocusedField
        let route: String
        if let current = editableAncestor(of: elementAttribute(system, kAXFocusedUIElementAttribute, anyProcess: true), anyProcess: true),
           current.secure || elementPID(current.element) == pid {
            field = current; route = "system"
        } else if let current = editableAncestor(of: elementAttribute(app, kAXFocusedUIElementAttribute)) {
            // A system query can succeed with a wrapper while the app exposes the editor.
            field = current; route = "frontmost-app fallback"
        } else if let window = elementAttribute(app, kAXFocusedWindowAttribute),
                  let current = editableAncestor(of: elementAttribute(window, kAXFocusedUIElementAttribute)) {
            field = current; route = "focused-window fallback"
        } else { return nil }
        guard field.secure || NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return nil }
        let lookupRoute = "\(pid):\(route)"
        if lastLookupRoute != lookupRoute {
            lastLookupRoute = lookupRoute
            HostLog.write("Text focus lookup: \(route), pid=\(pid), secure=\(field.secure)")
        }
        return field
    }
    /// The login window, lock screen and authentication prompts always want a password and
    /// Accessibility there is unreliable, so assume the password field has focus.
    private static let loginSurfaces: Set<String> = ["com.apple.loginwindow", "com.apple.SecurityAgent"]
    private func onLoginSurface() -> Bool {
        if let id = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.loginSurfaces.contains(id) { return true }
        return Self.loginSurfaces.contains { NSRunningApplication.runningApplications(withBundleIdentifier: $0).contains { $0.isActive } }
    }
    /// Bounded search for the real password field; nil when the tree doesn't expose it.
    private func findSecureField() -> AXUIElement? {
        let apps = NSWorkspace.shared.runningApplications.filter { app in
            app.isActive || NSWorkspace.shared.frontmostApplication == app
        }
        for app in apps where Self.loginSurfaces.contains(app.bundleIdentifier ?? "") {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.1)
            var queue = [root], seen = 0
            while !queue.isEmpty, seen < 150 {
                let node = queue.removeFirst(); seen += 1
                if (attribute(node, kAXSubroleAttribute as CFString) as? String)?.localizedCaseInsensitiveContains("secure") == true { return node }
                if let children = attribute(node, kAXChildrenAttribute as CFString) as? [AXUIElement] { queue.append(contentsOf: children.prefix(30)) }
            }
        }
        return nil
    }
    /// Typical placement when the field can't be read: centred, a little below the middle.
    private var estimatedLoginRect: RemoteTextRect { RemoteTextRect(x: 0.36, y: 0.56, width: 0.28, height: 0.05) }
    private func elementPID(_ element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? pid : nil
    }
    private func fieldRect(_ field: AXUIElement) -> RemoteTextRect? {
        guard displayBounds.width > 0, displayBounds.height > 0,
              let position = attribute(field, kAXPositionAttribute as CFString), CFGetTypeID(position) == AXValueGetTypeID(),
              let size = attribute(field, kAXSizeAttribute as CFString), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, dimensions = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(position, to: AXValue.self), .cgPoint, &point),
              AXValueGetValue(unsafeBitCast(size, to: AXValue.self), .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite else { return nil }
        let visible = CGRect(origin: point, size: dimensions).intersection(displayBounds)
        guard !visible.isNull, visible.width >= 8, visible.height >= 8 else { return nil }
        let rect = RemoteTextRect(x: (visible.minX - displayBounds.minX) / displayBounds.width,
            y: (visible.minY - displayBounds.minY) / displayBounds.height,
            width: visible.width / displayBounds.width, height: visible.height / displayBounds.height)
        return rect.valid ? rect : nil
    }
    private func update() {
        let focused = focusedEditable()
        let current = focused.flatMap { $0.secure ? nil : $0.element }
        if let current {
            if element == nil || !CFEqual(element!, current) { token = UUID().uuidString; element = current }
        } else { element = nil; token = nil }
        var secure = focused?.secure == true
        var rect = focused.flatMap { fieldRect($0.element) }
        if focused == nil, onLoginSurface() {
            secure = true
            rect = findSecureField().flatMap(fieldRect) ?? estimatedLoginRect
        }
        let state = RemoteTextFocus(token: token, editable: current != nil, rect: rect,
                                    secure: secure ? true : nil)
        guard state != last else { return }; last = state
        HostLog.write("Text focus: editable=\(state.editable), secure=\(secure), rect=\(state.rect != nil)")
        if let link, let data = try? JSONEncoder().encode(state) { RemoteLink.queue.async { link.send(90, data) } }
    }
    func insert(_ insertion: RemoteTextInsertion) {
        queue.async { [self] in
            guard insertion.valid, !handled.contains(insertion.request) else { return }
            handled.insert(insertion.request)
            if handled.count > 128 { handled = [insertion.request] }
            update()
            var success = false
            if token == insertion.target, let element, let focused = focusedEditable(), !focused.secure, CFEqual(element, focused.element) {
                // Use the same HID delivery path as working remote keyboard
                // input. AX setters can return success without updating an
                // editor, and PID-only events can miss its normal input path.
                var pid: pid_t = 0
                if AXUIElementGetPid(element, &pid) == .success,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                   let source = CGEventSource(stateID: .hidSystemState) {
                    success = true
                    for units in UnicodeTextChunks.make(insertion.text) {
                        units.withUnsafeBufferPointer { pointer in
                            for down in [true, false] {
                                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { success = false; continue }
                                event.flags = []
                                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: pointer.baseAddress!)
                                event.post(tap: .cghidEventTap)
                            }
                        }
                    }
                    HostLog.write("Text entry: native Unicode keyboard events submitted")
                }

            }
            let result = RemoteTextResult(request: insertion.request, success: success,
                message: success ? "Text sent to Mac" : "The selected field changed or is unavailable. Select it again.")
            if let link, let data = try? JSONEncoder().encode(result) { RemoteLink.queue.async { link.send(92, data) } }
        }
    }
    /// Corrections may delete only the exact suffix still beside the Mac caret.
    /// A moved caret, changed field or unreadable editor rejects the correction.
    func editLive(_ edit: RemoteLiveTextEdit) {
        queue.async { [self] in
            guard edit.valid, !handled.contains(edit.request) else { return }
            handled.insert(edit.request)
            if handled.count > 128 { handled = [edit.request] }
            update()
            var success = false
            if token == edit.target, let element, let focused = focusedEditable(), !focused.secure, CFEqual(element, focused.element) {
                var pid: pid_t = 0
                var safe = edit.remove.isEmpty
                if !safe, let value = attribute(element, kAXValueAttribute as CFString) as? String,
                   let selected = attribute(element, kAXSelectedTextRangeAttribute as CFString),
                   CFGetTypeID(selected) == AXValueGetTypeID() {
                    var range = CFRange()
                    let selection = unsafeBitCast(selected, to: AXValue.self)
                    if AXValueGetValue(selection, .cfRange, &range), range.length == 0,
                       range.location >= edit.remove.utf16.count, range.location <= value.utf16.count {
                        let before = (value as NSString).substring(with: NSRange(location: range.location - edit.remove.utf16.count,
                                                                               length: edit.remove.utf16.count))
                        safe = before == edit.remove
                    }
                }
                if safe, AXUIElementGetPid(element, &pid) == .success,
                   NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                   let source = CGEventSource(stateID: .hidSystemState) {
                    success = true
                    // Native Backspace removes an extended grapheme in standard Mac editors.
                    for _ in 0..<(edit.backspace == true ? 1 : edit.remove.count) {
                        for down in [true, false] {
                            guard let event = CGEvent(keyboardEventSource: source, virtualKey: 51, keyDown: down) else { success = false; continue }
                            event.flags = []; event.post(tap: .cghidEventTap)
                        }
                    }
                    for units in UnicodeTextChunks.make(edit.insert) {
                        units.withUnsafeBufferPointer { pointer in
                            for down in [true, false] {
                                guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { success = false; continue }
                                event.flags = []
                                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: pointer.baseAddress!)
                                event.post(tap: .cghidEventTap)
                            }
                        }
                    }
                    // Let the target consume this edit before accepting its next correction.
                    Thread.sleep(forTimeInterval: 0.025)
                }
            }
            let result = RemoteTextResult(request: edit.request, success: success,
                message: success ? "" : "Typing paused. Select the Mac field again; its caret or text changed.")
            if let link, let data = try? JSONEncoder().encode(result) { RemoteLink.queue.async { link.send(99, data) } }
        }
    }
    deinit { timer?.cancel() }
}
