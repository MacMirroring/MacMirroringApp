import Foundation

/// Optimized-only hysteresis: shed bandwidth quickly, require sustained evidence
/// before restoring cadence/resolution. Small bounded probes can recover from a
/// reduced tier even when ordinary desktop traffic is sparse.
struct AdaptiveBitrate {
    let minimum: Int
    let maximum: Int
    private(set) var bitrate: Int
    private(set) var frameRate = 60
    private(set) var resolutionTier = 0 // 100%, 75%, 50%, 37.5% dimensions
    private var calmWindows = 0
    private var congestedWindows = 0
    private var resolutionDwell = 30
    init(maximum: Int, minimum: Int = 600_000) {
        self.minimum = max(250_000, minimum)
        self.maximum = max(maximum, self.minimum)
        bitrate = min(self.maximum, 6_000_000)
    }
    @discardableResult mutating func update(sendMilliseconds: Double, hasSamples: Bool = true, allowIncrease: Bool = true) -> Bool {
        let before = (bitrate, frameRate, resolutionTier)
        guard hasSamples, sendMilliseconds.isFinite, sendMilliseconds >= 0 else { return false }
        resolutionDwell += 1
        if sendMilliseconds > 25 {
            calmWindows = 0; congestedWindows += 1
            // One scheduling/TCP jitter spike must not permanently lower quality.
            if congestedWindows >= (sendMilliseconds >= 100 ? 2 : 3) {
                bitrate = max(minimum, Int(Double(bitrate) * (sendMilliseconds >= 100 ? 0.55 : 0.75)))
            }
            if congestedWindows >= 2, resolutionDwell >= 4 {
                if resolutionTier == 0 && bitrate < 8_000_000 { resolutionTier = 1; resolutionDwell = 0 }
                else if resolutionTier == 1 && bitrate < 3_000_000 { resolutionTier = 2; resolutionDwell = 0 }
                else if resolutionTier == 2 && bitrate < 1_200_000 { resolutionTier = 3; resolutionDwell = 0 }
            }
            if bitrate <= max(minimum, 1_000_000), resolutionTier >= 2, congestedWindows >= 4 { frameRate = 30 }
        } else if sendMilliseconds < 10 {
            congestedWindows = 0; calmWindows += 1
            // Sparse receipts do not establish high capacity, but must not lock
            // the controller at its floor forever. Probe up to the initial6Mb/s
            // budget; larger targets still require delivered-volume evidence.
            let ceiling = allowIncrease ? maximum : min(maximum, 6_000_000)
            if calmWindows >= 5, calmWindows % 2 == 1, bitrate < ceiling {
                bitrate = min(ceiling, bitrate + min(1_000_000, max(80_000, bitrate / 5)))
            }
            if frameRate == 30, calmWindows >= 8, bitrate >= 1_500_000 { frameRate = 60 }
            // Trial one resolution step after sustained healthy receipts, with
            // a dwell to avoid repeated encoder rebuilds on brief improvements.
            if calmWindows >= 8, resolutionDwell >= 12 {
                if resolutionTier == 3 && bitrate >= 1_200_000 { resolutionTier = 2; calmWindows = 0; resolutionDwell = 0 }
                else if resolutionTier == 2 && bitrate >= 3_000_000 { resolutionTier = 1; calmWindows = 0; resolutionDwell = 0 }
                else if resolutionTier == 1 && bitrate >= 6_000_000 { resolutionTier = 0; calmWindows = 0; resolutionDwell = 0 }
            }
        } else { calmWindows = 0; congestedWindows = 0 }
        return before != (bitrate, frameRate, resolutionTier)
    }
}

