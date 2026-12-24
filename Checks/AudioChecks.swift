import Foundation
@main struct AudioChecks {
    static func main() {
        let tone = AudioPacket.testTone()
        precondition(tone.count == 4)
        precondition(tone.allSatisfy { AudioPacket.frames($0) == 2400 })
        precondition(AudioPacket.frames(Data()) == nil)
        precondition(AudioPacket.frames(tone[0].dropLast()) == nil)
        let pcm16 = AudioPacket.signed16(tone[0])!
        precondition(pcm16.count == 12 + 2400 * 4)
        precondition(AudioPacket.frames(pcm16, signed16: true) == 2400)
        precondition(AudioPacket.frames(pcm16) == nil)
        precondition(AudioPacket.signed16(Data()) == nil)
        tone[0].withUnsafeBytes { original in
            pcm16.withUnsafeBytes { compact in
                for index in 0..<4800 {
                    let a = original.loadUnaligned(fromByteOffset: 12 + index * 4, as: Float.self)
                    let b = Float(Int16(littleEndian: compact.loadUnaligned(fromByteOffset: 12 + index * 2, as: Int16.self))) / 32768
                    precondition(abs(a - b) < 0.00004)
                }
            }
        }
        var queue = RealtimeAudioQueue()
        queue.append(Data(repeating: 1, count: 24000))
        queue.append(Data(repeating: 2, count: 24000))
        queue.append(Data(repeating: 3, count: 24000))
        precondition(queue.bytes == 48000 && queue.dropped == 1)
        precondition(queue.pop()?.first == 2)
        precondition(queue.pop()?.first == 3 && queue.bytes == 0)
        queue.append(Data(repeating: 4, count: 65548))
        precondition(queue.pop()?.count == 65548) // One long callback is retained, not always discarded.
        queue.append(tone[0]); queue.clear()
        precondition(queue.pop() == nil && queue.bytes == 0)
        var playout = AudioPlayoutPolicy()
        precondition(playout.targetFrames == 2880 && playout.maximumFrames >= 14_400)
        for index in 0..<100 { playout.arrived(frames: 480, now: Double(index) * 0.01) }
        precondition(playout.targetFrames == 2880)
        playout.underrun()
        precondition(playout.targetFrames == 3840)
        for _ in 0..<20 { playout.underrun() }
        precondition(playout.targetFrames == 7200 && playout.primeDelay == 0.15)
        for index in 0..<6000 { playout.arrived(frames: 480, now: 2 + Double(index) * 0.01) }
        precondition(playout.targetFrames == 2880)
        var jitter = AudioPlayoutPolicy()
        var time = 0.0
        for _ in 0..<50 { jitter.arrived(frames: 480, now: time); time += 0.1 }
        precondition(jitter.targetFrames > 2880 && jitter.targetFrames <= 7200)
        // Bursts that previously reset the player at 100 ms now fit without discarding music.
        precondition(9600 < playout.maximumFrames)
        var stereo = Data()
        for value in [UInt32(48_000), 3, 2] { var big = value.bigEndian; stereo.append(Data(bytes: &big, count: 4)) }
        for value: Float in [0.25, .nan, 2, -0.5, -.infinity, -2] {
            var value = value; stereo.append(Data(bytes: &value, count: 4))
        }
        let safe = AudioPacket.signed16(stereo)!
        safe.withUnsafeBytes { bytes in
            let expected: [Int16] = [8192, 0, 32767, -16384, 0, -32767]
            for index in expected.indices {
                precondition(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 12 + index * 2, as: Int16.self)) == expected[index])
            }
        }
        print("PASS: adaptive playout reserve, bounded recovery, slow latency reduction, stereo separation and invalid sample sanitization")
        print("PASS: test-tone framing, 16-bit conversion/quantization bound, malformed PCM rejection, bounded latest-audio retention, long packet and cleanup")
    }
}
