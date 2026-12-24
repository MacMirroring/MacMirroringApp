import Foundation
import CoreGraphics
import ColorSync
import Darwin

/// Per-monitor volatile state. Never changes a profile or writes WindowServer preferences.
struct MonitorGamma: Codable {
    let uuid: String
    let red: [Float]
    let green: [Float]
    let blue: [Float]
    var valid: Bool {
        (16...4096).contains(red.count) && green.count == red.count && blue.count == red.count &&
        (red + green + blue).allSatisfy { $0.isFinite && (0...1).contains($0) }
    }
    // Zero output is necessary for OLED black; a flat0.01 still emits light.
    var blank: Bool { valid && (red + green + blue).allSatisfy { abs($0) < 0.0001 } }
    var alreadyDark: Bool { valid && (red + green + blue).allSatisfy { $0 <= 0.02 } }
    func matches(_ other: Self) -> Bool {
        uuid == other.uuid && valid && other.valid && red.count == other.red.count &&
        zip(red + green + blue, other.red + other.green + other.blue).allSatisfy { abs($0 - $1) < 0.001 }
    }
    static func identity(_ id: CGDirectDisplayID) -> String? {
        CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
    }
    static func resolve(_ uuid: String) -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count) + 8)
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        return ids.prefix(Int(count)).first { identity($0) == uuid }
    }
    static func read(_ id: CGDirectDisplayID) -> Self? {
        guard let uuid = identity(id) else { return nil }
        var r = [Float](repeating: 0, count: 4096), g = r, b = r
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, 4096, &r, &g, &b, &count) == .success, count <= 4096 else { return nil }
        let value = Self(uuid: uuid, red: Array(r.prefix(Int(count))), green: Array(g.prefix(Int(count))), blue: Array(b.prefix(Int(count))))
        return value.valid ? value : nil
    }
    /// Don't overwrite a color adjustment another app made after our blanking.
    @discardableResult func restore() -> Bool {
        guard valid, let id = Self.resolve(uuid), let current = Self.read(id) else { return false }
        if matches(current) { return true }
        guard current.blank else { return false }
        let result = red.withUnsafeBufferPointer { r in green.withUnsafeBufferPointer { g in blue.withUnsafeBufferPointer { b in
            CGSetDisplayTransferByTable(id, UInt32(red.count), r.baseAddress!, g.baseAddress!, b.baseAddress!)
        } } }
        return result == .success && Self.read(id).map(matches) == true
    }
}

private struct GammaCommand: Codable {
    var kind: String
    var snapshot: MonitorGamma? = nil
    var source: UInt32? = nil
}
private func gammaWrite(_ fd: Int32, _ text: String) {
    let bytes = Array((text + "\n").utf8)
    var offset = 0
    while offset < bytes.count {
        let n = bytes.withUnsafeBytes { Darwin.write(fd, $0.baseAddress!.advanced(by: offset), bytes.count - offset) }
        if n > 0 { offset += n } else if n < 0 && errno == EINTR { continue } else { return }
    }
}

/// Same signed executable, ordinary user process. Only the authenticated-session
/// parent can arm it over its inherited pipe. EOF, missing heartbeat and SIGTERM
/// restore the saved table. No launch item, persistent state or display creation.
enum GammaRecoveryHelper {
    static let argument = "--gamma-recovery"
    private static var saved: MonitorGamma?
    private static var lastPing = ProcessInfo.processInfo.systemUptime
    private static var timers: [DispatchSourceTimer] = []
    private static var signals: [DispatchSourceSignal] = []
    private static var finished = false
    static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { finish() }; source.resume(); signals.append(source)
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler {
            if ProcessInfo.processInfo.systemUptime - lastPing > 3 { finish() }
        }
        timer.resume(); timers.append(timer)
        // Emergency stop works even if the host is stuck: restore the saved table and exit.
        timers.append(EmergencyChord.watch {
            gammaWrite(STDOUT_FILENO, "emergency stop: \(EmergencyChord.label) held for 3 s")
            finish()
        })
        Thread.detachNewThread {
            while let line = readLine() { DispatchQueue.main.async { handle(line) } }
            DispatchQueue.main.async { finish() }
        }
        dispatchMain()
    }
    private static func handle(_ line: String) {
        guard !finished, line.utf8.count < 200_000, let data = line.data(using: .utf8),
              let message = try? JSONDecoder().decode(GammaCommand.self, from: data) else { return }
        if message.kind == "ping" { lastPing = ProcessInfo.processInfo.systemUptime; return }
        if message.kind == "stop" { finish() }
        guard message.kind == "arm", saved == nil, let snapshot = message.snapshot, snapshot.valid, !snapshot.alreadyDark,
              let source = message.source, let id = MonitorGamma.resolve(snapshot.uuid), id != source,
              CGDisplayMirrorsDisplay(id) == source,
              let current = MonitorGamma.read(id), snapshot.matches(current),
              let sourceBefore = MonitorGamma.read(source) else {
            gammaWrite(STDOUT_FILENO, "failed"); finish()
        }
        saved = snapshot // Recovery is armed BEFORE any mutation.
        let zeros = [Float](repeating: 0, count: snapshot.red.count)
        let result = zeros.withUnsafeBufferPointer {
            CGSetDisplayTransferByTable(id, UInt32(zeros.count), $0.baseAddress!, $0.baseAddress!, $0.baseAddress!)
        }
        guard result == .success, MonitorGamma.read(id)?.blank == true,
              MonitorGamma.read(source).map(sourceBefore.matches) == true else {
            gammaWrite(STDOUT_FILENO, "failed"); finish()
        }
        gammaWrite(STDOUT_FILENO, "active")
    }
    private static func finish() -> Never {
        finished = true
        let restored = saved?.restore() ?? true
        gammaWrite(STDOUT_FILENO, restored ? "restored" : "restore-unconfirmed")
        exit(restored ? 0 : 2)
    }
}

