import Foundation
import CoreGraphics
import Darwin

/// Short-lived helper process that owns one virtual display. It talks to the
/// parent host over stdin/stdout, one JSON message per line. No AppKit, and it
/// never creates anything until the parent sends an explicit `create`.
/// All display work happens on the main queue.
enum DisplayHelper {
    static let argument = "--display-helper"

    // Main-queue state only.
    private static var display: MMVirtualDisplay?
    private static var createdID: CGDirectDisplayID = 0
    private static var createRequested = false
    private static var tearingDown = false
    private static var heartbeat = HeartbeatWatch(timeout: NativeDisplayTiming.heartbeatTimeout)
    private static var heartbeatTimer: DispatchSourceTimer?
    private static var emergencyTimer: DispatchSourceTimer?

    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        log("helper started")
        heartbeat.received(at: now())

        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler {
            if !tearingDown, heartbeat.expired(at: now()) {
                log("heartbeat expired")
                beginTeardown()
            }
        }
        timer.resume()
        heartbeatTimer = timer
        // Emergency stop works even if the host is stuck: this process owns the display, so it removes it.
        emergencyTimer = EmergencyChord.watch {
            guard !tearingDown else { return }
            log("emergency stop: \(EmergencyChord.label) held for 3 s; removing the display")
            beginTeardown()
        }

        Thread.detachNewThread {
            while let line = readLine() {
                DispatchQueue.main.async { handle(line) }
            }
            DispatchQueue.main.async {
                log("stdin closed")
                beginTeardown()
            }
        }

        dispatchMain()
    }

    private static func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    private static func log(_ message: String) {
        writeAll(STDERR_FILENO, "[display-helper] \(message)\n")
    }

    private static func send(_ event: HelperEvent) {
        let line = HelperLine.encode(event)
        guard !line.isEmpty else { return }
        writeAll(STDOUT_FILENO, line + "\n")
    }

    /// Plain write(2) with errors ignored. FileHandle.write(_: Data) raises an
    /// uncatchable Objective-C exception on EPIPE or EBADF, which would abort teardown.
    private static func writeAll(_ fd: Int32, _ text: String) {
        let bytes = Array(text.utf8)
        var offset = 0
        while offset < bytes.count {
            let n = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if n > 0 { offset += n; continue }
            if n < 0 && errno == EINTR { continue }
            return
        }
    }

    private static func handle(_ line: String) {
        guard let command = HelperLine.command(line) else { return }
        guard !tearingDown else { return }
        heartbeat.received(at: now())
        switch command {
        case .resize(let width, let height, let request):
            let accepted = display?.setLogicalWidth(width, height: height) ?? false
            log("viewport settings \(width)×\(height), accepted=\(accepted)")
            send(.oriented(request: request, accepted: accepted))
        case .orient(let portrait, let request):
            let accepted = display?.setPortrait(portrait) ?? false
            log("orientation settings applied: \(portrait ? "portrait" : "landscape"), accepted=\(accepted)")
            send(.oriented(request: request, accepted: accepted))
        case .ping:
            break
        case .stop:
            beginTeardown()
        case .create(let spec):
            create(spec)
        }
    }

    private static func create(_ spec: DisplaySpec) {
        guard !createRequested else {
            send(.failed("already created"))
            return
        }
        createRequested = true
        guard MMVirtualDisplay.isSupported() else {
            send(.failed("unsupported"))
            return
        }
        let made = MMVirtualDisplay(
            name: spec.name,
            vendorID: spec.vendorID,
            productID: spec.productID,
            serial: spec.serial,
            sizeMillimeters: CGSize(width: spec.widthMillimeters, height: spec.heightMillimeters),
            logicalWidth: spec.logicalWidth,
            logicalHeight: spec.logicalHeight,
            refreshRate: spec.refreshRate,
            onTerminate: {
                // Only meaningful while a created display is live and no teardown has begun.
                guard display != nil, !tearingDown else { return }
                log("display terminated by system")
                send(.terminated)
                exit(3)
            }
        )
        guard let made, made.displayID != 0 else {
            made?.invalidate()
            send(.failed("display creation failed"))
            return
        }
        display = made
        createdID = made.displayID
        send(.created(displayID: made.displayID))
    }

    private static func beginTeardown() {
        guard !tearingDown else { return }
        tearingDown = true
        heartbeatTimer?.cancel()
        display?.invalidate()
        display = nil
        guard createdID != 0 else { finish(confirmed: true) }
        // Under 5 s, so the host's stop timeout never has to signal a helper that is still waiting.
        let deadline = now() + 4
        pollRemoval(deadline: deadline)
    }

    private static func pollRemoval(deadline: TimeInterval) {
        if !isOnline(createdID) {
            finish(confirmed: true)
        }
        if now() >= deadline {
            log("display still online after 4 s")
            finish(confirmed: false)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { pollRemoval(deadline: deadline) }
    }

    private static func isOnline(_ id: CGDirectDisplayID) -> Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains(id)
    }

    private static func finish(confirmed: Bool) -> Never {
        send(.removed(confirmed: confirmed))
        log("exiting, removal confirmed: \(confirmed)")
        exit(0)
    }
}
