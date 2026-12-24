import AppKit
import ApplicationServices
import SwiftUI

/// Two-step window controls for direct touch and Pencil, like macOS on a touchscreen: the first
/// tap on a window's close, minimize or zoom button enlarges the three buttons in place on a glass
/// capsule instead of clicking; a second tap on one of them acts through public Accessibility
/// actions. A tap anywhere else dismisses it. Mouse and trackpad input never open it.
///
/// Apple's own version is drawn by AppKit inside the target app and only for native touch input,
/// which our taps are not, so this recreates it. Geometry and motion were measured frame by frame
/// from a 60 fps recording of the native popup (macOS 27.3): buttons grow about 1.8x
/// and spread from 23 pt to about 33 pt apart, centred on the originals; the open springs with a
/// ~15% overshoot and settles in ~0.4 s; the close is a smooth ~0.27 s shrink with no bounce.
@MainActor final class WindowControlsPopup {
    static let shared = WindowControlsPopup()

    enum Kind: Int, CaseIterable { case close, minimize, zoom }
    private struct Target {
        let app: String
        let buttons: [Kind: AXUIElement]
        let enabled: [Kind: Bool]
    }
    private var panel: NSPanel?
    private var model: PopupModel?
    private var target: Target?
    private var expandedCentres: [Kind: CGPoint] = [:]   // global top-left coordinates
    private var capsuleGlobal = CGRect.zero
    private var hitRadius: CGFloat = 0
    private var dismissTimer: Timer?
    private var shownAt = 0.0

    private static let timeout: TimeInterval = 8
    /// Taps this soon after showing are the tail of the opening tap (or a double tap) and are ignored.
    private static let settle: TimeInterval = 0.35
    private static let axTimeout: Float = 0.05
    /// Extra touch area around the three buttons (the dots are 14 pt with 9 pt gaps).
    private static let touchMargin = CGSize(width: 10, height: 12)
    /// Roles a tap must never be stolen from, even right beside the traffic lights.
    private static let controlRoles: Set<String> = [
        kAXButtonRole, kAXCheckBoxRole, kAXRadioButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole, kAXTextFieldRole,
        kAXTextAreaRole, kAXComboBoxRole, kAXSliderRole, kAXIncrementorRole, kAXRadioGroupRole, kAXTabGroupRole,
        kAXMenuBarRole, kAXMenuBarItemRole, kAXMenuItemRole, kAXDisclosureTriangleRole, "AXLink", "AXSearchField", "AXSegmentedControl"
    ]

    var isVisible: Bool { panel != nil }

    /// Returns true when the tap was used here and must not reach the Mac as a click.
    /// `point` is in global display coordinates (top-left origin), as CGEvent uses.
    func handleDirectTap(at point: CGPoint, count: Int) -> Bool {
        if isVisible {
            // The second half of a double tap is not a deliberate choice.
            if count > 1 || ProcessInfo.processInfo.systemUptime - shownAt < Self.settle { return true }
            if let kind = kind(at: point) { perform(kind) } else { dismiss("tap outside") }
            return true
        }
        guard AXIsProcessTrusted(), let found = trafficLights(at: point) else { return false }
        show(found.target, originals: found.frames)
        return true
    }

    func dismiss(_ reason: String) {
        guard let panel, let model else { return }
        dismissTimer?.invalidate(); dismissTimer = nil
        HostLog.write("Window controls: dismissed (\(reason))")
        self.panel = nil; self.model = nil; target = nil; expandedCentres = [:]
        // Apple's close: a smooth shrink back into the small buttons, no bounce.
        withAnimation(.easeInOut(duration: 0.27)) { model.expanded = false }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { panel.orderOut(nil) }
    }

    /// The enlarged button under a tap: the nearest one, if the tap is on the capsule or close to a button.
    private func kind(at point: CGPoint) -> Kind? {
        let nearest = expandedCentres.min { hypot($0.value.x - point.x, $0.value.y - point.y) < hypot($1.value.x - point.x, $1.value.y - point.y) }
        guard let nearest else { return nil }
        let distance = hypot(nearest.value.x - point.x, nearest.value.y - point.y)
        return capsuleGlobal.insetBy(dx: -6, dy: -6).contains(point) || distance <= hitRadius ? nearest.key : nil
    }

    // MARK: Finding the window's buttons

