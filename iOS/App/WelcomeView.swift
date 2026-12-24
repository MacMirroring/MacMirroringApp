import SwiftUI
import UIKit
import AVFoundation

/// First-launch welcome. A dark (or white) canvas with a slow colour glow, a logo reveal, then three short pages.
/// "Get started" hands off to the Add Mac sheet.
struct WelcomeView: View {
    /// Called as soon as "Get started" is tapped, so the welcome is not shown again.
    let onLeave: () -> Void
    /// Called after the fade has finished and the welcome can be removed.
    let finish: () -> Void

    @State private var page = 0
    @State private var logoIn = false
    @State private var wordmarkIn = false
    @State private var taglineIn = false
    @State private var controlsIn = false
    @State private var drift = false
    @State private var forward = true
    @State private var leaving = false
    @State private var canvasOpacity = 1.0
    @State private var contentOpacity = 1.0
    @State private var glowFade = 1.0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    private struct Page {
        let symbol: String
        let title: String
        let line: String
        var footnote: String? = nil
        let glow: [Color]
    }

    private let blue = Color(red: 0.25, green: 0.48, blue: 1.00)
    private let violet = Color(red: 0.55, green: 0.36, blue: 0.97)
    private let teal = Color(red: 0.18, green: 0.83, blue: 0.75)
    private let green = Color(red: 0.20, green: 0.80, blue: 0.45)

    private var pages: [Page] {
        [
            Page(symbol: "", title: "Mac Mirroring", line: "Your Mac. Your Rules.", glow: [blue, violet, teal]),
            Page(symbol: "qrcode.viewfinder", title: "Pair once", line: "Scan the code on your Mac.", glow: [violet, blue, violet]),
            Page(symbol: "lock.shield", title: "Connect with Tailscale", line: "Or your home Wi-Fi. Your own VPN is coming soon.", glow: [blue, teal, blue]),
            Page(symbol: "checkmark.shield", title: "Private by design", line: "Direct. Encrypted. Open source.",
                 footnote: "No telemetry, no daily pings, nothing collected.", glow: [green, teal, blue]),
        ]
    }

    private var isLast: Bool { page == pages.count - 1 }
    private var dark: Bool { scheme == .dark }
    private var canvas: Color { dark ? .black : .white }
    private var ink: Color { dark ? .white : .black }

