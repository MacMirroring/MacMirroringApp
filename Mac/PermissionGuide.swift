import SwiftUI
import AppKit
import ApplicationServices

/// A small floating card that sits beside System Settings, says which switch to turn on, and closes itself
/// once the permission arrives. It never touches the switch: the person does that.
@MainActor
final class PermissionGuide {
    static let shared = PermissionGuide()

    /// Shown wherever the app asks for access, because macOS words its warning for the worst case.
    static let privacyPromise = "Mac Mirroring collects nothing: no accounts, no tracking, no servers of ours. Your screen goes only to devices you pair, encrypted."

    enum Kind: Equatable {
        case screenRecording, accessibility

        var paneURL: String {
            switch self {
            case .screenRecording: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
            case .accessibility: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            }
        }
        var symbol: String { self == .screenRecording ? "rectangle.on.rectangle" : "hand.point.up.left" }
        /// macOS 27.3 moved control of the Mac to System & App Protection Override, which takes no drops.
        private static func usesOverrideList(_ version: OperatingSystemVersion) -> Bool {
            (version.majorVersion, version.minorVersion) >= (27, 3)
        }
        func offersDrag(on version: OperatingSystemVersion) -> Bool {
            !Self.usesOverrideList(version)
        }
        func detail(on version: OperatingSystemVersion) -> String {
            switch self {
            case .screenRecording where Self.usesOverrideList(version):
                "If Mac Mirroring is already listed, remove it with −. Then click + and choose Mac Mirroring from Applications."
            case .screenRecording: "Find it under Screen & System Audio Recording and switch it on."
            case .accessibility where Self.usesOverrideList(version):
                "Click + under the list and choose Mac Mirroring. Click Override System Protections, not Choose Apps, then OK on each item and Allow."
            case .accessibility: "Find it in the list and switch it on so your device can click and type."
            }
        }
        /// The row looks on but the app is still refused. A restart usually settles it, unless the row is an old one.
        func switchedOnDetail(on version: OperatingSystemVersion) -> String {
            let restart = "macOS finishes this after Mac Mirroring restarts."
            guard self == .screenRecording, Self.usesOverrideList(version) else { return restart }
            return restart + " Still asking after that? Select it, remove it with −, then add it again with +."
        }
        @MainActor var granted: Bool {
            self == .screenRecording ? ScreenAccess.allowed : AXIsProcessTrusted()
        }
    }

    @MainActor final class Model: ObservableObject {
        @Published var kind: Kind = .screenRecording
        @Published var granted = false
        @Published var arrowPointsLeft = true
        @Published var waitedLong = false
        /// True only when the row to turn on has been located, so the arrow never points at a guess.
        @Published var pointing = false
        /// The switch in System Settings is on, but macOS has not applied it yet (Screen Recording needs a restart).
        @Published var switchedOn = false
    }

    /// Fixed so the panel never measures as empty. The card is centred in it and the rest is see-through.
    private static let panelSize = CGSize(width: 316, height: 440)
    private var highlight: NSPanel?
    /// Optional logging hook, set by the host.
    var log: ((String) -> Void)?
    private var loggedRow = false
    let model = Model()
    private var panel: NSPanel?
    private var timer: Timer?
    private var startedAt = Date()
    private var closing = false
    /// Called every second while the card is open and once more when the permission arrives.
    var onChange: (() -> Void)?