    private func trafficLights(at point: CGPoint) -> (target: Target, frames: [Kind: CGRect])? {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, Self.axTimeout)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(point.x), Float(point.y), &hit) == .success, let element = hit else { return nil }
        AXUIElementSetMessagingTimeout(element, Self.axTimeout)
        let windowButtons: Set<String> = [kAXCloseButtonSubrole, kAXMinimizeButtonSubrole, kAXZoomButtonSubrole, kAXFullScreenButtonSubrole]
        let role = Self.string(element, kAXRoleAttribute) ?? ""
        let onWindowButton = role == kAXButtonRole && Self.string(element, kAXSubroleAttribute).map(windowButtons.contains) == true
        // A fingertip is far less precise than a 14 pt dot: a tap beside the buttons still counts,
        // but never one on another real control (a toolbar button, a search field…).
        if !onWindowButton && Self.controlRoles.contains(role) { return nil }
        guard let window = Self.window(of: element, role: role) else { return nil }
        AXUIElementSetMessagingTimeout(window, Self.axTimeout)
        var buttons: [Kind: AXUIElement] = [:], enabled: [Kind: Bool] = [:], frames: [Kind: CGRect] = [:]
        for (kind, attribute) in [(Kind.close, kAXCloseButtonAttribute), (.minimize, kAXMinimizeButtonAttribute), (.zoom, kAXZoomButtonAttribute)] {
            guard let value = Self.copy(window, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { continue }
            let button = value as! AXUIElement
            buttons[kind] = button
            enabled[kind] = (Self.copy(button, kAXEnabledAttribute) as? Bool) ?? true
            frames[kind] = Self.frame(of: button)
        }
        guard !buttons.isEmpty, !frames.isEmpty else { return nil }
        if !onWindowButton {
            let area = frames.values.reduce(CGRect.null) { $0.union($1) }.insetBy(dx: -Self.touchMargin.width, dy: -Self.touchMargin.height)
            guard area.contains(point) else { return nil }
        }
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        let app = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid \(pid)"
        return (Target(app: app, buttons: buttons, enabled: enabled), frames)
    }

    /// The window an element belongs to: itself, its window attribute, or the nearest window ancestor.
    private static func window(of element: AXUIElement, role: String) -> AXUIElement? {
        if role == kAXWindowRole { return element }
        if let owner = copy(element, kAXWindowAttribute), CFGetTypeID(owner) == AXUIElementGetTypeID() { return (owner as! AXUIElement) }
        var current = element
        for _ in 0..<8 {
            guard let parent = copy(current, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
            current = parent as! AXUIElement
            AXUIElementSetMessagingTimeout(current, axTimeout)
            if string(current, kAXRoleAttribute) == kAXWindowRole { return current }
        }
        return nil
    }

    // MARK: Showing

    private func show(_ found: Target, originals frames: [Kind: CGRect]) {
        // Original layout from Accessibility; fill in any missing button at the standard 23 pt pitch.
        let known = frames.sorted { $0.key.rawValue < $1.key.rawValue }
        let reference = known[0]
        let d0 = max(10, min(reference.value.width, reference.value.height) - 2)   // visible dot inside its frame
        let pitch0: CGFloat = known.count > 1
            ? (known[known.count - 1].value.midX - known[0].value.midX) / CGFloat(known[known.count - 1].key.rawValue - known[0].key.rawValue)
            : 23
        var centres0: [Kind: CGPoint] = [:]
        for kind in Kind.allCases {
            centres0[kind] = frames[kind].map { CGPoint(x: $0.midX, y: $0.midY) }
                ?? CGPoint(x: reference.value.midX + CGFloat(kind.rawValue - reference.key.rawValue) * pitch0, y: reference.value.midY)
        }
        let groupCentre = CGPoint(x: (centres0[.close]!.x + centres0[.zoom]!.x) / 2, y: centres0[.close]!.y)
        // Measured proportions of the native popup.
        let d1 = (d0 * 1.82).rounded()
        let pitch1 = (pitch0 * 1.45).rounded()
        let padX = (d0 * 0.57).rounded(), padY = (d0 * 0.5).rounded()
        let capsule = CGSize(width: 2 * pitch1 + d1 + 2 * padX, height: d1 + 2 * padY)
        capsuleGlobal = CGRect(x: groupCentre.x - capsule.width / 2, y: groupCentre.y - capsule.height / 2, width: capsule.width, height: capsule.height)
        var centres1: [Kind: CGPoint] = [:]
        for kind in Kind.allCases { centres1[kind] = CGPoint(x: groupCentre.x + CGFloat(kind.rawValue - 1) * pitch1, y: groupCentre.y) }

        // Room for the spring overshoot and the soft shadow.
        let panelGlobal = capsuleGlobal.insetBy(dx: -capsule.width * 0.25, dy: -capsule.height * 0.6)
        let local = { (p: CGPoint) in CGPoint(x: p.x - panelGlobal.minX, y: p.y - panelGlobal.minY) }
        let layout = PopupLayout(
            collapsed: Kind.allCases.map { local(centres0[$0]!) }, expanded: Kind.allCases.map { local(centres1[$0]!) },
            collapsedDiameter: d0, expandedDiameter: d1,
            collapsedCapsule: CGSize(width: 2 * pitch0 + d0 + 4, height: d0 + 4),
            expandedCapsule: capsule, centre: local(groupCentre),
            enabled: Kind.allCases.map { found.buttons[$0] != nil && found.enabled[$0] != false })

        let model = PopupModel()
        let panel = NSPanel(contentRect: Self.cocoaRect(panelGlobal), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .transient, .ignoresCycle, .fullScreenAuxiliary]
        let hosting = NSHostingView(rootView: PopupView(model: model, layout: layout) { [weak self] kind in self?.perform(kind) })
        hosting.frame = NSRect(origin: .zero, size: panelGlobal.size)
        panel.contentView = hosting
        panel.orderFrontRegardless()
        // Apple's open: an underdamped spring that overshoots ~15% and settles in ~0.4 s.
        DispatchQueue.main.async {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.58)) { model.expanded = true }
        }
        self.panel = panel; self.model = model; target = found; expandedCentres = centres1
        hitRadius = pitch1 / 2 + 4
        shownAt = ProcessInfo.processInfo.systemUptime
        dismissTimer?.invalidate()
        dismissTimer = Timer.scheduledTimer(withTimeInterval: Self.timeout, repeats: false) { _ in
            Task { @MainActor in WindowControlsPopup.shared.dismiss("timeout") }
        }
        HostLog.write(String(format: "Window controls: shown for %@ around (%.0f, %.0f), button %.0f pt → %.0f pt",
                             found.app, groupCentre.x, groupCentre.y, d0, d1))
    }

    // MARK: Acting

    private func perform(_ kind: Kind) {
        guard let target else { return }
        let name = ["close", "minimize", "zoom"][kind.rawValue]
        defer { dismiss("pressed \(name)") }
        guard let button = target.buttons[kind], target.enabled[kind] != false else {
            HostLog.write("Window controls: \(name) unavailable for \(target.app)")
            return
        }
        AXUIElementSetMessagingTimeout(button, 0.5)
        let result = AXUIElementPerformAction(button, kAXPressAction as CFString)
        HostLog.write("Window controls: \(name) in \(target.app) → AX result \(result.rawValue)")
    }

    // MARK: Geometry and Accessibility helpers

    /// Converts global top-left coordinates to AppKit's bottom-left screen coordinates.
    private static func cocoaRect(_ rect: CGRect) -> NSRect {
        let primaryHeight = CGDisplayBounds(CGMainDisplayID()).height
        return NSRect(x: rect.minX, y: primaryHeight - rect.maxY, width: rect.width, height: rect.height)
    }
    private static func copy(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
    private static func string(_ element: AXUIElement, _ attribute: String) -> String? { copy(element, attribute) as? String }
    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let positionValue = copy(element, kAXPositionAttribute), CFGetTypeID(positionValue) == AXValueGetTypeID(),
              let sizeValue = copy(element, kAXSizeAttribute), CFGetTypeID(sizeValue) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}

