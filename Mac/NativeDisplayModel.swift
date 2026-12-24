import Foundation
import CoreGraphics

/// Description of the virtual display the helper process should create.
struct DisplaySpec: Codable, Equatable {
    var name: String
    var vendorID: UInt32
    var productID: UInt32
    var serial: UInt32
    var widthMillimeters: Double
    var heightMillimeters: Double
    var logicalWidth: UInt32
    var logicalHeight: UInt32
    var refreshRate: Double

    static func iPadRetina(serial: UInt32, portrait: Bool = false) -> DisplaySpec {
        var spec = DisplaySpec(
            name: "Mac Mirroring Display",
            vendorID: 0x4D4D,
            productID: 0x0001,
            serial: serial,
            widthMillimeters: 263.8,
            heightMillimeters: 197.8,
            logicalWidth: 1376,
            logicalHeight: 1032,
            refreshRate: 60
        )
        if portrait {
            swap(&spec.logicalWidth, &spec.logicalHeight)
            swap(&spec.widthMillimeters, &spec.heightMillimeters)
        }
        return spec
    }
}

/// Commands sent from the parent host to the helper process.
enum HelperCommand: Codable, Equatable {
    case create(DisplaySpec)
    case resize(width: UInt32, height: UInt32, request: UUID)
    case orient(portrait: Bool, request: UUID)
    case ping
    case stop
}

/// Events sent from the helper process back to the parent host.
enum HelperEvent: Codable, Equatable {
    case created(displayID: UInt32)
    case oriented(request: UUID, accepted: Bool)
    case failed(String)
    case terminated
    case removed(confirmed: Bool)
}

/// One JSON object per line, so the parent and helper can split on newlines.
enum HelperLine {
    static func encode<T: Encodable>(_ value: T) -> String {
        guard let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else {
            return ""
        }
        return text
    }

    static func command(_ line: String) -> HelperCommand? {
        decode(line)
    }

    static func event(_ line: String) -> HelperEvent? {
        decode(line)
    }

    private static func decode<T: Decodable>(_ line: String) -> T? {
        guard let data = line.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}

enum NativeDisplayPhase: Equatable {
    case idle
    case creating
    case ready(UInt32)
    case tearingDown
    case blocked
}

/// Pure state machine for one Mac Mirroring Display. It never performs I/O;
/// the caller applies the returned decisions to the real helper process.
struct NativeDisplayLifecycle {
    private(set) var phase: NativeDisplayPhase = .idle

    /// Returns true when a create may be sent to the helper.
    mutating func beginCreate() -> Bool {
        guard phase == .idle else { return false }
        phase = .creating
        return true
    }

    /// Returns true when the display should be kept. False means the display
    /// was created after a stop began and must be released immediately.
    mutating func created(_ id: UInt32) -> Bool {
        guard phase == .creating else { return false }
        phase = .ready(id)
        return true
    }

    /// Returns true when a stop should be sent to the helper.
    mutating func beginTeardown() -> Bool {
        switch phase {
        case .creating, .ready:
            phase = .tearingDown
            return true
        case .idle, .tearingDown, .blocked:
            return false
        }
    }

    /// Helper or parent connection was lost. Returns true when teardown starts.
    mutating func lost() -> Bool {
        switch phase {
        case .creating, .ready:
            phase = .tearingDown
            return true
        case .idle, .tearingDown, .blocked:
            return false
        }
    }

    /// Ends teardown. An unconfirmed removal blocks new displays until a later
    /// check sees ours gone (`lateRemovalConfirmed`) or the host is relaunched.
    mutating func teardownFinished(removalConfirmed: Bool) {
        guard phase == .tearingDown else { return }
        phase = removalConfirmed ? .idle : .blocked
    }

    /// macOS removed the display after teardown gave up waiting. Only a fresh
    /// check that ours is no longer online may call this. Returns true when unblocked.
    mutating func lateRemovalConfirmed() -> Bool {
        guard phase == .blocked else { return false }
        phase = .idle
        return true
    }
}

/// Tracks whether the helper is still sending heartbeats.
struct HeartbeatWatch {
    let timeout: TimeInterval
    private var last: TimeInterval?

    init(timeout: TimeInterval) {
        self.timeout = timeout
    }

    mutating func received(at now: TimeInterval) {
        last = now
    }

    /// True when no heartbeat has been received, or the last one is older than the timeout.
    func expired(at now: TimeInterval) -> Bool {
        guard let last else { return true }
        return now - last > timeout
    }
}

enum NativeDisplayTiming {
    static let creation: Duration = .seconds(10)
    static let stop: Duration = .seconds(5)
    static let killGrace: Duration = .seconds(2)
    static let heartbeatInterval: Duration = .seconds(1)
    static let heartbeatTimeout: TimeInterval = 3
}

/// Only join the explicitly selected display to ours; never take an unrelated mirror set.
enum SessionMirrorPolicy {
    static func allows(ours: UInt32, target: UInt32, originalTargetSource: UInt32,
                       currentTargetSource: UInt32, currentOurSource: UInt32) -> Bool {
        ours != 0 && target != 0 && ours != target && originalTargetSource == 0
            && (currentTargetSource == 0 || currentTargetSource == ours)
            && (currentOurSource == 0 || currentOurSource == target)
    }
}