    func show(_ kind: Kind) {
        model.kind = kind; model.granted = kind.granted; model.waitedLong = false
        startedAt = Date(); closing = false
        if let url = URL(string: kind.paneURL) { NSWorkspace.shared.open(url) }
        if panel == nil { makePanel() }
        panel?.orderFrontRegardless()
        reposition(initial: true)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    func close() {
        timer?.invalidate(); timer = nil
        panel?.orderOut(nil); panel = nil
        highlight?.orderOut(nil); highlight = nil
    }

    // MARK: Panel

    private func makePanel() {
        let content = PermissionGuideCard(model: model, close: { [weak self] in self?.close() }, restart: { Self.restartApp() })
        let hosting = NSHostingView(rootView: content.frame(width: Self.panelSize.width, height: Self.panelSize.height))
        let panel = NSPanel(contentRect: NSRect(origin: .zero, size: Self.panelSize),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.isMovableByWindowBackground = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = hosting
        self.panel = panel
    }

    private func tick() {
        let granted = model.kind.granted
        if granted != model.granted { model.granted = granted; onChange?() }
        if !granted, Date().timeIntervalSince(startedAt) > 25, model.kind == .screenRecording { model.waitedLong = true }
        if granted, !closing {
            closing = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in self?.close() }
        }
        if !closing { reposition(initial: false) }
        if Date().timeIntervalSince(startedAt) > 600 { close() }
    }

    /// Puts the card beside the System Settings window, on whichever side has room.
    private func reposition(initial: Bool) {
        guard let panel, !closing || initial else { return }
        let size = panel.frame.size
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let settings = Self.settingsWindowFrame()
        // Aim at this app's own row when macOS lets us read the list, so the arrow cannot point at the wrong app.
        let ownRow = settings.flatMap { _ in Self.findOwnRow() }
        let row = ownRow?.rect
        model.switchedOn = ownRow?.switchOn == true && !model.kind.granted
        if let row, !loggedRow { loggedRow = true; log?("Permission guide: found the Mac Mirroring row") }
        model.pointing = row != nil
        let aimY = row?.midY ?? settings?.midY ?? (screen.maxY - size.height / 2 - 24)
        var origin: NSPoint
        if let settings {
            if settings.maxX + size.width - 20 <= screen.maxX {
                origin = NSPoint(x: settings.maxX - 20, y: aimY - size.height / 2)
                model.arrowPointsLeft = true
            } else if settings.minX - size.width + 20 >= screen.minX {
                origin = NSPoint(x: settings.minX - size.width + 20, y: aimY - size.height / 2)
                model.arrowPointsLeft = false
            } else {
                origin = NSPoint(x: settings.maxX - size.width - 24, y: aimY - size.height / 2)
                model.arrowPointsLeft = true
            }
        } else {
            origin = NSPoint(x: screen.maxX - size.width - 24, y: aimY - size.height / 2)
        }
        origin.y = min(max(origin.y, screen.minY + 8), screen.maxY - size.height - 8)
        if panel.frame.origin != origin { panel.setFrameOrigin(origin) }
        updateHighlight(row)
    }

    /// A see-through outline around the row to turn on. It ignores the mouse, so clicks go to the real switch.
    private func updateHighlight(_ row: NSRect?) {
        guard let row, !closing, !model.granted, !model.switchedOn else { highlight?.orderOut(nil); return }
        let frame = row.insetBy(dx: -6, dy: -4)
        if highlight == nil {
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.level = .floating; panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
            panel.ignoresMouseEvents = true; panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.contentView = NSHostingView(rootView: GuideRowOutline())
            highlight = panel
        }
        if highlight?.frame != frame { highlight?.setFrame(frame, display: true) }
        highlight?.orderFrontRegardless()
        // Keep the outline under the card.
        panel?.orderFrontRegardless()
    }

    // MARK: Finding this app's row

    private static func axValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }
    private static func axFrame(_ element: AXUIElement) -> CGRect? {
        guard let p = axValue(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = axValue(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &point), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
    private static func findText(_ element: AXUIElement, name: String, depth: Int, budget: inout Int) -> AXUIElement? {
        guard depth < 20, budget > 0 else { return nil }
        budget -= 1
        if let role = axValue(element, kAXRoleAttribute) as? String, role == kAXStaticTextRole as String {
            let text = (axValue(element, kAXValueAttribute) as? String) ?? (axValue(element, kAXTitleAttribute) as? String)
            if text == name { return element }
        }
        guard let children = axValue(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children { if let found = findText(child, name: name, depth: depth + 1, budget: &budget) { return found } }
        return nil
    }
    /// This app's row in the System Settings list, in screen coordinates (origin bottom-left). Needs the
    /// Accessibility permission, so it is only available once that has been granted.
    struct OwnRow { var rect: NSRect; var switchOn: Bool? }

    private static func findSwitch(_ element: AXUIElement, depth: Int) -> Bool? {
        guard depth < 7 else { return nil }
        if let role = axValue(element, kAXRoleAttribute) as? String, role == (kAXCheckBoxRole as String) || role == "AXSwitch",
           let value = axValue(element, kAXValueAttribute) as? NSNumber { return value.intValue == 1 }
        guard let children = axValue(element, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children { if let found = findSwitch(child, depth: depth + 1) { return found } }
        return nil
    }

    static func findOwnRow(named override: String? = nil) -> OwnRow? {
        guard AXIsProcessTrusted(),
              let pid = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.apple.systempreferences" })?.processIdentifier
        else { return nil }
        let name = override ?? FileManager.default.displayName(atPath: Bundle.main.bundlePath).replacingOccurrences(of: ".app", with: "")
        let app = AXUIElementCreateApplication(pid)
        guard let windows = axValue(app, kAXWindowsAttribute) as? [AXUIElement] else { return nil }
        var budget = 5000
        for window in windows {
            guard let text = findText(window, name: name, depth: 0, budget: &budget), let textFrame = axFrame(text) else { continue }
            // Widen to the whole row: the closest parent that is wide and not too tall.
            var rowFrame = textFrame
            var rowElement = text
            var current = text
            for _ in 0..<6 {
                guard let parent = axValue(current, kAXParentAttribute), CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
                let element = parent as! AXUIElement
                if let frame = axFrame(element), frame.height <= 96, frame.width >= textFrame.width + 120 { rowFrame = frame; rowElement = element } else { break }
                current = element
            }
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            return OwnRow(rect: NSRect(x: rowFrame.minX, y: primaryHeight - rowFrame.maxY, width: rowFrame.width, height: rowFrame.height),
                          switchOn: findSwitch(rowElement, depth: 0))
        }
        return nil
    }

    /// The largest on-screen System Settings window, in screen coordinates (origin bottom-left).
    static func settingsWindowFrame() -> NSRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        var best: NSRect?
        for info in list {
            guard (info[kCGWindowOwnerName as String] as? String) == "System Settings",
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict), bounds.width > 300, bounds.height > 200 else { continue }
            let rect = NSRect(x: bounds.minX, y: primaryHeight - bounds.maxY, width: bounds.width, height: bounds.height)
            if best == nil || rect.width * rect.height > best!.width * best!.height { best = rect }
        }
        return best
    }

    /// Screen Recording often needs the app restarted before macOS reports it as allowed.
    static func restartApp() {
        UserDefaults.standard.set(true, forKey: "SetupResumeV1")
        let path = Bundle.main.bundleURL.path
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 1.5; /usr/bin/open \"$1\"", "sh", path]
        try? task.run()
        NSApp.terminate(nil)
    }
}

private struct PermissionGuideCard: View {
    @ObservedObject var model: PermissionGuide.Model
    let close: () -> Void
    let restart: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            if model.pointing && model.arrowPointsLeft { arrow("arrow.left") }
            card
            if model.pointing && !model.arrowPointsLeft { arrow("arrow.right") }
        }
        .padding(8)
        .animation(.easeInOut(duration: 0.25), value: model.granted)
    }

    private func arrow(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 22, weight: .bold))
            .foregroundStyle(.white)
            .frame(width: 46, height: 46)
            .background(Circle().fill(model.granted ? Color.green : Color.accentColor))
            .overlay(Circle().strokeBorder(.white.opacity(0.9), lineWidth: 2))
            .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
            .frame(width: 58)
            .accessibilityHidden(true)
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Image(systemName: (model.granted || model.switchedOn) ? "checkmark.circle.fill" : model.kind.symbol)
                    .font(.system(size: 20))
                    .foregroundStyle((model.granted || model.switchedOn) ? Color.green : Color.accentColor)
                Spacer()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: 10, weight: .bold)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Close")
            }
            Text(model.granted ? "All set" : (model.switchedOn ? "Switched on" : "Turn on Mac Mirroring")).font(.headline)
            if !model.granted && model.pointing && !model.switchedOn { Text("It's the highlighted row.").font(.caption).foregroundStyle(Color.accentColor) }
            Text(model.granted ? "Mac Mirroring can use it now." : (model.switchedOn ? model.kind.switchedOnDetail(on: ProcessInfo.processInfo.operatingSystemVersion) : model.kind.detail(on: ProcessInfo.processInfo.operatingSystemVersion)))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if model.switchedOn && !model.granted {
                Button("Restart Mac Mirroring", action: restart).buttonStyle(.borderedProminent).controlSize(.regular)
            } else if !model.granted {
                if model.kind.offersDrag(on: ProcessInfo.processInfo.operatingSystemVersion) {
                    HStack(spacing: 8) {
                        Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 24, height: 24)
                        Text("Drag me into the list").font(.callout)
                    }
                    .padding(.horizontal, 10).padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 9).strokeBorder(Color.secondary.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    .onDrag { NSItemProvider(object: Bundle.main.bundleURL as NSURL) }
                    .help("If Mac Mirroring is not in the list, drag this into it.")
                }
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Waiting for permission…").font(.caption).foregroundStyle(.secondary)
                }
                if model.waitedLong {
                    Text("Switched it on? macOS may need Mac Mirroring restarted.").font(.caption).foregroundStyle(.secondary)
                    Button("Restart Mac Mirroring", action: restart).controlSize(.small)
                }
            }
            if !model.granted {
                Divider()
                Label(PermissionGuide.privacyPromise, systemImage: "lock.shield")
                    .font(.caption.weight(.semibold)).foregroundStyle(.green).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 232, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.08)))
        .shadow(color: .black.opacity(0.25), radius: 14, y: 6)
    }
}

