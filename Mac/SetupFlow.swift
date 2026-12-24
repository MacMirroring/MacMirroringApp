import SwiftUI
import AppKit
import AVFoundation

/// First-launch setup. Opens by itself when Screen Recording or Remote Control (Accessibility) is missing,
/// walks through each one with the floating permission guide, then hands over to the main window.
@MainActor
final class SetupFlow {
    static let shared = SetupFlow()
    private var window: NSWindow?
    private var poll: Timer?
    private static let doneKey = "SetupDoneV1"

    @discardableResult
    func showIfNeeded(host: HostModel, openMain: @escaping () -> Void) -> Bool {
        host.refreshPermissions()
        HostLog.write("Permissions at launch: screen recording \(host.screenRecordingAllowed) (system \(CGPreflightScreenCaptureAccess()), titles \(ScreenAccess.canReadOtherWindowTitles)), remote control \(host.inputAllowed)")
        // After "Restart Mac Mirroring" in the guide, pick up where setup left off.
        let resuming = UserDefaults.standard.bool(forKey: "SetupResumeV1")
        UserDefaults.standard.removeObject(forKey: "SetupResumeV1")
        guard !UserDefaults.standard.bool(forKey: Self.doneKey),
              resuming || !host.screenRecordingAllowed || !host.inputAllowed else { return false }
        show(host: host, openMain: openMain)
        return true
    }

    func show(host: HostModel, openMain: @escaping () -> Void) {
        if let window { window.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return }
        let view = SetupView(host: host) { [weak self] openMainWindow in
            UserDefaults.standard.set(true, forKey: Self.doneKey)
            self?.close()
            if openMainWindow { openMain() }
        }
        let controller = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 560, height: 660))
        window.center()
        self.window = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        HostLog.write("Setup shown")
        poll?.invalidate()
        poll = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { _ in
            MainActor.assumeIsolated { host.refreshPermissions() }
        }
    }

    /// Brings the setup window back in front, for example when a permission has just arrived.
    func bringForward() {
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        poll?.invalidate(); poll = nil
        PermissionGuide.shared.close()
        window?.orderOut(nil); window = nil
    }
}

private struct SetupView: View {
    @ObservedObject var host: HostModel
    @ObservedObject private var guide = PermissionGuide.shared.model
    let finish: (_ openMainWindow: Bool) -> Void

    private enum Step { case reveal, screen, input, ready }
    @State private var steps: [Step] = []
    @State private var page = 0
    @State private var forward = true
    @State private var logoIn = false
    @State private var wordmarkIn = false
    @State private var taglineIn = false
    @State private var controlsIn = false
    @State private var drift = false
    @State private var advancing = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let blue = Color(red: 0.25, green: 0.48, blue: 1.00)
    private let violet = Color(red: 0.55, green: 0.36, blue: 0.97)
    private let teal = Color(red: 0.18, green: 0.83, blue: 0.75)
    private let green = Color(red: 0.20, green: 0.80, blue: 0.45)

    private var dark: Bool { scheme == .dark }
    private var canvas: Color { dark ? .black : .white }
    private var ink: Color { dark ? .white : .black }
    private var step: Step { steps.indices.contains(page) ? steps[page] : .reveal }
    private var isLast: Bool { page == steps.count - 1 }

    private var granted: Bool {
        switch step {
        case .screen: host.screenRecordingAllowed
        case .input: host.inputAllowed
        default: false
        }
    }

    private var glowColors: [Color] {
        switch step {
        case .reveal: [blue, violet, teal]
        case .screen: [violet, blue, violet]
        case .input: [blue, teal, blue]
        case .ready: [green, teal, blue]
        }
    }