/// Receipts measure app delivery, not screen presentation. Byte/age budgets and
/// a byte-rate pacer stop an easy-to-fill TCP send buffer masquerading as capacity.
struct VideoDeliveryFeedback {
    private(set) var pending: [(id: UInt64, time: Double, bytes: Int)] = []
    private var baseline = Double.infinity
    private var elapsedSum = 0.0
    private var samples = 0
    private var acknowledgedBytes = 0
    private var nextSubmission = -Double.infinity
    var targetBitrate = 6_000_000
    var frameRate = 60
    var observedBaselineMilliseconds: Double? { baseline.isFinite ? baseline : nil }
    var baselineMilliseconds: Double { baseline.isFinite ? baseline : 100 }
    var pendingBytes: Int { pending.reduce(0) { $0 + $1.bytes } }
    var byteLimit: Int { max(24_000, Int(Double(targetBitrate) / 8 * (min(1, baselineMilliseconds / 1000) + 0.12))) }
    var limit: Int { min(48, max(4, Int(ceil(baselineMilliseconds / 1000 * Double(frameRate))) + 3)) }
    var canSubmit: Bool { pending.count < limit && (pending.isEmpty || pendingBytes < byteLimit) }
    func canSubmit(at now: Double) -> Bool {
        canSubmit && now >= nextSubmission && oldestMilliseconds(now: now) <= baselineMilliseconds + 250
    }
    func oldestMilliseconds(now: Double) -> Double { pending.first.map { max(0, (now - $0.time) * 1000) } ?? 0 }
    mutating func submit(id: UInt64, bytes: Int = 0, now: Double) {
        let count = max(0, bytes)
        pending.append((id, now, count))
        nextSubmission = max(now, nextSubmission) + Double(count) * 8 / Double(max(1, targetBitrate))
    }
    mutating func acknowledge(id: UInt64, now: Double) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let elapsed = max(0, (now - pending[index].time) * 1000)
        acknowledgedBytes += pending.prefix(index + 1).reduce(0) { $0 + $1.bytes }
        pending.removeFirst(index + 1)
        baseline = min(baseline, elapsed); elapsedSum += elapsed; samples += 1
    }
    mutating func measurement(now: Double, sendMilliseconds: Double, sendSamples: Int) -> (pressure: Double, observed: Bool, capacityEvidence: Bool) {
        let delivered = samples > 0 ? elapsedSum / Double(samples) : 0
        let oldest = oldestMilliseconds(now: now)
        // App ACK timing includes main-thread and network scheduling jitter.
        // Subtract a bounded tolerance before interpreting it as queue pressure.
        let jitterAllowance = min(100, max(40, baselineMilliseconds * 0.75))
        let excess = max(0, max(delivered, oldest) - baselineMilliseconds)
        let busy = pendingBytes >= byteLimit / 2 && oldest > baselineMilliseconds + 40
        let queue = max(0, excess - (busy ? 0 : jitterAllowance))
        let result = (max(sendMilliseconds, queue > 20 ? queue : 0), sendSamples > 0 || samples > 0 || oldest > baselineMilliseconds + 20,
                      acknowledgedBytes >= max(8000, targetBitrate / 8 / 5))
        elapsedSum = 0; samples = 0; acknowledgedBytes = 0
        return result
    }
}

/// Extra P frames refine an unchanged picture without changing the video format.
/// A finite burst, one outstanding frame and the existing delivery pacer bound work.
struct IdleVideoRefinement {
    static let frameRate = 4
    private(set) var lastActivity = -Double.infinity
    private(set) var refreshes = 0
    private var lastRefresh = -Double.infinity
    mutating func activity(at now: Double) {
        lastActivity = now; refreshes = 0; lastRefresh = -Double.infinity
    }
    func settled(at now: Double) -> Bool { now.isFinite && lastActivity.isFinite && now - lastActivity >= 0.45 }
    func shouldRefresh(at now: Double, pendingBytes: Int, inFlight: Int, canSubmit: Bool) -> Bool {
        settled(at: now) && refreshes < 16 && now - lastRefresh >= 0.25 &&
        pendingBytes == 0 && inFlight == 0 && canSubmit
    }
    mutating func submitted(at now: Double) { lastRefresh = now; refreshes += 1 }
}
