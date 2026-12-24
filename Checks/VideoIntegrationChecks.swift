// Opt-in integration check: uses the installed host and its existing private pairing
// file. Temporarily connects a remote session and draws an animated test window.
// Close the iPad session first. No credentials are printed or copied.
import Foundation
import AppKit
import Network
import QuartzCore

final class AnimationView: NSView {
    var phase = 0.0
    override func draw(_ dirtyRect: NSRect) {
        NSColor(calibratedHue: phase.truncatingRemainder(dividingBy: 1), saturation: 0.6, brightness: 0.7, alpha: 1).setFill()
        bounds.fill()
        NSColor.white.setFill()
        NSRect(x: 40 + sin(phase * 30) * 25, y: 60, width: 250, height: 120).fill()
    }
}

@main struct VideoSmoke {
    static var link: RemoteLink!
    static var receipt = Data()
    static var start = 0.0
    static var frames = 0
    static var lastFrames = 0
    static var scaled = false
    static var standard = false
    static var optimizedAgain = false
    static var phase = 0
    static var window: NSWindow?
    static var timer: DispatchSourceTimer?
    static func main() throws {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let code = try String(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/BareRemote/pairing-code"), encoding: .utf8)
        link = RemoteLink(NWConnection(host: "127.0.0.1", port: 49733, using: try RemoteLink.parameters(code: code.trimmingCharacters(in: .whitespacesAndNewlines))))
        link.onReady = { link.send(59, Data([1, 2])) }
        link.onPacket = { type, data in
            if type == 83 { receipt = data }
            if type == 2 {
                if start == 0 { start = ProcessInfo.processInfo.systemUptime }
                frames += 1
                let ack = receipt; receipt = Data()
                let age = ProcessInfo.processInfo.systemUptime - start
                RemoteLink.queue.asyncAfter(deadline: .now() + (age >= 3 && age < 15 ? 0.7 : 0)) { link.send(82, ack) }
            }
            if type == 44, let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                let mode = config["mode"] as? String ?? ""
                let width = config["width"] as? Int ?? 0
                if width > 0 && width < 2000 && mode != "Standard" { scaled = true }
                if mode == "Standard" { standard = true }
                if standard && mode != "Standard" { optimizedAgain = true }
                if window == nil {
                    DispatchQueue.main.async {
                        guard window == nil else { return }
                        let view = AnimationView(frame: NSRect(x: 0, y: 0, width: 700, height: 500))
                        let screen = NSScreen.screens.first { $0.frame.origin == .zero } ?? NSScreen.main!
                        let w = NSWindow(contentRect: NSRect(x: screen.frame.minX + 100, y: screen.frame.minY + 100, width: 700, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
                        w.title = "Mac Mirroring video validation"; w.contentView = view; w.orderFrontRegardless(); window = w
                        let anim = DispatchSource.makeTimerSource(queue: .main)
                        anim.schedule(deadline: .now(), repeating: 1.0 / 60)
                        anim.setEventHandler { view.phase += 0.002; view.needsDisplay = true }
                        anim.resume(); timer = anim
                    }
                }
            }
        }
        link.onClose = { reason in print("Closed: \(reason)"); Darwin.exit(1) }
        RemoteLink.queue.async { link.start() }
        let control = DispatchSource.makeTimerSource(queue: RemoteLink.queue)
        control.schedule(deadline: .now() + 1, repeating: 1)
        control.setEventHandler {
            guard start > 0 else { return }
            let age = ProcessInfo.processInfo.systemUptime - start
            print(String(format: "t=%.0fs fps=%d scaled=%@ Standard=%@ OptimizedAgain=%@", age, frames - lastFrames, String(scaled), String(standard), String(optimizedAgain)))
            fflush(stdout); lastFrames = frames
            if age > 22 && phase == 0 { phase = 1; link.send(84, Data([0])) }
            if age > 25 && phase == 1 { phase = 2; link.send(84, Data([1])) }
            if age > 29 {
                DispatchQueue.main.async { timer?.cancel(); window?.orderOut(nil) }
                let passed = scaled && standard && optimizedAgain && frames > 200
                print(passed ? "PASS: real capture, adaptive resize, live Standard/Optimized switching" : "FAIL: video integration smoke")
                link.onClose = nil; link.close("Validation complete")
                Darwin.exit(passed ? 0 : 1)
            }
        }
        control.resume()
        DispatchQueue.global().asyncAfter(deadline: .now() + 65) { print("FAIL: timed out waiting for video"); Darwin.exit(1) }
        NSApp.run()
    }
}