    var body: some View {
        ZStack {
            canvas.ignoresSafeArea()
            glow.ignoresSafeArea()
            VStack(spacing: 0) {
                ZStack {
                    pageView.id(page).transition(slide)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if steps.count > 1 { dots.padding(.bottom, 22).opacity(controlsIn ? 1 : 0) }
                actions.opacity(controlsIn ? 1 : 0).offset(y: controlsIn ? 0 : 12)
            }
            .padding(.horizontal, 56).padding(.bottom, 36).padding(.top, 20)
        }
        .frame(width: 560, height: 660)
        .task {
            // Remote control first: once it is allowed, the guide can read System Settings and point at the right row.
            let revealSeen = UserDefaults.standard.bool(forKey: "SetupRevealSeenV1")
            steps = (revealSeen ? [] : [.reveal]) + (host.inputAllowed ? [] : [.input]) + (host.screenRecordingAllowed ? [] : [.screen]) + [.ready]
            if steps.first == .reveal {
                UserDefaults.standard.set(true, forKey: "SetupRevealSeenV1")
                await playReveal()
            } else {
                logoIn = true; wordmarkIn = true; taglineIn = true
                withAnimation(.easeOut(duration: 0.5)) { controlsIn = true }
            }
        }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 9).repeatForever(autoreverses: true)) { drift = true }
        }
        .onChange(of: host.screenRecordingAllowed) { _, now in if now, step == .screen { permissionArrived() } }
        .onChange(of: host.inputAllowed) { _, now in if now, step == .input { permissionArrived() } }
    }

    // MARK: Pages

    @ViewBuilder private var pageView: some View {
        switch step {
        case .reveal:
            VStack(spacing: 0) {
                Image("WelcomeLogo").resizable().scaledToFit().frame(width: 200)
                    .shadow(color: .black.opacity(dark ? 0 : 0.18), radius: 18, y: 10)
                    .scaleEffect(logoIn ? 1 : 0.84).blur(radius: logoIn ? 0 : 18).opacity(logoIn ? 1 : 0)
                    .padding(.bottom, 38).accessibilityHidden(true)
                Text("Mac Mirroring").font(.system(size: 38, weight: .semibold)).foregroundStyle(ink)
                    .opacity(wordmarkIn ? 1 : 0).offset(y: wordmarkIn ? 0 : 10).padding(.bottom, 10)
                Text("Your Mac. Your Rules.").font(.title3).foregroundStyle(ink.opacity(0.62))
                    .opacity(taglineIn ? 1 : 0).offset(y: taglineIn ? 0 : 10)
            }
        case .screen:
            if guide.switchedOn && !host.screenRecordingAllowed {
                info(symbol: "arrow.clockwise.circle", title: "Almost done", line: "Restart Mac Mirroring to finish.")
            } else {
                info(symbol: "rectangle.on.rectangle", title: "Allow screen recording", line: "So your devices can see your Mac.")
            }
        case .input:
            info(symbol: "hand.point.up.left", title: "Allow remote control", line: "So touch and typing work.")
        case .ready:
            VStack(spacing: 26) {
                info(symbol: "checkmark.circle", title: "You're ready", line: "Pair your iPad or iPhone next.")
                StopAnytimeCard(keys: EmergencyChord.label).frame(maxWidth: 360).foregroundStyle(ink)
            }
        }
    }

    private func info(symbol: String, title: String, line: String) -> some View {
        VStack(spacing: 0) {
            Image(systemName: granted ? "checkmark.circle.fill" : symbol)
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(granted ? green : ink)
                .padding(.bottom, 30).accessibilityHidden(true)
            Text(title).font(.system(size: 34, weight: .semibold)).foregroundStyle(ink).multilineTextAlignment(.center).padding(.bottom, 12)
            Text(granted ? "Allowed." : line).font(.title3).foregroundStyle(ink.opacity(0.62)).multilineTextAlignment(.center).frame(maxWidth: 320)
        }
        .accessibilityElement(children: .combine)
    }

    private var actions: some View {
        VStack(spacing: 8) {
            Button(action: primary) {
                Text(primaryTitle).font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .foregroundStyle(canvas).background(ink, in: Capsule())
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            if step == .screen || step == .input, !granted, !(guide.switchedOn && step == .screen) {
                Button("Skip for now") { go(page + 1) }.buttonStyle(.plain).foregroundStyle(ink.opacity(0.55)).font(.callout)
            } else {
                Color.clear.frame(height: 18)
            }
        }
        .frame(maxWidth: 360)
    }

    private var primaryTitle: String {
        switch step {
        case .reveal: "Continue"
        case .screen where guide.switchedOn && !granted: "Restart Mac Mirroring"
        case .screen, .input: granted ? "Continue" : "Allow"
        case .ready: "Open Mac Mirroring"
        }
    }

    private var dots: some View {
        HStack(spacing: 7) {
            ForEach(steps.indices, id: \.self) { index in
                Capsule().fill(index == page ? ink : ink.opacity(0.25)).frame(width: index == page ? 20 : 6, height: 6)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8), value: page)
    }

    // MARK: Look

    private var glow: some View {
        let colors = glowColors
        return ZStack {
            orb(colors[0], size: 420, x: drift ? -110 : 80, y: drift ? -190 : -110)
            orb(colors[1], size: 380, x: drift ? 120 : -70, y: drift ? 50 : 130)
            orb(colors[2], size: 340, x: drift ? -50 : 100, y: drift ? 250 : 170)
        }
        .opacity(step == .reveal && !logoIn ? 0 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 1.4), value: page)
        .animation(reduceMotion ? nil : .easeOut(duration: 1.6), value: logoIn)
        .allowsHitTesting(false)
    }

    private func orb(_ color: Color, size: CGFloat, x: CGFloat, y: CGFloat) -> some View {
        Circle().fill(color.opacity(dark ? 0.42 : 0.30)).frame(width: size, height: size).blur(radius: 90).offset(x: x, y: y)
    }

    private var slide: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: SetupSlide(x: forward ? 90 : -90), identity: SetupSlide(x: 0)).combined(with: .opacity),
            removal: .modifier(active: SetupSlide(x: forward ? -90 : 90), identity: SetupSlide(x: 0)).combined(with: .opacity))
    }

    // MARK: Behaviour

    private func playReveal() async {
        if reduceMotion { logoIn = true; wordmarkIn = true; taglineIn = true; controlsIn = true; return }
        try? await Task.sleep(for: .milliseconds(350))
        SetupChime.shared.play(hz: 523.25)
        withAnimation(.spring(response: 1.0, dampingFraction: 0.82)) { logoIn = true }
        try? await Task.sleep(for: .milliseconds(750))
        withAnimation(.easeOut(duration: 0.6)) { wordmarkIn = true }
        try? await Task.sleep(for: .milliseconds(450))
        withAnimation(.easeOut(duration: 0.6)) { taglineIn = true }
        try? await Task.sleep(for: .milliseconds(500))
        withAnimation(.easeOut(duration: 0.5)) { controlsIn = true }
    }

    private func primary() {
        guard controlsIn else { return }
        switch step {
        case .reveal: go(page + 1)
        case .screen where guide.switchedOn && !granted: PermissionGuide.restartApp()
        case .screen: granted ? go(page + 1) : host.requestScreenRecordingPermission()
        case .input: granted ? go(page + 1) : host.requestInputPermission()
        case .ready: SetupChime.shared.play(hz: 1046.5, length: 0.6); finish(true)
        }
    }

    /// A permission arrived while its page was showing: chime, bring this window back, then move on.
    private func permissionArrived() {
        SetupChime.shared.play(hz: 783.99)
        SetupFlow.shared.bringForward()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(900))
            if granted { go(page + 1) }
        }
    }

    private func go(_ next: Int) {
        guard steps.indices.contains(next), !advancing else { return }
        advancing = true
        if next > page { SetupChime.shared.play(hz: [523.25, 659.25, 783.99, 1046.5][min(max(next - 1, 0), 3)]) }
        forward = next > page
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.55)) { page = next }
            advancing = false
        }
    }
}

private struct SetupSlide: ViewModifier {
    let x: CGFloat
    func body(content: Content) -> some View { content.offset(x: x) }
}

/// A short soft chime made in code, so there is no audio file.
@MainActor
final class SetupChime {
    static let shared = SetupChime()
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var ready = false

    private func prepare() {
        guard !ready else { return }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.4
        ready = (try? engine.start()) != nil
    }

    func play(hz: Double, length: Double = 0.38) {
        prepare()
        guard ready else { return }
        let frames = AVAudioFrameCount(format.sampleRate * length)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames), let data = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = frames
        for i in 0..<Int(frames) {
            let t = Double(i) / format.sampleRate
            let tone = sin(2 * .pi * hz * t) + 0.28 * sin(2 * .pi * hz * 2 * t) + 0.08 * sin(2 * .pi * hz * 3 * t)
            data[i] = Float(0.32 * min(1, t / 0.006) * exp(-t * 9) * tone)
        }
        if !player.isPlaying { player.play() }
        player.scheduleBuffer(buffer, at: nil, options: .interrupts)
    }
}