/// Parent also retains a snapshot so a killed recovery helper can be recovered
/// while the host survives. Simultaneous SIGKILL of both processes is not covered.
@MainActor final class GammaBlanking {
    private var process: Process?
    private var commands: FileHandle?
    private var output: FileHandle?
    private var ping: Timer?
    private var activity: NSObjectProtocol?
    private var snapshot: MonitorGamma?
    private var response = ""
    private var buffer = Data()
    var onLost: (() -> Void)?

    func start(targetUUID: String, source: CGDirectDisplayID, shouldStart: () -> Bool) async -> Bool {
        let cleanupDeadline = ContinuousClock.now + .milliseconds(500)
        while process != nil, commands == nil, ContinuousClock.now < cleanupDeadline {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
        }
        guard !Task.isCancelled, shouldStart(), process == nil, let target = MonitorGamma.resolve(targetUUID), target != source,
              CGDisplayMirrorsDisplay(target) == source, let saved = MonitorGamma.read(target), !saved.alreadyDark,
              let executable = Bundle.main.executableURL else { return false }
        snapshot = saved; response = ""; buffer = Data()
        let child = Process(), input = Pipe(), output = Pipe()
        child.executableURL = executable; child.arguments = [GammaRecoveryHelper.argument]
        child.standardInput = input; child.standardOutput = output; child.standardError = FileHandle.nullDevice
        self.output = output.fileHandleForReading
        self.output?.readabilityHandler = { [weak self, weak child] handle in
            let data = handle.availableData
            Task { @MainActor in
                guard let self, let child, self.process === child else { return }
                self.receive(data)
            }
        }
        child.terminationHandler = { [weak self] child in
            Task { @MainActor in
                guard let self, self.process === child else { return }
                let unexpected = self.commands != nil
                self.cleanup()
                if let snapshot = self.snapshot {
                    HostLog.write("Gamma recovery: helper exit, parent restore=\(snapshot.restore())")
                }
                self.snapshot = nil; self.process = nil
                if unexpected { self.onLost?() }
            }
        }
        process = child; commands = input.fileHandleForWriting
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do { try child.run() } catch { cleanup(); process = nil; snapshot = nil; return false }
        // Only the parent keeps the write end; EOF must follow parent death.
        input.fileHandleForReading.closeFile(); output.fileHandleForWriting.closeFile()
        activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Monitor blackout recovery")
        send(.init(kind: "arm", snapshot: saved, source: source))
        ping = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.send(.init(kind: "ping")) }
        }
        if let ping { RunLoop.main.add(ping, forMode: .common) }
        let deadline = ContinuousClock.now + .seconds(2)
        while response.isEmpty && child.isRunning && ContinuousClock.now < deadline && !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard process === child, shouldStart() else { return false }
        guard response == "active", child.isRunning, !Task.isCancelled else { stop(); return false }
        HostLog.write("Gamma blackout: physical monitor verified flat; virtual source unchanged; recovery helper armed")
        return true
    }
    /// macOS sometimes resets the monitor's table (PiP start/exit). Write zeros again in place:
    /// the recovery helper and its saved snapshot stay armed, so there is no restore-then-respawn
    /// window in which the monitor shows the desktop. Never touches a table another app changed.
    @discardableResult func reassert() -> Bool {
        guard let snapshot, process?.isRunning == true, commands != nil,
              let id = MonitorGamma.resolve(snapshot.uuid), CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay,
              let current = MonitorGamma.read(id) else { return false }
        if current.blank { return true }
        guard snapshot.matches(current) else { return false }
        let zeros = [Float](repeating: 0, count: snapshot.red.count)
        let result = zeros.withUnsafeBufferPointer {
            CGSetDisplayTransferByTable(id, UInt32(zeros.count), $0.baseAddress!, $0.baseAddress!, $0.baseAddress!)
        }
        return result == .success && MonitorGamma.read(id)?.blank == true
    }
    private func receive(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 10) {
            let line = String(decoding: buffer[..<newline], as: UTF8.self)
            buffer.removeSubrange(...newline)
            if line == "active" || line == "failed" { response = line }
            HostLog.write("Gamma recovery: \(line)")
        }
    }
    private func send(_ command: GammaCommand) {
        guard let commands, let data = try? JSONEncoder().encode(command), let line = String(data: data, encoding: .utf8) else { return }
        gammaWrite(commands.fileDescriptor, line)
    }
    func stop() {
        // Immediate per-monitor restore. The helper repeats only if still blank;
        // it won't overwrite a newer adjustment by a different color utility.
        send(.init(kind: "stop"))
        if let snapshot { HostLog.write("Gamma blackout: parent restore=\(snapshot.restore())") }
        commands?.closeFile(); commands = nil
        ping?.invalidate(); ping = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }; activity = nil
        // Keep process/snapshot until its exit confirms cleanup; don't start a
        // second helper while this one could still own a color change.
    }
    private func cleanup() {
        commands?.closeFile(); commands = nil
        output?.readabilityHandler = nil; output?.closeFile(); output = nil
        ping?.invalidate(); ping = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }; activity = nil
    }
}

