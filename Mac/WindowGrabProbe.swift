import AppKit
import ApplicationServices
import CoreGraphics

/// Answers whether a touch landed on a part of a window that should move the window when dragged:
/// its title bar or toolbar background, not a control inside it. Read-only Accessibility queries.
enum WindowGrabProbe {
    /// Standard title bar height in points; unified toolbars are measured from their AXToolbar frame.
    private static let titleBarHeight: CGFloat = 32
    /// Roles that are controls the user means to press or edit, so a drag there must not move the window.
    private static let controlRoles: Set<String> = [
        kAXButtonRole, kAXTextFieldRole, kAXTextAreaRole, kAXPopUpButtonRole, kAXMenuButtonRole,
        kAXCheckBoxRole, kAXRadioButtonRole, kAXSliderRole, kAXComboBoxRole, kAXIncrementorRole,
        kAXDisclosureTriangleRole, kAXMenuBarRole, kAXMenuBarItemRole, kAXMenuItemRole, kAXTabGroupRole,
        kAXRadioGroupRole, kAXScrollBarRole, kAXValueIndicatorRole, "AXLink", "AXSearchField", "AXSegmentedControl"
    ]
    /// Bounded so a hung app can't stall the answer; the iPad stops waiting after 0.1 s anyway.
    private static let timeout: Float = 0.08

    /// `point` is in global display coordinates (top-left origin), as CGEvent uses.
    static func isWindowGrabRegion(at point: CGPoint) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success,
              let element = hit else { return false }
        AXUIElementSetMessagingTimeout(element, timeout)
        let role = string(element, kAXRoleAttribute) ?? ""
        if controlRoles.contains(role) { return false }
        let window: AXUIElement
        if role == kAXWindowRole {
            window = element
        } else {
            guard let owner = copy(element, kAXWindowAttribute), CFGetTypeID(owner) == AXUIElementGetTypeID() else { return false }
            window = owner as! AXUIElement
        }
        AXUIElementSetMessagingTimeout(window, timeout)
        guard let windowFrame = frame(of: window), windowFrame.contains(point) else { return false }
        if point.y - windowFrame.minY <= titleBarHeight { return true }
        // Unified title bar and toolbar (Finder, Safari, Mail…): the toolbar's own background drags too.
        if role == kAXToolbarRole { return true }
        if let bar = toolbar(of: window), let barFrame = frame(of: bar), barFrame.contains(point),
           role == kAXGroupRole || role == kAXStaticTextRole || role == kAXWindowRole || role.isEmpty {
            return true
        }
        return false
    }

    /// How far outside a window's frame, and how far inside it, a touch still counts as grabbing its edge.
    /// A fingertip is far larger than the few points macOS gives the resize handle.
    static let edgeOutside: CGFloat = 14
    static let edgeInside: CGFloat = 8

    /// Where to press so a drag resizes the window whose edge or corner `point` is near, or nil.
    /// `frames` are visible app windows, frontmost first, so a covered window's edge is never offered.
    /// The result sits 2 points outside the frame, where the system resize handle is.
    static func edgeSnap(at point: CGPoint, frames: [CGRect]) -> CGPoint? {
        for frame in frames {
            let zone = frame.insetBy(dx: -edgeOutside, dy: -edgeOutside)
            guard zone.contains(point) else { continue }
            let core = frame.insetBy(dx: edgeInside, dy: edgeInside)
            // Well inside the window, and nothing in front of it was hit: that window owns the touch.
            if core.contains(point) { return nil }
            var snapped = point
            if point.x <= frame.minX + edgeInside { snapped.x = frame.minX - 2 }
            else if point.x >= frame.maxX - edgeInside { snapped.x = frame.maxX + 2 }
            if point.y <= frame.minY + edgeInside { snapped.y = frame.minY - 2 }
            else if point.y >= frame.maxY - edgeInside { snapped.y = frame.maxY + 2 }
            return snapped
        }
        return nil
    }

    /// Visible, ordinary application windows from the window server, frontmost first. Excludes this app's own
    /// windows (such as the monitor cover) and anything that fills a whole display, which can't be resized.
    static func visibleWindowFrames() -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        let screens = NSScreen.screens.map(\.frame)
        return list.compactMap { info in
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  (info[kCGWindowOwnerPID as String] as? Int32) != me,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.05,
                  let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: dictionary),
                  frame.width > 60, frame.height > 40 else { return nil }
            if screens.contains(where: { abs($0.width - frame.width) < 2 && abs($0.height - frame.height) < 2 }) { return nil }
            return frame
        }
    }

    /// Diagnostics only: the Accessibility role and subrole under `point`, and its owning app.
    /// Never reads titles or values.
    static func describe(at point: CGPoint) -> String {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, timeout)
        var hit: AXUIElement?
        let result = AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit)
        guard result == .success, let element = hit else { return "no element (AX error \(result.rawValue))" }
        AXUIElementSetMessagingTimeout(element, timeout)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let app = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
        let role = string(element, kAXRoleAttribute) ?? "?"
        let subrole = string(element, kAXSubroleAttribute).map { "/\($0)" } ?? ""
        return "\(role)\(subrole) in \(app), title-bar grab=\(isWindowGrabRegion(at: point))"
    }
    private static func toolbar(of window: AXUIElement) -> AXUIElement? {
        guard let children = copy(window, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        return children.first { string($0, kAXRoleAttribute) == kAXToolbarRole }
    }
    private static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        copy(element, attribute) as? String
    }
    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue = copy(element, kAXPositionAttribute), CFGetTypeID(positionValue) == AXValueGetTypeID(),
              let sizeValue = copy(element, kAXSizeAttribute), CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
