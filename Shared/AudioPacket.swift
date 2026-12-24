import Foundation

struct AudioCaptureStatus: Codable {
    var packets: Int
    var peak: Float
    var sent: Int
    var dropped: Int
}
struct AudioPlaybackStatus: Codable {
    var packets: Int
    var framesPlayed: Int
    var peak: Float
    var route: String
    var volume: Float
    var state: String
    var source: String
    var queuedMilliseconds: Double = 0
    var outputMilliseconds: Double = 0
    var ioMilliseconds: Double = 0
    var underruns: Int = 0
    var resets: Int = 0
    var codec: String = "PCM Float32"
    var targetMilliseconds: Double? = nil
}
enum AudioPacket {
    static let rate = 48_000
    static func frames(_ data: Data, signed16: Bool = false) -> Int? {
        guard data.count >= 12 else { return nil }
        func integer(_ at: Int) -> Int { data[at..<at + 4].reduce(0) { ($0 << 8) | Int($1) } }
        let frames = integer(4)
        guard integer(0) == rate, integer(8) == 2, frames > 0, frames <= 8192, data.count == 12 + frames * (signed16 ? 4 : 8) else { return nil }
        return frames
    }
    static func signed16(_ data: Data) -> Data? {
        guard let frames = frames(data) else { return nil }
        var output = Data(count: 12 + frames * 4)
        output.replaceSubrange(0..<12, with: data.prefix(12))
        data.withUnsafeBytes { bytes in
            output.withUnsafeMutableBytes { compact in
                for index in 0..<(frames * 2) {
                    let value = bytes.loadUnaligned(fromByteOffset: 12 + index * 4, as: Float.self)
                    let limited = value.isFinite ? min(1, max(-1, value)) : 0
                    compact.storeBytes(of: Int16((limited * 32767).rounded()).littleEndian,
                                       toByteOffset: 12 + index * 2, as: Int16.self)
                }
            }
        }
        return output
    }
    // A short, user-triggered test sound. Never used as a background keepalive.
    static func testTone() -> [Data] {
        (0..<4).map { part in
            let frames = 2400
            var packet = Data()
            for number in [UInt32(rate), UInt32(frames), UInt32(2)] {
                var big = number.bigEndian; packet.append(Data(bytes: &big, count: 4))
            }
            let samples: [Float] = (0..<frames).map { frame in
                let index = part * frames + frame
                let envelope = min(1, min(Double(index) / 240, Double(9600 - index) / 240))
                return Float(sin(Double(index) * 440 * 2 * .pi / Double(rate)) * 0.12 * envelope)
            }
            samples.withUnsafeBytes { bytes in packet.append(contentsOf: bytes); packet.append(contentsOf: bytes) }
            return packet
        }
    }
}
struct RealtimeAudioQueue {
    private var packets: [Data] = []
    private(set) var bytes = 0
    private(set) var dropped = 0
    var limit = 48_000
    mutating func append(_ packet: Data) {
        packets.append(packet); bytes += packet.count
        // Keep the newest packet even when one capture callback exceeds the normal budget.
        while bytes > limit && packets.count > 1 {
            bytes -= packets.removeFirst().count; dropped += 1
        }
    }
    mutating func pop() -> Data? {
        guard !packets.isEmpty else { return nil }
        let packet = packets.removeFirst(); bytes -= packet.count; return packet
    }
    mutating func clear() { packets.removeAll(); bytes = 0 }
}

/// A small, bounded music-friendly buffer. Arrival jitter increases protection;
/// sustained healthy delivery slowly reduces it. Silence is not network failure.
struct AudioPlayoutPolicy {
    private(set) var targetFrames = 2880 // 60 ms at 48 kHz
    private var lastArrival: Double?
    private var previousFrames = 0
    private var jitter = 0.0
    private var healthyPackets = 0
    var maximumFrames: Int { max(14_400, targetFrames + 9600) } // at least 300 ms
    var primeDelay: Double { Double(targetFrames) / 48_000 }
    mutating func arrived(frames: Int, now: Double) {
        if let lastArrival {
            let elapsed = now - lastArrival
            if elapsed > 0.5 { healthyPackets = 0; jitter = 0 }
            else if elapsed >= 0 {
                let late = max(0, elapsed - Double(previousFrames) / 48_000)
                jitter = jitter * 0.9 + late * 0.1
                let desired = min(7200, max(2880, Int((0.04 + jitter * 3) * 48_000)))
                if desired > targetFrames { targetFrames = desired; healthyPackets = 0 }
                else { healthyPackets += 1 }
                if healthyPackets >= 500 { targetFrames = max(2880, targetFrames - 480); healthyPackets = 0 }
            }
        }
        lastArrival = now; previousFrames = frames
    }
    mutating func underrun() { targetFrames = min(7200, targetFrames + 960); healthyPackets = 0 }
}