    var body: some View {
        ZStack {
            canvas.opacity(canvasOpacity).ignoresSafeArea()
            glow.opacity(glowFade).ignoresSafeArea()

            VStack(spacing: 0) {
                ZStack {
                    if page == 0 { reveal.transition(slide) } else { info(pages[page]).id(page).transition(slide) }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                dots.padding(.bottom, 22).opacity(controlsIn ? 1 : 0)

                Button { advance() } label: {
                    Text(isLast ? "Get started" : "Continue")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 54)
                        .foregroundStyle(canvas)
                        .background(ink, in: Capsule())
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
                .frame(maxWidth: 460)
                .opacity(controlsIn ? 1 : 0)
                .offset(y: controlsIn ? 0 : 12)
            }
            .opacity(contentOpacity)
        }
        .allowsHitTesting(!leaving)
        .gesture(DragGesture(minimumDistance: 30).onEnded { value in
            if value.translation.width < -40 { advance(auto: true) }
            else if value.translation.width > 40, page > 0 { go(page - 1) }
        })
        .task { await playReveal() }
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 9).repeatForever(autoreverses: true)) { drift = true }
        }
    }

    // MARK: Pieces

    private var glow: some View {
        let colors = pages[page].glow
        return ZStack {
            orb(colors[0], size: 380, x: drift ? -90 : 70, y: drift ? -200 : -120)
            orb(colors[1], size: 340, x: drift ? 110 : -60, y: drift ? 40 : 120)
            orb(colors[2], size: 300, x: drift ? -40 : 90, y: drift ? 260 : 170)
        }
        .opacity(page == 0 && !logoIn ? 0 : 1)
        .animation(reduceMotion ? nil : .easeInOut(duration: 1.4), value: page)
        .animation(reduceMotion ? nil : .easeOut(duration: 1.6), value: logoIn)
        .allowsHitTesting(false)
    }

    private func orb(_ color: Color, size: CGFloat, x: CGFloat, y: CGFloat) -> some View {
        Circle()
            .fill(color.opacity(dark ? 0.42 : 0.30))
            .frame(width: size, height: size)
            .blur(radius: 90)
            .offset(x: x, y: y)
    }

    private var reveal: some View {
        VStack(spacing: 0) {
            Image("WelcomeLogo")
                .resizable().scaledToFit()
                .frame(width: 190)
                .shadow(color: .black.opacity(dark ? 0.0 : 0.18), radius: 18, y: 10)
                .scaleEffect(logoIn ? 1 : 0.84)
                .blur(radius: logoIn ? 0 : 18)
                .opacity(logoIn ? 1 : 0)
                .padding(.bottom, 38)
                .accessibilityHidden(true)
            Text("Mac Mirroring")
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(ink)
                .opacity(wordmarkIn ? 1 : 0)
                .offset(y: wordmarkIn ? 0 : 10)
                .padding(.bottom, 10)
            Text("Your Mac. Your Rules.")
                .font(.title3)
                .foregroundStyle(ink.opacity(0.62))
                .opacity(taglineIn ? 1 : 0)
                .offset(y: taglineIn ? 0 : 10)
        }
        .padding(.horizontal, 28)
        .accessibilityElement(children: .combine)
    }

    private func info(_ item: Page) -> some View {
        VStack(spacing: 0) {
            Image(systemName: item.symbol)
                .font(.system(size: 52, weight: .light))
                .foregroundStyle(ink)
                .padding(.bottom, 30)
                .accessibilityHidden(true)
            Text(item.title)
                .font(.system(size: 36, weight: .semibold))
                .foregroundStyle(ink)
                .multilineTextAlignment(.center)
                .padding(.bottom, 12)
            Text(item.line)
                .font(.title3)
                .foregroundStyle(ink.opacity(0.62))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 280)
            if let footnote = item.footnote {
                Text(footnote)
                    .font(.footnote)
                    .foregroundStyle(ink.opacity(0.48))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 260)
                    .padding(.top, 22)
            }
        }
        .padding(.horizontal, 28)
        .accessibilityElement(children: .combine)
    }

    /// New content comes in from the right and the old content leaves to the left; going back reverses it.
    private var slide: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: SlideOffset(x: forward ? 90 : -90), identity: SlideOffset(x: 0)).combined(with: .opacity),
            removal: .modifier(active: SlideOffset(x: forward ? -90 : 90), identity: SlideOffset(x: 0)).combined(with: .opacity))
    }

    private var dots: some View {
        HStack(spacing: 7) {
            ForEach(pages.indices, id: \.self) { index in
                Capsule()
                    .fill(index == page ? ink : ink.opacity(0.25))
                    .frame(width: index == page ? 20 : 6, height: 6)
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.4, dampingFraction: 0.8), value: page)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Page \(page + 1) of \(pages.count)")
    }

    // MARK: Behaviour

    private func playReveal() async {
        if reduceMotion { logoIn = true; wordmarkIn = true; taglineIn = true; controlsIn = true; return }
        try? await Task.sleep(for: .milliseconds(350))
        UIImpactFeedbackGenerator(style: .soft).impactOccurred(intensity: 0.8)
        withAnimation(.spring(response: 1.0, dampingFraction: 0.82)) { logoIn = true }
        try? await Task.sleep(for: .milliseconds(750))
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5)
        withAnimation(.easeOut(duration: 0.6)) { wordmarkIn = true }
        try? await Task.sleep(for: .milliseconds(450))
        withAnimation(.easeOut(duration: 0.6)) { taglineIn = true }
        try? await Task.sleep(for: .milliseconds(500))
        withAnimation(.easeOut(duration: 0.5)) { controlsIn = true }
    }

    private func advance(auto: Bool = false) {
        guard controlsIn else { return }
        if isLast {
            if auto { return }
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            WelcomeSound.shared.play(.finish)
            leave()
        } else {
            go(page + 1)
        }
    }

    /// Words and button fade first, then the black fades to show home, and the glow lingers a few seconds before it fades too.
    private func leave() {
        guard !leaving else { return }
        leaving = true
        onLeave()
        Task { @MainActor in
            if reduceMotion { finish(); return }
            withAnimation(.easeInOut(duration: 0.6)) { contentOpacity = 0 }
            try? await Task.sleep(for: .milliseconds(350))
            withAnimation(.easeInOut(duration: 1.3)) { canvasOpacity = 0; glowFade = 0.7 }
            try? await Task.sleep(for: .milliseconds(3200))
            withAnimation(.easeInOut(duration: 2.2)) { glowFade = 0 }
            try? await Task.sleep(for: .milliseconds(2300))
            finish()
        }
    }

    private func go(_ next: Int) {
        UISelectionFeedbackGenerator().selectionChanged()
        WelcomeSound.shared.play(next > page ? .next(next) : .back)
        // Set the direction first so the outgoing page uses it too.
        forward = next > page
        DispatchQueue.main.async {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.55)) { page = next }
        }
    }
}

#Preview { WelcomeView(onLeave: {}, finish: {}) }

private struct SlideOffset: ViewModifier {
    let x: CGFloat
    func body(content: Content) -> some View { content.offset(x: x) }
}

/// A short soft chime, made in code so there is no audio file. Follows the silent switch and mixes with other audio.
@MainActor
final class WelcomeSound {
    static let shared = WelcomeSound()
    enum Cue { case next(Int), back, finish }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private var buffers: [String: AVAudioPCMBuffer] = [:]
    private var ready = false

    private func prepare() {
        guard !ready else { return }
        try? AVAudioSession.sharedInstance().setCategory(.ambient, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.5
        ready = (try? engine.start()) != nil
    }

    private func note(_ hz: Double, length: Double = 0.38) -> AVAudioPCMBuffer {
        let key = "\(hz)-\(length)"
        if let cached = buffers[key] { return cached }
        let frames = AVAudioFrameCount(format.sampleRate * length)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        let data = buffer.floatChannelData![0]
        for i in 0..<Int(frames) {
            let t = Double(i) / format.sampleRate
            let attack = min(1, t / 0.006)
            let decay = exp(-t * 9)
            let tone = sin(2 * .pi * hz * t) + 0.28 * sin(2 * .pi * hz * 2 * t) + 0.08 * sin(2 * .pi * hz * 3 * t)
            data[i] = Float(0.32 * attack * decay * tone)
        }
        buffers[key] = buffer
        return buffer
    }

    func play(_ cue: Cue) {
        prepare()
        guard ready else { return }
        let buffer: AVAudioPCMBuffer
        switch cue {
        case .next(let page): buffer = note([523.25, 659.25, 783.99, 1046.5][min(max(page - 1, 0), 3)])
        case .back: buffer = note(440, length: 0.28)
        case .finish: buffer = note(1046.5, length: 0.6)
        }
        if !player.isPlaying { player.play() }
        player.scheduleBuffer(buffer, at: nil, options: .interrupts)
    }
}