// MARK: - Drawing

@MainActor private final class PopupModel: ObservableObject {
    @Published var expanded = false
}

/// Panel-local, top-left coordinates for the collapsed (window's own buttons) and expanded states.
private struct PopupLayout {
    let collapsed: [CGPoint]
    let expanded: [CGPoint]
    let collapsedDiameter: CGFloat
    let expandedDiameter: CGFloat
    let collapsedCapsule: CGSize
    let expandedCapsule: CGSize
    let centre: CGPoint
    let enabled: [Bool]
}

private struct PopupView: View {
    @ObservedObject var model: PopupModel
    let layout: PopupLayout
    let onPress: (WindowControlsPopup.Kind) -> Void

    var body: some View {
        let open = model.expanded
        let capsule = open ? layout.expandedCapsule : layout.collapsedCapsule
        ZStack(alignment: .topLeading) {
            Color.clear
            GlassCapsule()
                .frame(width: capsule.width, height: capsule.height)
                .opacity(open ? 1 : 0)
                .position(layout.centre)
            ForEach(WindowControlsPopup.Kind.allCases, id: \.rawValue) { kind in
                let i = kind.rawValue
                let d = open ? layout.expandedDiameter : layout.collapsedDiameter
                WindowButtonFace(kind: kind, enabled: layout.enabled[i], glyphOpacity: open ? 1 : 0)
                    .frame(width: d, height: d)
                    .position(open ? layout.expanded[i] : layout.collapsed[i])
                    .contentShape(Circle())
                    .onTapGesture { if layout.enabled[i] { onPress(kind) } }
            }
        }
        .ignoresSafeArea()
    }
}

