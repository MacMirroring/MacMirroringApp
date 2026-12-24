import Foundation
import AVFAudio
import AudioToolbox

/// Negotiated Optimized-only AAC-LC. One bounded access unit per encrypted packet.
/// Both converters are confined to their owning serial audio/transport queue.
enum LowBandwidthAudio {
    static let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
    static let aac = AVAudioFormat(settings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
        AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 128_000])!
    static func pcmPacket(_ buffer: AVAudioPCMBuffer) -> Data? {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        var data = Data()
        for number in [UInt32(48_000), buffer.frameLength, UInt32(2)] {
            var big = number.bigEndian; data.append(Data(bytes: &big, count: 4))
        }
        for channel in 0..<2 { data.append(Data(bytes: channels[channel], count: Int(buffer.frameLength) * 4)) }
        return data
    }
    final class Encoder {
        private let converter: AVAudioConverter
        init?() {
            guard let made = AVAudioConverter(from: pcm, to: aac) else { return nil }
            converter = made; converter.bitRate = 128_000
        }
        func encode(_ data: Data) -> [Data]? {
            guard let frames = AudioPacket.frames(data),
                  let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames)),
                  let channels = input.floatChannelData else { return nil }
            input.frameLength = AVAudioFrameCount(frames)
            data.withUnsafeBytes { bytes in
                for channel in 0..<2 { memcpy(channels[channel], bytes.baseAddress!.advanced(by: 12 + channel * frames * 4), frames * 4) }
            }
            var supplied = false
            var packets = [Data]()
            for _ in 0..<16 {
                let output = AVAudioCompressedBuffer(format: aac, packetCapacity: 1,
                    maximumPacketSize: max(4096, converter.maximumOutputPacketSize))
                var error: NSError?
                let status = converter.convert(to: output, error: &error) { _, state in
                    guard !supplied else { state.pointee = .noDataNow; return nil }
                    supplied = true; state.pointee = .haveData; return input
                }
                guard error == nil, status != .error else { return nil }
                if output.packetCount > 0 {
                    let cookie = converter.magicCookie ?? Data()
                    guard cookie.count <= 4096, output.byteLength <= 16384 else { return nil }
                    var packet = Data("AAC1".utf8), count = UInt16(cookie.count).bigEndian
                    packet.append(Data(bytes: &count, count: 2)); packet.append(cookie)
                    packet.append(Data(bytes: output.data, count: Int(output.byteLength)))
                    packets.append(packet)
                }
                if status != .haveData { return packets }
            }
            return packets
        }
    }
    final class Decoder {
        private var converter: AVAudioConverter?
        private var cookie: Data?
        func decode(_ packet: Data) -> Data? {
            guard packet.count >= 7, packet.count <= 20486, packet.prefix(4) == Data("AAC1".utf8) else { return nil }
            let length = Int(packet[4]) * 256 + Int(packet[5])
            guard length <= 4096, 6 + length < packet.count else { return nil }
            let header = Data(packet[6..<(6 + length)])
            let bytes = Data(packet.dropFirst(6 + length))
            guard bytes.count <= 16384 else { return nil }
            if converter == nil || cookie != header {
                guard let made = AVAudioConverter(from: aac, to: pcm) else { return nil }
                if !header.isEmpty { made.magicCookie = header }
                converter = made; cookie = header
            }
            guard let converter, let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 4096) else { return nil }
            let input = AVAudioCompressedBuffer(format: aac, packetCapacity: 1, maximumPacketSize: max(1, bytes.count))
            input.packetCount = 1; input.byteLength = UInt32(bytes.count)
            _ = bytes.withUnsafeBytes { memcpy(input.data, $0.baseAddress!, bytes.count) }
            input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: 1024, mDataByteSize: UInt32(bytes.count))
            var supplied = false, error: NSError?
            let status = converter.convert(to: output, error: &error) { _, state in
                guard !supplied else { state.pointee = .noDataNow; return nil }
                supplied = true; state.pointee = .haveData; return input
            }
            guard error == nil, status != .error else { return nil }
            return output.frameLength == 0 ? Data() : pcmPacket(output)
        }
    }
}