/// Keeps the window holding this view above other apps while the view is on screen, such as the pairing QR code,
/// then puts it back to a normal window.
struct FloatingWindowHook: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { HookView() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class HookView: NSView {
        private weak var raised: NSWindow?
        private var previousLevel = NSWindow.Level.normal

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            restore()
            guard let window else { return }
            // A sheet floats with the window it is attached to.
            let target = window.sheetParent ?? window
            previousLevel = target.level
            target.level = .floating
            raised = target
        }
        override func removeFromSuperview() { restore(); super.removeFromSuperview() }
        deinit { MainActor.assumeIsolated { restore() } }
        private func restore() {
            raised?.level = previousLevel
            raised = nil
        }
    }
}


private struct GuideRowOutline: View {
    @State private var pulse = false
    var body: some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .strokeBorder(Color.accentColor, lineWidth: 3)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(Color.accentColor.opacity(pulse ? 0.20 : 0.08)))
            .shadow(color: Color.accentColor.opacity(0.7), radius: pulse ? 12 : 5)
            .onAppear { withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { pulse = true } }
    }
}


/// Whether this app may capture the screen. `CGPreflightScreenCaptureAccess()` can keep saying no after the switch
/// is on, so this also checks the one thing only an allowed app can do: read the titles of other apps' windows.
enum ScreenAccess {
    static var allowed: Bool { CGPreflightScreenCaptureAccess() || canReadOtherWindowTitles }

    static var canReadOtherWindowTitles: Bool {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return false }
        let me = Int(ProcessInfo.processInfo.processIdentifier)
        return list.contains { info in
            guard let pid = info[kCGWindowOwnerPID as String] as? Int, pid != me,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let title = info[kCGWindowName as String] as? String, !title.isEmpty else { return false }
            return true
        }
    }
}

/// How to take the Mac back, shown before anything is paired. `keys` is the emergency chord, one character per key.
struct StopAnytimeCard: View {
    let keys: String

    var body: some View {
        VStack(spacing: 10) {
            Text("Stop any time").font(.headline)
            HStack(spacing: 6) {
                ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                    Text(String(key))
                        .font(.system(size: 17, weight: .medium, design: .rounded))
                        .frame(width: 36, height: 34)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.primary.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.primary.opacity(0.18)))
                        .shadow(color: .black.opacity(0.35), radius: 0, y: 2)
                }
            }
            .accessibilityElement(children: .ignore).accessibilityLabel(keys)
            Text("Hold for 3 seconds on your Mac’s keyboard. The session ends and sharing stays off until you start it again.")
                .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14).frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.05)))
    }
}