/// The capsule behind the enlarged buttons: Liquid Glass where available, like the native popup.
private struct GlassCapsule: View {
    var body: some View {
        if #available(macOS 26.0, *) {
            Capsule().fill(.clear)
                .glassEffect(.regular, in: Capsule())
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        } else {
            Capsule().fill(.ultraThinMaterial)
                .overlay(Capsule().strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
        }
    }
}

/// One traffic-light button: glossy fill, lighter at the top, with its dark glyph.
private struct WindowButtonFace: View {
    let kind: WindowControlsPopup.Kind
    let enabled: Bool
    let glyphOpacity: Double

    private var colour: Color {
        guard enabled else { return Color(white: 0.6) }
        switch kind {
        case .close: return Color(red: 1.0, green: 0.37, blue: 0.34)
        case .minimize: return Color(red: 1.0, green: 0.74, blue: 0.18)
        case .zoom: return Color(red: 0.16, green: 0.78, blue: 0.25)
        }
    }
    private var glyphColour: Color {
        switch kind {
        case .close: return Color(red: 0.45, green: 0.02, blue: 0.0)
        case .minimize: return Color(red: 0.55, green: 0.25, blue: 0.0)
        case .zoom: return Color(red: 0.0, green: 0.30, blue: 0.0)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let d = min(proxy.size.width, proxy.size.height)
            ZStack {
                Circle().fill(LinearGradient(colors: [colour.opacity(0.85), colour], startPoint: .top, endPoint: .bottom))
                Circle().fill(LinearGradient(colors: [.white.opacity(0.35), .clear], startPoint: .top, endPoint: .center))
                    .padding(d * 0.08)
                Circle().strokeBorder(.black.opacity(0.12), lineWidth: max(0.5, d * 0.03))
                Glyph(kind: kind)
                    .fill(glyphColour.opacity(enabled ? 0.85 : 0.35))
                    .frame(width: d * 0.42, height: d * 0.42)
                    .opacity(glyphOpacity)
            }
            .frame(width: d, height: d)
        }
    }
}

/// ✕ for close, − for minimize, and the two-triangle full-screen glyph for zoom.
private struct Glyph: Shape {
    let kind: WindowControlsPopup.Kind
    func path(in r: CGRect) -> Path {
        var p = Path()
        let w = r.width, t = w * 0.16
        switch kind {
        case .close:
            for (a, b) in [(CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.maxY)), (CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY))] {
                p.addPath(Path { line in line.move(to: a); line.addLine(to: b) }.strokedPath(StrokeStyle(lineWidth: t, lineCap: .round)))
            }
        case .minimize:
            p.addRoundedRect(in: CGRect(x: r.minX, y: r.midY - t / 2, width: w, height: t), cornerSize: CGSize(width: t / 2, height: t / 2))
        case .zoom:
            let g = w * 0.14
            p.move(to: CGPoint(x: r.minX, y: r.minY)); p.addLine(to: CGPoint(x: r.maxX - g, y: r.minY)); p.addLine(to: CGPoint(x: r.minX, y: r.maxY - g)); p.closeSubpath()
            p.move(to: CGPoint(x: r.maxX, y: r.maxY)); p.addLine(to: CGPoint(x: r.minX + g, y: r.maxY)); p.addLine(to: CGPoint(x: r.maxX, y: r.minY + g)); p.closeSubpath()
        }
        return p
    }
}