/// What the session-wide blackout watchdog does after reading the monitor's table.
/// macOS resets the table at PiP start and exit, on display mode changes and sometimes with no
/// visible trigger, so the check runs for the whole blacked-out session, not only during PiP.
enum BlackoutWatch {
    enum Action: Equatable { case none, rewritten, retake, giveUp }
    /// A table that differs from the saved original belongs to another color change. Re-taking the
    /// snapshot is allowed only this many times per session, so we can't fight another app forever.
    static let retakeLimit = 3
    static func action(blank: Bool, rewroteInPlace: Bool, retakes: Int) -> Action {
        if blank { return .none }
        if rewroteInPlace { return .rewritten }
        return retakes < retakeLimit ? .retake : .giveUp
    }
}

/// Keeps reset logging to one line a second. A burst of resets is reported on the next line as a count.
struct BlackoutResetNotes {
    private var last = -Double.infinity
    private var skipped = 0
    /// Returns how many resets were skipped since the last line, or nil if this one shouldn't be logged.
    mutating func note(at now: Double) -> Int? {
        guard now - last >= 1 else { skipped += 1; return nil }
        defer { last = now; skipped = 0 }
        return skipped
    }
}

/// Hold ⌘⇧M on this Mac's own keyboard for 3 s to stop everything. The host ends the session and stops
/// sharing, the display helper removes its display and the gamma helper restores the monitor. Each process
/// watches by itself, so the stop still works when one of them is stuck. Only physical keys count
/// (HID system state), so keys typed on a connected iPad or iPhone never trigger it.
struct EmergencyHold {
    static let duration = 3.0
    private var since: Double?
    private var fired = false
    /// True once per continuous hold, when it reaches `duration`. Letting go starts over.
    mutating func update(pressed: Bool, at now: Double) -> Bool {
        guard pressed else { since = nil; fired = false; return false }
        let start = since ?? now
        since = start
        guard !fired, now - start >= Self.duration else { return false }
        fired = true
        return true
    }
}

enum EmergencyChord {
    static let label = "⌘⇧M"
    private static let keyM: CGKeyCode = 46
    static func matches(command: Bool, shift: Bool, control: Bool, option: Bool, keyDown: Bool) -> Bool {
        command && shift && !control && !option && keyDown
    }
    static var pressed: Bool {
        let flags = CGEventSource.flagsState(.hidSystemState)
        return matches(command: flags.contains(.maskCommand), shift: flags.contains(.maskShift),
                       control: flags.contains(.maskControl), option: flags.contains(.maskAlternate),
                       keyDown: CGEventSource.keyState(.hidSystemState, key: keyM))
    }
    /// Checks ten times a second on the main queue and calls `action` once per 3 s hold. Keep the timer.
    static func watch(_ action: @escaping () -> Void) -> DispatchSourceTimer {
        var hold = EmergencyHold()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1, leeway: .milliseconds(20))
        timer.setEventHandler {
            if hold.update(pressed: pressed, at: ProcessInfo.processInfo.systemUptime) { action() }
        }
        timer.resume()
        return timer
    }
}
