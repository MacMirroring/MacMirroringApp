import Foundation
@main struct LowBandwidthAudioChecks {
 static func main() {
  guard let encoder = LowBandwidthAudio.Encoder() else { fatalError("AAC encoder unavailable") }
  let decoder = LowBandwidthAudio.Decoder()
  var bytes = 0, decoded = 0, peak: Float = 0
  for _ in 0..<12 {
   for input in AudioPacket.testTone() {
    guard let packets = encoder.encode(input) else { fatalError("AAC encode failed") }
    for packet in packets {
     bytes += packet.count
     guard let pcm = decoder.decode(packet) else { fatalError("AAC decode failed") }
     if pcm.isEmpty { continue }
     guard let frames = AudioPacket.frames(pcm) else { fatalError("Invalid decoded PCM") }
     decoded += frames
     pcm.withUnsafeBytes { samples in
      for index in 0..<(frames * 2) { peak = max(peak,abs(samples.loadUnaligned(fromByteOffset:12+index*4,as:Float.self))) }
     }
    }
   }
  }
  precondition(decoded > 90_000 && peak > 0.03 && peak < 1)
  precondition(bytes < 100_000) // 2.4s audio, well below raw PCM bandwidth.
  for bad in [Data(),Data("AAC1".utf8),Data([65,65,67,49,255,255,0])] {precondition(decoder.decode(bad) == nil)}
  print("PASS native AAC round-trip: \(bytes)bytes, \(decoded)decoded frames, peak\(peak); malformed packets rejected")
 }
}
