import Foundation
@main struct AdaptiveBitrateChecks {
 static func main() {
  var a = AdaptiveBitrate(maximum: 28_000_000)
  precondition(a.bitrate == 6_000_000)
  for _ in 0..<6 { a.update(sendMilliseconds: 200) }
  precondition(a.bitrate == a.minimum && a.frameRate == 30 && a.resolutionTier >= 2)
  for _ in 0..<3 { a.update(sendMilliseconds: 1) }
  precondition(a.frameRate == 30) // Three quiet seconds cannot undo serious congestion.
  for _ in 0..<200 { a.update(sendMilliseconds: 1) }
  precondition(a.bitrate == a.maximum && a.frameRate == 60 && a.resolutionTier == 0)
  var spikes = AdaptiveBitrate(maximum: 28_000_000)
  for _ in 0..<40 {spikes.update(sendMilliseconds: 100);spikes.update(sendMilliseconds: 1)}
  precondition(spikes.resolutionTier == 0 && spikes.frameRate == 60 && spikes.bitrate >= 6_000_000)
  var idle = AdaptiveBitrate(maximum: 28_000_000)
  for sample in [Double.nan,Double.infinity,-1] {_ = idle.update(sendMilliseconds: sample)}
  for _ in 0..<100 {_ = idle.update(sendMilliseconds: 0,hasSamples:false)}
  precondition(idle.bitrate == 6_000_000 && idle.resolutionTier == 0)
  for _ in 0..<50 {idle.update(sendMilliseconds:0,hasSamples:true,allowIncrease:false)}
  precondition(idle.bitrate == 6_000_000) // Tiny idle receipts do not prove spare capacity.
  // A reduced tier must recover even when small idle frames cannot fill20%
  // of the target. Exploratory increases remain bounded at the initial budget.
  var sparse = AdaptiveBitrate(maximum:28_000_000)
  for _ in 0..<12 { sparse.update(sendMilliseconds:200) }
  precondition(sparse.resolutionTier == 3)
  for _ in 0..<100 { sparse.update(sendMilliseconds:0,allowIncrease:false) }
  precondition(sparse.bitrate == 6_000_000 && sparse.resolutionTier == 0 && sparse.frameRate == 60)
  var jitter = VideoDeliveryFeedback()
  jitter.submit(id:1,bytes:1000,now:0);jitter.acknowledge(id:1,now:0.055)
  _ = jitter.measurement(now:0.1,sendMilliseconds:0,sendSamples:0)
  for id in 2...20 {
    let now = Double(id)
    jitter.submit(id:UInt64(id),bytes:1000,now:now)
    jitter.acknowledge(id:UInt64(id),now:now+0.105)
    precondition(jitter.measurement(now:now+0.11,sendMilliseconds:0,sendSamples:0).pressure <= 25)
  }
  var feedback = VideoDeliveryFeedback()
  feedback.submit(id: 1,bytes:1000,now:0)
  feedback.acknowledge(id:1,now:0.1)
  feedback.targetBitrate = 800_000
  feedback.submit(id:2,bytes:10000,now:1)
  precondition(!feedback.canSubmit(at:1.02)) // Byte-rate pacing, even if TCP accepted immediately.
  precondition(feedback.canSubmit(at:1.11))
  feedback.submit(id:3,bytes:20000,now:1.11)
  precondition(!feedback.canSubmit && feedback.pendingBytes == 30000)
  precondition(feedback.measurement(now:2,sendMilliseconds:0,sendSamples:0).pressure > 500)
  feedback.acknowledge(id:1,now:2)
  precondition(feedback.pending.count == 2) // Stale receipt cannot retire new frames.
  feedback.acknowledge(id:3,now:2)
  precondition(feedback.pending.isEmpty && feedback.pendingBytes == 0)
  var remote = VideoDeliveryFeedback()
  remote.submit(id:1,now:0);remote.acknowledge(id:1,now:0.5)
  precondition(remote.limit >= 30 && remote.limit <= 48)
  simulateSlowLink()
  simulateSlowLink(recover:true)
  print("PASS: rapid congestion response, slow stable recovery, isolated spikes, idle/invalid samples, byte/age/pacing limits and stale receipts")
 }
 static func simulateSlowLink(recover: Bool = false) {
  var model = AdaptiveBitrate(maximum:28_000_000)
  var delivery = VideoDeliveryFeedback()
  var acknowledgements = [(id:UInt64,at:Double)]()
  var time=0.0, channelReady=0.0, nextFrame=0.0, nextTick=1.0
  var id:UInt64=0, maxBytes=0, tailRates=[Int]()
  // 1Mb/s path minus a128kb/s audio reservation; latency80ms. No live shaping.
  while time < (recover ? 150 : 90) {
   let bytesPerSecond = ((recover && time >= 60 ? 25_000_000.0 : 1_000_000.0)-128_000)/8
   while let first=acknowledgements.first,first.at <= time {
    delivery.acknowledge(id:first.id,now:time);acknowledgements.removeFirst()
   }
   if time >= nextFrame {
    nextFrame=time+1/Double(model.frameRate)
    if delivery.canSubmit(at:time) {
     id+=1
     let bytes=Int(Double(model.bitrate)/8/Double(model.frameRate))
     channelReady=max(time,channelReady)+Double(bytes)/bytesPerSecond
     delivery.submit(id:id,bytes:bytes,now:time)
     acknowledgements.append((id,channelReady+0.08))
     maxBytes=max(maxBytes,delivery.pendingBytes)
    }
   }
   if time >= nextTick {
    nextTick+=1
    let pressure=delivery.measurement(now:time,sendMilliseconds:0,sendSamples:0)
    model.update(sendMilliseconds:pressure.pressure,hasSamples:pressure.observed,allowIncrease:pressure.capacityEvidence)
    delivery.targetBitrate=model.bitrate;delivery.frameRate=model.frameRate
    if time>60 {tailRates.append(model.bitrate)}
   }
   time+=0.001
  }
  precondition(maxBytes < (recover ? 800_000 : 250_000))
  if recover {
    precondition(model.resolutionTier == 0 && model.frameRate == 60 && model.bitrate >= 6_000_000)
    print("PASS1→25Mb/s recovery: full resolution,60fps target restored; bounded pending",maxBytes)
  } else { precondition(tailRates.min()! < 1_000_000) }
  precondition(id > 1000)
  print("PASS simulated1Mb/s path: \(id)frames, maximum pending\(maxBytes)bytes, tail video\(tailRates.min()!)–\(tailRates.max()!)bps")
 }
}
