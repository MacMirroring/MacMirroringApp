import Foundation
import Darwin

// Standalone checks compile with GammaBlanking.swift; no display writes occur.
enum HostLog { static func write(_ message: String) {} }
@main enum GammaBlankingChecks {
    static func main() throws {
        if CommandLine.arguments.contains(GammaRecoveryHelper.argument) { GammaRecoveryHelper.run() }
        let ramp = (0..<32).map { Float($0) / 31 }
        let normal = MonitorGamma(uuid: "test", red: ramp, green: ramp, blue: ramp)
        precondition(normal.valid && !normal.blank && normal.matches(normal))
        let blank = MonitorGamma(uuid: "test", red: Array(repeating: 0, count: 32), green: Array(repeating: 0, count: 32), blue: Array(repeating: 0, count: 32))
        precondition(blank.valid && blank.blank && blank.alreadyDark && !normal.matches(blank))
        let nearBlack = MonitorGamma(uuid: "test", red: Array(repeating: 0.01, count: 32), green: Array(repeating: 0.01, count: 32), blue: Array(repeating: 0.01, count: 32))
        precondition(nearBlack.alreadyDark && !nearBlack.blank, "Do not treat0.01 as zero or overwrite another app's near-black state")
        precondition(!normal.matches(.init(uuid: "another-monitor", red: ramp, green: ramp, blue: ramp)))
        precondition(!MonitorGamma(uuid: "test", red: ramp, green: [], blue: ramp).valid)
        var invalid = ramp; invalid[0] = .nan
        precondition(!MonitorGamma(uuid: "test", red: invalid, green: ramp, blue: ramp).valid)
        invalid[0] = 1.1
        precondition(!MonitorGamma(uuid: "test", red: invalid, green: ramp, blue: ramp).valid)
        for scenario in ["eof", "heartbeat", "sigterm", "invalid-arm"] {
            let child = Process(), input = Pipe(), output = Pipe()
            child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0]); child.arguments = [GammaRecoveryHelper.argument]
            child.standardInput = input; child.standardOutput = output
            try child.run()
            input.fileHandleForReading.closeFile(); output.fileHandleForWriting.closeFile()
            if scenario == "eof" { input.fileHandleForWriting.closeFile() }
            if scenario == "sigterm" { Thread.sleep(forTimeInterval: 0.25); child.terminate() }
            if scenario == "invalid-arm" {
                input.fileHandleForWriting.write(Data("{\"kind\":\"arm\"}\n".utf8))
            }
            let deadline = Date().addingTimeInterval(5)
            while child.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
            precondition(!child.isRunning, "helper did not exit in bounded time: \(scenario)")
            precondition(child.terminationStatus == 0, "unexpected helper exit")
            let result = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            precondition(result.contains("restored"))
            input.fileHandleForWriting.closeFile()
            print("PASS recovery helper without arming: \(scenario)")
        }
        print("PASS gamma validation, target identity and newer-color-change comparison")

        // Session-wide watchdog decisions. Pure: no display access.
        precondition(BlackoutWatch.action(blank: true, rewroteInPlace: false, retakes: 0) == .none)
        precondition(BlackoutWatch.action(blank: false, rewroteInPlace: true, retakes: 0) == .rewritten)
        precondition(BlackoutWatch.action(blank: false, rewroteInPlace: true, retakes: 9) == .rewritten,
            "a reset to the saved table is always rewritten, even after the re-take limit")
        precondition(BlackoutWatch.action(blank: false, rewroteInPlace: false, retakes: 0) == .retake)
        precondition(BlackoutWatch.action(blank: false, rewroteInPlace: false, retakes: BlackoutWatch.retakeLimit - 1) == .retake)
        precondition(BlackoutWatch.action(blank: false, rewroteInPlace: false, retakes: BlackoutWatch.retakeLimit) == .giveUp,
            "never fight another color app without bound")
        var notes = BlackoutResetNotes()
        precondition(notes.note(at: 10.0) == 0)
        precondition(notes.note(at: 10.3) == nil && notes.note(at: 10.6) == nil, "at most one log line a second")
        precondition(notes.note(at: 11.1) == 2, "the next line counts the resets it skipped")
        precondition(notes.note(at: 13.0) == 0)
        print("PASS blackout watchdog policy and reset-log limiter")

        // Emergency stop: hold the chord for 3 s; fires once per hold.
        var hold = EmergencyHold()
        precondition(!hold.update(pressed: true, at: 0))
        precondition(!hold.update(pressed: true, at: 2.9), "not before 3 s")
        precondition(hold.update(pressed: true, at: 3.0), "fires at 3 s")
        precondition(!hold.update(pressed: true, at: 4.0) && !hold.update(pressed: true, at: 9.0), "only once per hold")
        precondition(!hold.update(pressed: false, at: 9.1))
        precondition(!hold.update(pressed: true, at: 10.0) && hold.update(pressed: true, at: 13.0), "a new hold fires again")
        var tapped = EmergencyHold()
        for t in stride(from: 0.0, to: 10.0, by: 0.5) { precondition(!tapped.update(pressed: Int(t * 2) % 4 != 3, at: t), "releases reset the timer") }
        precondition(EmergencyChord.matches(command: true, shift: true, control: false, option: false, keyDown: true))
        precondition(!EmergencyChord.matches(command: true, shift: true, control: true, option: false, keyDown: true), "extra modifiers don't count")
        precondition(!EmergencyChord.matches(command: true, shift: false, control: false, option: false, keyDown: true))
        precondition(!EmergencyChord.matches(command: true, shift: true, control: false, option: false, keyDown: false))
        print("PASS emergency stop hold timing and chord")
    }
}
