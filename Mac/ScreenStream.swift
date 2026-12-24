import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import AVFAudio
import OSLog

enum CaptureError: LocalizedError {
    case displayNotListed
    var errorDescription: String? {
        switch self {
        case .displayNotListed: return "macOS did not list the iPad display for screen capture. Check that Screen Recording is allowed for Mac Mirroring."
        }
    }
}

final class ScreenStream: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private let audioCaptureQueue = DispatchQueue(label: "BareRemote.audioCapture", qos: .userInteractive)
    private var encoder: VTCompressionSession?
    // Frames handed to the encoder whose packet has not finished sending. Standard allows 1; Optimized
    // allows 2 so encoding of one frame overlaps sending of the previous one (measured: ~42 -> ~56 fps).
    private var inFlight = 0
    private var maxInFlight = 1
    private var epoch = UUID()
    private var activeDisplay: CGDirectDisplayID = 0
    private var nativeRequested = true
    private var nativeWidth = 0
    private var nativeHeight = 0
    private var encodedWidth = 0
    private var encodedHeight = 0
    private var appliedTier = 0
    private var resizing = false
    private var delivery = VideoDeliveryFeedback()
    private var configurationDiagnostics: StreamConfigurationDiagnostics?
    private var encodeStarts = [Double]()
    private var stopped = false
    private var clientPaused = false
    private var sentFormat = false
    private var audioReported = false
    // Optimized mode: speed-priority encoding, live quality adaptation, requested keyframes.
    private(set) var optimized = false
    private var forceKeyframe = false
    private var lastKeyframeRequest = -Double.infinity
    private var lastBuffer: CVImageBuffer?
    private var lastPTS = CMTime.invalid
    private var adaptive: AdaptiveBitrate?
    private var idleRefinement = IdleVideoRefinement()
    private var idleTimer: DispatchSourceTimer?
    private var idleQuality = false
    private var lastIdleReport = -Double.infinity
    private var controller: DispatchSourceTimer?
    private var previewTimer: DispatchSourceTimer?
    private var previewActive = false
    private var previewRepeatsCachedFrames = true
    private var lastSubmitted = -Double.infinity
    private var captureConfiguration: SCStreamConfiguration?
    private var sendMillisecondsSum = 0.0
    private var sendSamples = 0
    private(set) var deliveryPressure = 0.0
    var unacknowledgedVideoBytes: Int { delivery.pendingBytes }
    var videoDeliveryBaseline: Double? { delivery.observedBaselineMilliseconds }
    private(set) var currentBitrate = 0
    private(set) var frameRateTier = 60
    private(set) var forcedKeyframes = 0
    private var audioPackets = 0
    private var peakSinceReport: Float = 0
    private var lastAudioReport = -Double.infinity
    var onConfiguration: ((StreamConfigurationDiagnostics) -> Void)?
    private(set) var encodedFrames = 0
    private(set) var skippedFrames = 0
    private(set) var encodeMilliseconds = 0.0
    var onAudioStatus: ((Int, Float) -> Void)?
    var onPacket: ((UInt8, Data, @escaping () -> Void) -> Void)?
    var onError: ((String) -> Void)?
    var displayBounds = CGRect.zero
    func start(displayID: CGDirectDisplayID, nativeResolution: Bool, optimized: Bool = false) async throws {
        activeDisplay = displayID; nativeRequested = nativeResolution
        self.optimized = optimized
        maxInFlight = optimized ? 2 : 1
        // Right after the display layout changes, ScreenCaptureKit can take a moment to list the new display.
        var found: SCDisplay?
        for attempt in 0..<20 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            found = content.displays.first(where: { $0.displayID == displayID })
            if found != nil { break }
            if attempt < 19 { try await Task.sleep(for: .milliseconds(150)) }
        }
        guard let display = found else { throw CaptureError.displayNotListed }
        displayBounds = CGDisplayBounds(display.displayID)
        let mode = CGDisplayCopyDisplayMode(displayID)
        let pixelWidth = mode?.pixelWidth ?? display.width
        let pixelHeight = mode?.pixelHeight ?? display.height
        // Large Retina workspaces retain their logical layout while transport
        // stays inside the existing encoder pixel budget.
        let pixelArea = Double(pixelWidth) * Double(pixelHeight)
        let budgetScale = min(1.0, sqrt(9_000_000 / max(1, pixelArea)), 4096.0 / Double(max(1, pixelWidth, pixelHeight)))
        let scale = nativeResolution ? budgetScale : min(budgetScale, 2560.0 / Double(max(1, pixelWidth)))
        let width = max(2, Int(Double(pixelWidth) * scale) / 2 * 2)
        let height = max(2, Int(Double(pixelHeight) * scale) / 2 * 2)
        guard width >= 2, width <= 8192, height <= 8192, width * height <= 9_000_000 else { throw RemoteError.invalidPacket }
        nativeWidth = width; nativeHeight = height
        let baseBitrate = min(40_000_000, max(18_000_000, width * height * 5))
        adaptive = optimized ? AdaptiveBitrate(maximum: baseBitrate) : nil
        currentBitrate = adaptive?.bitrate ?? baseBitrate
        try configureEncoder(width: width, height: height, bitrate: currentBitrate)
        guard let session = encoder else { throw RemoteError.invalidPacket }
        var hardware: CFTypeRef?; var identifier: CFTypeRef?
        VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: nil, valueOut: &hardware)
        VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_EncoderID, allocator: nil, valueOut: &identifier)
        configurationDiagnostics = StreamConfigurationDiagnostics(device: .current(), width: width, height: height,
            logicalWidth: mode?.width ?? display.width, logicalHeight: mode?.height ?? display.height,
            targetFPS: 60, targetBitrate: currentBitrate,
            encoderID: identifier as? String ?? "Not exposed", hardwareEncoder: (hardware as? NSNumber).map { $0.boolValue ? "Confirmed hardware encoder" : "Software encoder reported" } ?? "Required; verification unavailable",
            mode: optimized ? "Adaptive · paced video · adaptive bitrate/resolution · idle refinement · app delivery feedback" : "Full Resolution")
        if let info = configurationDiagnostics { onConfiguration?(info) }
        let config = SCStreamConfiguration()
        config.width = width; config.height = height
        config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
        config.queueDepth = 4; config.showsCursor = false
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.capturesAudio = true
        config.sampleRate = 48_000; config.channelCount = 2
        config.excludesCurrentProcessAudio = true
        captureConfiguration = config
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let capture = SCStream(filter: filter, configuration: config, delegate: self)
        stream = capture
        try capture.addStreamOutput(self, type: .screen, sampleHandlerQueue: RemoteLink.queue)
        try capture.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioCaptureQueue)
        try await capture.startCapture()
        RemoteLink.queue.async {
            if self.optimized { self.startController(); self.startIdleRefinement() }
            if self.previewActive && self.previewRepeatsCachedFrames { self.startPreviewTimer() }
        }
    }
    private func configureEncoder(width: Int, height: Int, bitrate: Int) throws {
        func makeSession() -> (OSStatus, VTCompressionSession?) {
            let spec: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
            var made: VTCompressionSession?
            let result = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                codecType: kCMVideoCodecType_H264,
                encoderSpecification: spec as CFDictionary,
                imageBufferAttributes: nil, compressedDataAllocator: nil,
                outputCallback: { context, _, status, _, sample in
                    guard let context else { return }
                    let owner = Unmanaged<ScreenStream>.fromOpaque(context).takeUnretainedValue()
                    guard status == noErr else {
                        RemoteLink.queue.async { owner.frameFinished(); owner.onError?("Encoder failed: \(status)") }; return
                    }
                    guard let sample else {
                        RemoteLink.queue.async {
                            if !owner.encodeStarts.isEmpty { owner.encodeStarts.removeFirst() }
                            owner.skippedFrames += 1; owner.frameFinished()
                        }
                        return
                    }
                    owner.encodeOutput(sample)
                }, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &made)
            return (result, made)
        }
        let (status, session) = makeSession()
        guard status == noErr, let session else { throw RemoteError.codec(status) }
        encoder = session; idleQuality = false
        // Standard keeps a keyframe every 2 s. Optimized sends one only when asked (or every 20 s as a
        // safety net), because periodic keyframes are several times larger than normal frames and cause hitches.
        for (key, value): (CFString, CFTypeRef) in [
            (kVTCompressionPropertyKey_RealTime, kCFBooleanTrue),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_Main_AutoLevel),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: bitrate)),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: frameRateTier)),
            (kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: optimized ? 1200 : 120))
        ] {
            let result = VTSessionSetProperty(session, key: key, value: value)
            // Optimized mode tolerates an encoder that refuses a tuning property; Standard stays strict.
            guard result == noErr || (optimized && key != kVTCompressionPropertyKey_AverageBitRate) else { throw RemoteError.codec(result) }
        }
        if optimized {
            for (key, value): (CFString, CFTypeRef) in [
                (kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue),
                (kVTCompressionPropertyKey_MaxFrameDelayCount, NSNumber(value: 1))
            ] {
                let result = VTSessionSetProperty(session, key: key, value: value)
                if result != noErr { HostLog.write("Optimized video: optional encoder hint \(key) unavailable (\(result))") }
            }
        }
        if optimized { applyBurstLimit(session, bitrate: bitrate) }
        VTCompressionSessionPrepareToEncodeFrames(session)
        encodedWidth = width; encodedHeight = height
    }
    private func applyBurstLimit(_ encoder: VTCompressionSession, bitrate: Int) {
        // Optional encoder cap complements transport pacing; hardware may reject it.
        _ = VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_DataRateLimits,
            value: [NSNumber(value: Int(Double(bitrate) / 8 * 1.5)), NSNumber(value: 1.0)] as CFArray)
    }
    /// Changes only the video pipeline; the connection, virtual display and audio
    /// session remain attached. Standard is rebuilt with its original settings.
    func reconfigure(optimized: Bool) async throws {
        await stop()
        await withCheckedContinuation { continuation in
            RemoteLink.queue.async {
                self.epoch = UUID(); self.stopped = false; self.sentFormat = false
                self.inFlight = 0; self.encodeStarts.removeAll(); self.lastPTS = .invalid
                self.adaptive = nil; self.appliedTier = 0; self.resizing = false
                self.frameRateTier = 60; self.forceKeyframe = false
                self.delivery = VideoDeliveryFeedback(); self.idleRefinement = IdleVideoRefinement(); self.idleQuality = false
                self.sendMillisecondsSum = 0; self.sendSamples = 0
                continuation.resume()
            }
        }
        try Task.checkCancellation()
        try await start(displayID: activeDisplay, nativeResolution: nativeRequested, optimized: optimized)
    }
    func acknowledgeVideo(_ payload: Data) {
        guard optimized, !stopped, payload.count == 8 else { return }
        let id = payload.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        delivery.acknowledge(id: id, now: ProcessInfo.processInfo.systemUptime)
    }
    private func applyResolutionTier(_ tier: Int) {
        guard tier != appliedTier, !resizing, inFlight == 0, let old = encoder,
              let configuration = captureConfiguration, let stream else { return }
        let scale = tier == 0 ? 1.0 : tier == 1 ? 0.75 : tier == 2 ? 0.5 : 0.375
        let width = max(2, Int(Double(nativeWidth) * scale) / 2 * 2)
        let height = max(2, Int(Double(nativeHeight) * scale) / 2 * 2)
        resizing = true
        do {
            try configureEncoder(width: width, height: height, bitrate: currentBitrate)
            VTCompressionSessionInvalidate(old)
            sentFormat = false; lastBuffer = nil; appliedTier = tier
            configuration.width = width; configuration.height = height
            let token = epoch
            Task {
                do {
                    try await stream.updateConfiguration(configuration)
                    RemoteLink.queue.async {
                        guard self.epoch == token, !self.stopped else { return }
                        self.resizing = false
                        HostLog.write("Optimized video: resolution \(width)×\(height), \(self.frameRateTier) fps target")
                    }
                } catch {
                    RemoteLink.queue.async { if self.epoch == token { self.resizing = false; self.onError?(error.localizedDescription) } }
                }
            }
        } catch {
            if let made = encoder, made !== old { VTCompressionSessionInvalidate(made) }
            encoder = old; resizing = false; onError?("Adaptive resolution failed: \(error.localizedDescription)")
        }
    }
    // Called on the transport queue. PiP needs current samples even when the
    // desktop is perfectly still; repeat actual cached video, never silent audio.
    func setPreviewActive(_ active: Bool, repeatCachedFrames: Bool) {
        guard previewActive != active || previewRepeatsCachedFrames != repeatCachedFrames else { return }
        if active { noteInteraction() }
        previewActive = active
        previewRepeatsCachedFrames = repeatCachedFrames
        previewTimer?.cancel(); previewTimer = nil
        if active, !stopped {
            if repeatCachedFrames { startPreviewTimer() }
            requestKeyframe()
        }
    }
    private func startPreviewTimer() {
        previewTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: RemoteLink.queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, !self.stopped, self.previewActive, !self.resizing,
                  ProcessInfo.processInfo.systemUptime - self.lastSubmitted >= 0.45,
                  self.inFlight < self.maxInFlight, let buffer = self.lastBuffer else { return }
            self.submit(buffer, pts: CMClockGetTime(CMClockGetHostTimeClock()))
        }
        previewTimer = timer; timer.resume()
    }
    /// Runs on the transport queue. No keyframe, format switch, resolution change,
    /// additional image overlay or independently queued screenshot is involved.
    private func startIdleRefinement() {
        idleTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: RemoteLink.queue)
        timer.schedule(deadline: .now() + 0.1, repeating: 0.1)
        timer.setEventHandler { [weak self] in
            guard let self, self.optimized, !self.stopped, !self.resizing,
                  !self.previewActive, let buffer = self.lastBuffer,
                  CVPixelBufferGetWidth(buffer) == self.encodedWidth,
                  CVPixelBufferGetHeight(buffer) == self.encodedHeight else { return }
            let now = ProcessInfo.processInfo.systemUptime
            let refresh = self.idleRefinement.shouldRefresh(at: now, pendingBytes: self.delivery.pendingBytes,
                inFlight: self.inFlight, canSubmit: self.delivery.canSubmit(at: now))
            // After the finite quality burst, a maximum1fps cached frame keeps
            // recovery observable on a still desktop. No padding/probe backlog.
            let recoveryProbe = self.idleRefinement.settled(at: now) && now - self.lastSubmitted >= 1 &&
                self.delivery.pendingBytes == 0 && self.inFlight == 0 && self.delivery.canSubmit(at: now) &&
                (self.appliedTier > 0 || self.currentBitrate < 6_000_000)
            guard refresh || recoveryProbe else { return }
            self.setIdleQuality(refresh)
            if self.idleRefinement.refreshes == 0, now - self.lastIdleReport >= 10 {
                self.lastIdleReport = now
                HostLog.write("Optimized video: idle refinement started at \(self.encodedWidth)×\(self.encodedHeight), bounded 4 fps burst")
            }
            if refresh { self.idleRefinement.submitted(at: now) }
            self.submit(buffer, pts: CMClockGetTime(CMClockGetHostTimeClock()))
        }
        idleTimer = timer; timer.resume()
    }
    private func setIdleQuality(_ idle: Bool) {
        guard idleQuality != idle, let encoder else { return }
        idleQuality = idle
        // Optional hint; the existing bitrate and hard burst limit stay in force.
        _ = VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality,
            value: idle ? kCFBooleanFalse : kCFBooleanTrue)
        _ = VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ExpectedFrameRate,
            value: NSNumber(value: idle ? IdleVideoRefinement.frameRate : frameRateTier))
    }
    /// Physical/local input cancels the idle preference before its next capture.
    /// Already submitted work is at most one refresh; never flush H.264 dependencies.
    func noteInteraction() {
        guard optimized, !stopped else { return }
        idleRefinement.activity(at: ProcessInfo.processInfo.systemUptime)
        setIdleQuality(false)
    }
    private func startController() {
        let timer = DispatchSource.makeTimerSource(queue: RemoteLink.queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.adapt() }
        controller = timer; timer.resume()
    }
    /// Runs once per second: local backpressure plus excess app-delivery delay.
    private func adapt() {
        guard !stopped, var model = adaptive, let encoder else { return }
        let send = sendSamples > 0 ? sendMillisecondsSum / Double(sendSamples) : 0
        let feedback = delivery.measurement(now: ProcessInfo.processInfo.systemUptime, sendMilliseconds: send, sendSamples: sendSamples)
        sendMillisecondsSum = 0; sendSamples = 0
        let previousRate = model.frameRate
        _ = model.update(sendMilliseconds: feedback.pressure, hasSamples: feedback.observed, allowIncrease: feedback.capacityEvidence)
        adaptive = model
        deliveryPressure = feedback.pressure
        delivery.targetBitrate = model.bitrate; delivery.frameRate = model.frameRate
        if model.bitrate != currentBitrate {
            HostLog.write(String(format: "Optimized video: bitrate %.2f -> %.2f Mb/s, pressure %.1fms, local send %.1fms, baseline %.1fms, pending %d bytes",
                                 Double(currentBitrate) / 1e6, Double(model.bitrate) / 1e6, feedback.pressure, send, delivery.baselineMilliseconds, delivery.pendingBytes))
            let result = VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: model.bitrate))
            guard result == noErr else { onError?("Adaptive bitrate failed: \(result)"); return }
            currentBitrate = model.bitrate
            applyBurstLimit(encoder, bitrate: currentBitrate)
        }
        if model.frameRate != previousRate, let configuration = captureConfiguration, let stream {
            HostLog.write("Optimized video: frame rate \(previousRate) -> \(model.frameRate) fps")
            frameRateTier = model.frameRate
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(model.frameRate))
            _ = VTSessionSetProperty(encoder, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: model.frameRate))
            Task { try? await stream.updateConfiguration(configuration) }
        }
        applyResolutionTier(model.resolutionTier)
        if var info = configurationDiagnostics {
            info.width = encodedWidth; info.height = encodedHeight
            info.targetFPS = frameRateTier; info.targetBitrate = currentBitrate
            configurationDiagnostics = info; onConfiguration?(info)
        }
    }
    private func frameFinished() {
        inFlight = max(0, inFlight - 1)
        if optimized, !stopped, let model = adaptive { applyResolutionTier(model.resolutionTier) }
    }
    /// Asks for a fresh keyframe, e.g. after the iPad dropped frames or resumed from Picture-in-Picture.
    /// A still desktop produces no new frames, so the last captured frame is re-encoded if none arrives soon.
    /// Called on the transport queue. Keep the authenticated session and
    /// display ownership while skipping encoding and network media.
    func setClientPaused(_ paused: Bool) {
        guard clientPaused != paused else { return }
        clientPaused = paused
        if !paused {
            delivery = VideoDeliveryFeedback()
            sentFormat = false
            lastKeyframeRequest = -Double.infinity
            requestKeyframe()
        }
    }

    func requestKeyframe() {
        RemoteLink.queue.async { [self] in
            let now = ProcessInfo.processInfo.systemUptime
            guard !stopped, now - lastKeyframeRequest > 0.3 else { return }
            lastKeyframeRequest = now; forceKeyframe = true
            RemoteLink.queue.asyncAfter(deadline: .now() + .milliseconds(60)) { [self] in
                guard !stopped, forceKeyframe, inFlight < maxInFlight, let buffer = lastBuffer else { return }
                let host = CMClockGetTime(CMClockGetHostTimeClock())
                submit(buffer, pts: host)
            }
        }
    }
    private func submit(_ buffer: CVImageBuffer, pts: CMTime) {
        guard !clientPaused, !resizing, !optimized || delivery.canSubmit(at: ProcessInfo.processInfo.systemUptime), CVPixelBufferGetWidth(buffer) == encodedWidth,
              CVPixelBufferGetHeight(buffer) == encodedHeight, let encoder else { return }
        lastSubmitted = ProcessInfo.processInfo.systemUptime
        inFlight += 1; encodeStarts.append(ProcessInfo.processInfo.systemUptime)
        var properties: CFDictionary?
        if forceKeyframe {
            properties = [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary
            forceKeyframe = false; forcedKeyframes += 1
        }
        // Presentation times must increase, including after a re-encoded frame.
        var safe = pts
        if lastPTS.isValid, safe <= lastPTS { safe = CMTimeAdd(lastPTS, CMTime(value: 1, timescale: 1000)) }
        lastPTS = safe
        let result = VTCompressionSessionEncodeFrame(encoder, imageBuffer: buffer,
            presentationTimeStamp: safe, duration: .invalid,
            frameProperties: properties, sourceFrameRefcon: nil, infoFlagsOut: nil)
        if result != noErr { frameFinished(); if !encodeStarts.isEmpty { encodeStarts.removeLast() }; onError?("Encoding failed: \(result)") }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) { if !stopped { onError?(error.localizedDescription) } }
    func stream(_ stream: SCStream, didOutputSampleBuffer sample: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .audio { sendAudio(sample); return }
        guard !stopped, type == .screen, sample.isValid, encoder != nil,
              let buffer = sample.imageBuffer else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let raw = attachments.first?[.status] as? Int, raw != SCFrameStatus.complete.rawValue { return }
        if optimized {
            // An explicit empty dirty list is unchanged content. Missing metadata
            // is treated conservatively as activity; never guess that it is still.
            let info = (CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
            if let dirty = info?[.dirtyRects] as? [NSValue], dirty.isEmpty {
                lastBuffer = buffer
                return
            }
            noteInteraction()
        }
        lastBuffer = buffer
        // Cap unacknowledged video as well as local sends. Never accumulate an
        // unbounded TCP video queue when the iPad/network falls behind.
        guard inFlight < maxInFlight, !resizing, !optimized || delivery.canSubmit(at: ProcessInfo.processInfo.systemUptime) else { skippedFrames += 1; return }
        submit(buffer, pts: sample.presentationTimeStamp)
    }
    private func sendAudio(_ sample: CMSampleBuffer) {
        guard let description = sample.formatDescription,
              let source = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              let format = AVAudioFormat(streamDescription: source) else { return }
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, frames <= 8192, format.sampleRate == 48_000, format.channelCount == 2,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return }
        buffer.frameLength = AVAudioFrameCount(frames)
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList) == noErr,
              let channels = buffer.floatChannelData, !format.isInterleaved else { return }
        var payload = Data()
        for value in [UInt32(48_000), UInt32(frames), UInt32(2)] {
            var big = value.bigEndian; payload.append(Data(bytes: &big, count: 4))
        }
        for channel in 0..<2 { payload.append(Data(bytes: channels[channel], count: frames * MemoryLayout<Float>.size)) }
        audioPackets += 1
        for channel in 0..<2 {
            for index in 0..<frames { peakSinceReport = max(peakSinceReport, abs(channels[channel][index])) }
        }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastAudioReport >= 1 {
            lastAudioReport = now
            let packets = audioPackets, peak = peakSinceReport
            RemoteLink.queue.async { if !self.stopped { self.onAudioStatus?(packets, peak) } }
            peakSinceReport = 0
        }
        if !audioReported {
            audioReported = true
            Logger(subsystem: "com.macmirroring", category: "audio").notice("System audio captured: 48000 Hz stereo Float32")
        }
        let packet = payload
        RemoteLink.queue.async { if !self.stopped && !self.clientPaused { self.onPacket?(7, packet, {}) } }
    }
    private func encodeOutput(_ sample: CMSampleBuffer) {
        guard let format = sample.formatDescription, let block = sample.dataBuffer else {
            RemoteLink.queue.async { self.frameFinished() }; return
        }
        // Copy encoded bytes before the capture/encoder reuses the sample.
        let size = CMBlockBufferGetDataLength(block)
        var data = Data(count: size)
        let result = data.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!) }
        guard result == noErr else { RemoteLink.queue.async { self.frameFinished() }; return }
        var parameters = Data()
        for index in 0..<2 {
            var pointer: UnsafePointer<UInt8>?; var length = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &length, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer else {
                RemoteLink.queue.async { self.frameFinished(); self.onError?("Missing H.264 format") }; return
            }
            var count = UInt32(length).bigEndian
            parameters.append(Data(bytes: &count, count: 4)); parameters.append(pointer, count: length)
        }
        RemoteLink.queue.async { [self] in
            guard !stopped else { frameFinished(); return }
            encodedFrames += 1
            if !encodeStarts.isEmpty { encodeMilliseconds = max(0, (ProcessInfo.processInfo.systemUptime - encodeStarts.removeFirst()) * 1000) }
            guard !clientPaused else { frameFinished(); return }
            if !sentFormat { onPacket?(1, parameters, {}); sentFormat = true }
            guard let onPacket else { frameFinished(); return }
            let sendStarted = ProcessInfo.processInfo.systemUptime
            let token = epoch
            if optimized {
                let id = UInt64(encodedFrames)
                delivery.submit(id: id, bytes: data.count, now: sendStarted)
                var big = id.bigEndian
                onPacket(83, Data(bytes: &big, count: 8), {})
            }
            onPacket(2, data) { [self] in
                guard epoch == token else { return }
                sendMillisecondsSum += (ProcessInfo.processInfo.systemUptime - sendStarted) * 1000; sendSamples += 1
                frameFinished()
            }
        }
    }
    func stop() async {
        await withCheckedContinuation { continuation in
            RemoteLink.queue.async { self.stopped = true; self.idleTimer?.cancel(); self.idleTimer = nil; self.idleQuality = false; self.controller?.cancel(); self.controller = nil; self.previewTimer?.cancel(); self.previewTimer = nil; self.lastBuffer = nil; continuation.resume() }
        }
        if let stream { try? await stream.stopCapture() }; stream = nil
        if let encoder { VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(encoder) }
        encoder = nil
    }
}
