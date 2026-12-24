#if os(macOS)
import AppKit
typealias RemoteVideoPlatformView = NSView
#else
import UIKit
typealias RemoteVideoPlatformView = UIView
#endif
import AVFoundation
import SwiftUI
import OSLog
import VideoToolbox

class RemoteVideoView: RemoteVideoPlatformView {
    let display = AVSampleBufferDisplayLayer()
    #if os(macOS)
    private let keyboardAvoidanceOffset: CGFloat = 0
    private func setNeedsLayout() { needsLayout = true }
    private func layoutIfNeeded() { layoutSubtreeIfNeeded() }
    #else
    private(set) var keyboardAvoidanceOffset: CGFloat = 0
    func setKeyboardAvoidance(_ offset: CGFloat, duration: Double) {
        guard offset.isFinite, abs(offset - keyboardAvoidanceOffset) > 0.5 else { return }
        let oldPosition = display.presentation()?.position ?? display.position
        keyboardAvoidanceOffset = offset; setNeedsLayout(); layoutIfNeeded()
        guard !UIAccessibility.isReduceMotionEnabled, duration > 0 else { return }
        let animation = CABasicAnimation(keyPath:"position")
        animation.fromValue = NSValue(cgPoint:oldPosition); animation.toValue = NSValue(cgPoint:display.position)
        animation.duration = min(0.35,duration); animation.timingFunction = CAMediaTimingFunction(name:.easeInEaseOut)
        display.add(animation,forKey:"keyboardAvoidance")
    }
    #endif
    private var viewportScale: CGFloat = 1
    private var viewportOffset = CGPoint.zero
    var viewportIsZoomed: Bool { viewportScale > 1.001 }
    func panViewport(by delta: CGPoint) {
        guard viewportIsZoomed, delta.x.isFinite, delta.y.isFinite else { return }
        viewportOffset.x += delta.x; viewportOffset.y += delta.y
        // Reuse pinch clamping so panning never exposes empty space at an edge.
        zoomViewport(by: 1, around: .zero)
    }
    func resetViewport() { viewportScale = 1; viewportOffset = .zero; setNeedsLayout(); layoutIfNeeded() }
    func zoomViewport(by factor: CGFloat, around point: CGPoint) {
        guard factor.isFinite, factor > 0 else { return }
        let next = min(4, max(1, viewportScale * factor)), ratio = next / viewportScale
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        viewportOffset = CGPoint(x: point.x + (center.x + viewportOffset.x - point.x) * ratio - center.x,
                                 y: point.y + (center.y + viewportOffset.y - point.y) * ratio - center.y)
        viewportScale = next
        let base = AVMakeRect(aspectRatio: desktopAspectSize, insideRect: desktopViewport)
        let limitX = max(0, (base.width * next - bounds.width) / 2)
        let limitY = max(0, (base.height * next - bounds.height) / 2)
        viewportOffset.x = min(limitX, max(-limitX, viewportOffset.x))
        viewportOffset.y = min(limitY, max(-limitY, viewportOffset.y))
        setNeedsLayout(); layoutIfNeeded()
    }
    #if !os(macOS)
    private let menuStrip = CALayer()
    private let menuVideo = AVSampleBufferDisplayLayer()
    private var menuNeedsIDR = true
    private var menuLogicalHeight: Int?
    private let menuHeadroom: CGFloat = 28

    func configureMagnifiedMenu(logicalHeight: Int?) {
        guard menuLogicalHeight != logicalHeight else { return }
        menuLogicalHeight = logicalHeight
        menuVideo.flushAndRemoveImage()
        menuNeedsIDR = true
        if logicalHeight != nil { requestKeyframe() }
        setNeedsLayout()
    }

    private var menuMagnificationActive: Bool {
        menuLogicalHeight != nil && !viewportIsZoomed && !pipEnabled
    }

    private var menuGeometry: (strip: CGRect, sourceHeight: CGFloat)? {
        guard menuMagnificationActive, let logicalHeight = menuLogicalHeight, logicalHeight > 0 else { return nil }
        let desktop = contentRect
        guard desktop.width > 0, desktop.height > 0 else { return nil }
        let sourceHeight = desktop.height * 24 / CGFloat(logicalHeight)
        let extra = min(menuHeadroom, sourceHeight)
        return (CGRect(x: desktop.minX, y: desktop.minY - extra,
                       width: desktop.width, height: sourceHeight + extra), sourceHeight)
    }

    func menuMappedTouch(_ point: CGPoint) -> CGPoint {
        guard !menuNeedsIDR, let geometry = menuGeometry, geometry.strip.contains(point) else { return point }
        let y = contentRect.minY + (point.y - geometry.strip.minY) / geometry.strip.height * geometry.sourceHeight
        return CGPoint(x: point.x, y: y)
    }
    #endif
    #if os(iOS)
    static let phoneCornerInset: CGFloat = 8
    var desktopViewportSize: CGSize { desktopViewport.size }
    private var phoneDesktopSize: CGSize?

    func setPhoneDesktopSize(width: Int, height: Int) {
        guard traitCollection.userInterfaceIdiom == .phone, width > 0, height > 0 else { return }
        let size = CGSize(width: width, height: height)
        guard phoneDesktopSize != size else { return }
        phoneDesktopSize = size
        setNeedsLayout()
    }
    #endif

    private var desktopViewport: CGRect {
        #if os(iOS)
        if traitCollection.userInterfaceIdiom == .phone, bounds.width > 16, bounds.height > 16 {
            return bounds.insetBy(dx: Self.phoneCornerInset, dy: Self.phoneCornerInset)
        }
        #endif
        return bounds
    }

    private var videoFrame: CGRect {
        let viewport = desktopViewport
        #if os(macOS)
        let headroom: CGFloat = 0
        #else
        let headroom = menuMagnificationActive ? min(menuHeadroom, bounds.height / 4) : 0
        #endif
        return CGRect(x: viewport.midX + viewportOffset.x - viewport.width * viewportScale / 2,
                      y: viewport.midY + viewportOffset.y + keyboardAvoidanceOffset - viewport.height * viewportScale / 2 + headroom,
                      width: viewport.width * viewportScale, height: (viewport.height - headroom) * viewportScale)
    }
    let pipDisplay = AVSampleBufferDisplayLayer()
    #if PIP_VIDEO_CALL_EXPERIMENT && os(iOS)
    private weak var videoCallPiPDisplay: AVSampleBufferDisplayLayer?
    func setVideoCallPiPDisplay(_ layer: AVSampleBufferDisplayLayer?) {
        videoCallPiPDisplay?.flushAndRemoveImage()
        pipFeed.journal(layer == nil ? "callLayerCleared" : "callLayerSet")
        videoCallPiPDisplay = layer
        pipFeed.setCallLayer(layer)
        layer?.videoGravity = .resizeAspect
        layer?.controlTimebase = pipDisplay.controlTimebase
    }
    #endif
    private var pipEnabled = false { didSet { pipFeed.setActive(pipEnabled || pipWarming) } }
    private var pipWarming = false { didSet { pipFeed.setActive(pipEnabled || pipWarming) } }
    private var preparedSourceVisible = false
    private var pipDecoder: VTDecompressionSession?
    private var pipGeneration = 0
    /// Counts PiP decodes in flight. Decremented on the decoder's own thread when a decode completes, not after a
    /// hop to the main thread, so a busy or throttled main thread can no longer look like a decoder overload.
    private final class DecodeGate: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0, epoch = 0
        func begin(limit: Int) -> Int? { lock.lock(); defer { lock.unlock() }; guard count < limit else { return nil }; count += 1; return epoch }
        func end(_ token: Int) { lock.lock(); defer { lock.unlock() }; if token == epoch, count > 0 { count -= 1 } }
        func reset() { lock.lock(); defer { lock.unlock() }; epoch += 1; count = 0 }
    }
    private let pipGate = DecodeGate()
    private var pipSubmittedSequence = 0
    private var pipRenderedSequence = 0
    private var pipTimer: DispatchSourceTimer?
    /// Everything the PiP frame feed touches lives here, behind one lock, and is driven from its own queue,
    /// so a busy main thread can no longer delay frames headed for the PiP window.
    private final class PiPFeed: @unchecked Sendable {
        private let lock = NSLock()
        let display: AVSampleBufferDisplayLayer
        init(display: AVSampleBufferDisplayLayer) { self.display = display }
        private var image: CVPixelBuffer?
        private var format: CMVideoFormatDescription?
        private var nextTime = CMTime.invalid
        private var active = false
        private var generation = 0
        private weak var callLayer: AVSampleBufferDisplayLayer?
        private var frames = 0, lastTick = 0.0, maxTickGap = 0.0, timelineGaps = 0
        private var callWaits = 0, inlineSkips = 0, callFailures = 0, inlineFailures = 0
        private var darkImages = 0, images = 0, minLuma = 255, lastLuma = -1
        private var events: [(time: Double, label: String)] = []
        private func note(_ label: String) {
            events.append((ProcessInfo.processInfo.systemUptime, label))
            if events.count > 12 { events.removeFirst(events.count - 12) }
        }
        private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
        // Timestamped stall journal: lets black frames in a screen recording be matched to feed events.
        private var journalEvents: [(time: Double, label: String)] = []
        private var lastOffer = 0.0
        private func journalLocked(_ label: String) {
            journalEvents.append((ProcessInfo.processInfo.systemUptime, label))
            if journalEvents.count > 60 { journalEvents.removeFirst(journalEvents.count - 60) }
        }
        func journal(_ label: String) { locked { journalLocked(label) } }
        // DIAGNOSTIC (build 165): 3 s after PiP starts, ignore new pictures so the layer keeps replaying one image.
        private var freezeAfter = 0.0, frozenNoted = false
        func armFreeze(_ on: Bool) {
            locked { freezeAfter = on ? ProcessInfo.processInfo.systemUptime + 3 : 0; frozenNoted = false }
        }
        /// "<epoch ms of this report>|label@-msBeforeReport,..." and clears the journal.
        func takeJournal() -> String {
            locked {
                defer { journalEvents.removeAll() }
                let now = ProcessInfo.processInfo.systemUptime
                let epoch = Int(Date().timeIntervalSince1970 * 1000)
                let info = ProcessInfo.processInfo
                return "t=\(epoch) thermal=\(info.thermalState.rawValue) lowPower=\(info.isLowPowerModeEnabled)|" + journalEvents.map { "\($0.label)@-\(Int((now - $0.time) * 1000))" }.joined(separator: ",")
            }
        }
        var frameCount: Int { locked { frames } }
        func setActive(_ value: Bool) {
            let changed = locked { () -> Bool in let was = active; active = value; return was != value }
            if changed { value ? startHeartbeats() : stopHeartbeats() }
        }
        // Independent probes: if main and a background queue stall together with the feed, the whole process
        // was paused; if only the feed stalls, its own timer or queue is at fault.
        private var heartbeats: [DispatchSourceTimer] = []
        private func startHeartbeats() {
            stopHeartbeats()
            for (name, queue) in [("main", DispatchQueue.main), ("bg", DispatchQueue.global(qos: .userInitiated))] {
                var last = ProcessInfo.processInfo.systemUptime
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now(), repeating: 0.02, leeway: .milliseconds(1))
                timer.setEventHandler { [weak self] in
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - last > 0.1 { self?.journal("\(name)Gap\(Int((now - last) * 1000))") }
                    last = now
                }
                timer.resume(); heartbeats.append(timer)
            }
        }
        private func stopHeartbeats() { heartbeats.forEach { $0.cancel() }; heartbeats.removeAll() }
        func setCallLayer(_ layer: AVSampleBufferDisplayLayer?) { locked { callLayer = layer } }
        func resetTimeline() { locked { nextTime = .invalid } }
        func reset(generation newGeneration: Int, clearImage: Bool) {
            locked { generation = newGeneration; if clearImage { image = nil; format = nil } }
        }
        /// Called from the decoder's thread. Keeps the previous format description when equal, so the PiP
        /// renderer never sees a new object for an unchanged format.
        func offer(_ newImage: CVPixelBuffer, format newFormat: CMVideoFormatDescription, generation: Int, luma: Int) {
            locked {
                guard self.generation == generation, active else { return }
                if freezeAfter > 0, ProcessInfo.processInfo.systemUptime > freezeAfter {
                    if !frozenNoted { frozenNoted = true; journalLocked("FROZEN") }
                    return
                }
                image = newImage
                if let current = format, CMFormatDescriptionEqual(current, otherFormatDescription: newFormat) {}
                else if let current = format, { let a = CMVideoFormatDescriptionGetDimensions(current), b = CMVideoFormatDescriptionGetDimensions(newFormat); return a.width == b.width && a.height == b.height }() {
                    // Same size, different attachments: a new description object makes the PiP renderer reconfigure.
                    // Journal it and keep the first description, which still describes these buffers.
                    journalLocked("fmtDiff")
                } else { format = newFormat; journalLocked("fmtNew") }
                images += 1; lastLuma = luma
                let offerTime = ProcessInfo.processInfo.systemUptime
                if lastOffer > 0, offerTime - lastOffer > 0.15 { journalLocked("offerGap\(Int((offerTime - lastOffer) * 1000))") }
                lastOffer = offerTime
                if luma >= 0 { minLuma = min(minLuma, luma) }
                if luma >= 0, luma < 20 { darkImages += 1; note("darkImage") }
            }
        }
        func report() -> String {
            locked {
                defer { maxTickGap = 0; minLuma = 255; events.removeAll() }
                let now = ProcessInfo.processInfo.systemUptime
                let list = events.map { "\($0.label)@-\(Int((now - $0.time) * 1000))" }.joined(separator: ",")
                return "maxTickGapMs=\(Int(maxTickGap * 1000)), timelineGaps=\(timelineGaps), callSkips=\(callWaits), inlineSkips=\(inlineSkips), callFail=\(callFailures), inlineFail=\(inlineFailures), images=\(images), darkImages=\(darkImages), minLuma=\(minLuma == 255 ? -1 : minLuma), lastLuma=\(lastLuma), events=[\(list)]"
            }
        }
        func tick() {
            lock.lock(); defer { lock.unlock() }
            guard active, let image, let format else { return }
            let tickTime = ProcessInfo.processInfo.systemUptime
            defer {
                let body = ProcessInfo.processInfo.systemUptime - tickTime
                if body > 0.008 { journalLocked("slowTick\(Int(body * 1000))") }
            }
            if display.status == .failed { display.flush(); nextTime = .invalid; inlineFailures += 1; note("inlineFailed"); journalLocked("inlineFailed") }
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            if lastTick > 0 {
                maxTickGap = max(maxTickGap, tickTime - lastTick)
                if tickTime - lastTick > 0.05 { journalLocked("tickGap\(Int((tickTime - lastTick) * 1000))") }
            }
            lastTick = tickTime
            if !nextTime.isValid || CMTimeCompare(nextTime, now) < 0 {
                if nextTime.isValid { timelineGaps += 1; journalLocked("timelineGap\(Int(CMTimeGetSeconds(CMTimeSubtract(now, nextTime)) * 1000))") } else { journalLocked("timelineStart") }
                nextTime = CMTimeAdd(now, CMTime(value: 1, timescale: 30))
            }
            let horizon = CMTimeAdd(now, CMTime(value: 1, timescale: 5))
            for _ in 0..<8 {
                let inlineReady = display.isReadyForMoreMediaData
                let call = callLayer
                if call?.status == .failed { call?.flush(); callFailures += 1; note("callFailed"); journalLocked("callFailed") }
                // The PiP window's layer sets the pace. If it isn't ready, retry the SAME time slot next tick:
                // dropping the frame but advancing the timeline leaves a hole that PiP renders as black.
                let callReady = call?.isReadyForMoreMediaData == true
                let rendererReady = call != nil ? callReady : inlineReady
                if call != nil, !callReady, CMTimeCompare(nextTime, horizon) <= 0 { callWaits += 1 }
                guard rendererReady, CMTimeCompare(nextTime, horizon) <= 0 else { break }
                var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30),
                    presentationTimeStamp: nextTime, decodeTimeStamp: .invalid)
                var sample: CMSampleBuffer?
                guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image,
                    formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
                    let sample else { break }
                if inlineReady { display.enqueue(sample) } else { inlineSkips += 1 }
                frames += 1
                if let call, call.isReadyForMoreMediaData { call.enqueue(sample) }
                nextTime = CMTimeAdd(nextTime, CMTime(value: 1, timescale: 30))
            }
        }
    }
    private lazy var pipFeed = PiPFeed(display: pipDisplay)
    private let pipFeedQueue = DispatchQueue(label: "com.macmirroring.pip-feed", qos: .userInteractive)
    var pipFrames: Int { pipFeed.frameCount }
    var pipClockOffsetMilliseconds: Double {
        guard let clock = pipDisplay.controlTimebase else { return .nan }
        return CMTimeGetSeconds(CMTimeSubtract(CMTimebaseGetTime(clock), CMClockGetTime(CMClockGetHostTimeClock()))) * 1000
    }
    var pipClockRate: Double { pipDisplay.controlTimebase.map { CMTimebaseGetRate($0) } ?? .nan }
    /// Average brightness (0-255) of a sparse grid of the decoded luma plane.
    private static func luma(of image: CVImageBuffer) -> Int {
        guard CVPixelBufferGetPlaneCount(image) > 0 else { return -1 }
        CVPixelBufferLockBaseAddress(image, .readOnly); defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(image, 0) else { return -1 }
        let width = CVPixelBufferGetWidthOfPlane(image, 0), height = CVPixelBufferGetHeightOfPlane(image, 0)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        guard width > 16, height > 16 else { return -1 }
        var sum = 0, count = 0
        for row in 0..<16 { for column in 0..<16 {
            sum += Int(base.load(fromByteOffset: ((row * height / 16) + height / 32) * stride + (column * width / 16) + width / 32, as: UInt8.self)); count += 1
        } }
        return sum / count
    }
    /// DIAGNOSTIC (build 167): hand the PiP feed a buffer we own instead of one from the decoder's pool.
    private static func ownedCopy(of source: CVImageBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        var out: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]]
        guard CVPixelBufferCreate(nil, width, height, CVPixelBufferGetPixelFormatType(source), attributes as CFDictionary, &out) == kCVReturnSuccess,
              let out else { return nil }
        CVPixelBufferLockBaseAddress(source, .readOnly); CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []); CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        let planes = max(CVPixelBufferGetPlaneCount(source), 1)
        for plane in 0..<planes {
            let planar = CVPixelBufferGetPlaneCount(source) > 0
            guard let src = planar ? CVPixelBufferGetBaseAddressOfPlane(source, plane) : CVPixelBufferGetBaseAddress(source),
                  let dst = planar ? CVPixelBufferGetBaseAddressOfPlane(out, plane) : CVPixelBufferGetBaseAddress(out) else { return nil }
            let rows = planar ? CVPixelBufferGetHeightOfPlane(source, plane) : height
            let srcStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(source, plane) : CVPixelBufferGetBytesPerRow(source)
            let dstStride = planar ? CVPixelBufferGetBytesPerRowOfPlane(out, plane) : CVPixelBufferGetBytesPerRow(out)
            for row in 0..<rows { memcpy(dst + row * dstStride, src + row * srcStride, min(srcStride, dstStride)) }
        }
        CVBufferPropagateAttachments(source, out)
        return out
    }
    func takePiPTimingReport() -> String { pipFeed.report() }
    func takePiPJournal() -> String { pipFeed.takeJournal() }
    private(set) var pipDecodeError: OSStatus = noErr
    private(set) var submittedFrames = 0
    var format: CMVideoFormatDescription?
    private var waitingForIDR = false
    private var idrDrops = 0
    /// Asks the Mac for a fresh keyframe. Set by the client model.
    var onNeedKeyframe: (() -> Void)?
    private var lastKeyframeRequest = -Double.infinity
    private var playbackTimebase: CMTimebase?
    private var timedPlayback = false
    /// Frames discarded because the display could not keep up; the picture resumes at the next keyframe.
    private(set) var catchUpSkips = 0
    private func requestKeyframe() {
        let now = ProcessInfo.processInfo.systemUptime
        // While one is outstanding, give the Mac time to encode and send it; repeat requests each force
        // another full keyframe, which shows up as extra visible refreshes after returning from PiP.
        guard now - lastKeyframeRequest > (waitingForIDR ? 1.5 : 0.5) else { return }
        lastKeyframeRequest = now; onNeedKeyframe?()
    }
    var videoSize = CGSize(width: 16, height: 9)
    #if DEBUG && os(iOS)
    private var demoDesktop: CALayer?
    func showDemoDesktop(_ image: UIImage?) {
        guard let cgImage = image?.cgImage else { return }
        demoDesktop?.removeFromSuperlayer()
        let picture = CALayer()
        picture.contents = cgImage
        layer.insertSublayer(picture, above: display)
        demoDesktop = picture
        videoSize = CGSize(width: cgImage.width, height: cgImage.height)
        setNeedsLayout()
    }
    #endif
    override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(macOS)
        wantsLayer = true
        guard let layer else { return }
        layer.backgroundColor = NSColor.black.cgColor
        layer.masksToBounds = true
        #else
        backgroundColor = .black; clipsToBounds = true
        #endif
        #if os(iOS)
        display.videoGravity = UIDevice.current.userInterfaceIdiom == .phone ? .resize : .resizeAspect
        #else
        display.videoGravity = .resizeAspect
        #endif
        layer.addSublayer(display)
        #if !os(macOS)
        menuStrip.isHidden = true
        menuStrip.masksToBounds = true
        menuStrip.zPosition = 0.5
        menuVideo.videoGravity = .resize
        menuStrip.addSublayer(menuVideo)
        layer.addSublayer(menuStrip)
        #endif
        pipDisplay.videoGravity = .resizeAspect
        pipDisplay.zPosition = -1
        #if os(iOS)
        if traitCollection.userInterfaceIdiom == .phone {
            pipDisplay.videoGravity = .resize
            pipDisplay.opacity = 0
        }
        #endif
        layer.addSublayer(pipDisplay)
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase) == noErr, let timebase {
            playbackTimebase = timebase
            pipDisplay.controlTimebase = timebase
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    func setTimedPlayback(_ enabled: Bool) {
        timedPlayback = enabled
        // Immediate frames use no control timebase. PiP uses a real clocked
        // timeline instead; Apple's renderer advises against combining both.
        display.controlTimebase = enabled ? playbackTimebase : nil
        #if !os(macOS)
        menuVideo.controlTimebase = display.controlTimebase
        #endif
    }
    #if os(macOS)
    override func layout() { super.layout(); layoutVideo() }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        // Rotating: the Mac resizes its display and sends a new stream, and its first frames can be black.
        // Hold the last picture, fit to the new window, until the new stream's first keyframe is up.
        let landscape = bounds.width > bounds.height
        if let last = lastLandscape, last != landscape, bounds.width > 0, format != nil, freezeView == nil { freezeForRotation() }
        lastLandscape = landscape
        layoutVideo()
    }
    private var lastLandscape: Bool?
    private var freezeView: UIView?
    private var freezeSawNewFormat = false
    private var freezeTimeout: Task<Void, Never>?
    private func freezeForRotation() {
        let source = display.frame.intersection(CGRect(origin: .zero, size: CGSize(width: max(bounds.width, bounds.height), height: max(bounds.width, bounds.height))))
        guard source.width > 1, source.height > 1,
              let picture = resizableSnapshotView(from: source, afterScreenUpdates: false, withCapInsets: .zero) else { return }
        let holder = UIView(frame: bounds); holder.backgroundColor = .black; holder.isUserInteractionEnabled = false
        holder.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        let scale = min(bounds.width / source.width, bounds.height / source.height)
        picture.frame = CGRect(x: (bounds.width - source.width * scale) / 2, y: (bounds.height - source.height * scale) / 2,
                               width: source.width * scale, height: source.height * scale)
        holder.addSubview(picture); addSubview(holder)
        freezeView = holder; freezeSawNewFormat = false
        freezeTimeout?.cancel()
        freezeTimeout = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(1800)) } catch { return }
            self?.releaseFreeze(after: 0)
        }
    }
    private func releaseFreeze(after delay: TimeInterval) {
        freezeTimeout?.cancel(); freezeTimeout = nil
        guard let holder = freezeView else { return }
        freezeView = nil
        UIView.animate(withDuration: 0.2, delay: delay, options: .allowUserInteraction, animations: { holder.alpha = 0 }) { _ in holder.removeFromSuperview() }
    }
    #endif
    private func layoutVideo() {
        CATransaction.begin(); CATransaction.setDisableActions(true)
        #if os(iOS)
        let frame = traitCollection.userInterfaceIdiom == .phone ? contentRect : videoFrame
        #else
        let frame = videoFrame
        #endif
        if display.frame != frame { display.frame = frame }
        #if DEBUG && os(iOS)
        demoDesktop?.frame = contentRect
        #endif
        #if os(iOS)
        // Both inline renderers must use the same crop during AVKit's handoff.
        // iPad: the standby copy keeps the full-window crop but follows the keyboard's slide so no second desktop shows below.
        let previewFrame = traitCollection.userInterfaceIdiom == .phone ? frame : bounds.offsetBy(dx: 0, dy: keyboardAvoidanceOffset)
        #else
        let previewFrame = bounds
        #endif
        if pipDisplay.frame != previewFrame { pipDisplay.frame = previewFrame }
        #if os(iOS)
        // The standby PiP copy sits behind the picture. When the keyboard slides the desktop up it would show
        // through as a second desktop, so hide it while that offset is active (the phone always hides it).
        if traitCollection.userInterfaceIdiom != .phone {
            // Slid up: the standby copy must never be visible, whatever PiP is doing.
            if keyboardAvoidanceOffset != 0 { pipDisplay.opacity = 0; pipDisplay.zPosition = -1 }
            else {
                let previewShown = pipEnabled || (preparedSourceVisible && pipWarming)
                pipDisplay.opacity = 1; pipDisplay.zPosition = previewShown ? 1 : -1
            }
        }
        #endif
        #if !os(macOS)
        if let geometry = menuGeometry, !menuNeedsIDR {
            menuStrip.frame = geometry.strip
            menuVideo.frame = CGRect(origin: .zero, size: CGSize(width: geometry.strip.width,
                height: contentRect.height * geometry.strip.height / geometry.sourceHeight))
            menuStrip.isHidden = false
        } else { menuStrip.isHidden = true }
        #endif
        CATransaction.commit()
    }
    func showPreparedPiPSource(_ visible: Bool) {
        preparedSourceVisible = visible
        CATransaction.begin(); CATransaction.setDisableActions(true)
        let showPreview = pipEnabled || (visible && pipWarming)
        pipDisplay.zPosition = showPreview ? 1 : -1
        #if os(iOS)
        if traitCollection.userInterfaceIdiom == .phone {
            // Standby frames are still queued for automatic PiP.
            pipDisplay.opacity = showPreview ? 1 : 0
        }
        #endif
        CATransaction.commit()
    }
    func setPiPWarming(_ enabled: Bool) {
        guard pipWarming != enabled else { return }
        pipWarming = enabled
        if enabled { waitingForIDR = true; startPiPTimer(); requestKeyframe() }
        else if !pipEnabled {
            pipFeed.journal("flush:warmingOff")
            resetPiPDecoder(); pipDisplay.flushAndRemoveImage(); pipFeed.resetTimeline()
        }
        showPreparedPiPSource(preparedSourceVisible)
    }
    func setPiPEnabled(_ enabled: Bool) {
        guard pipEnabled != enabled else { return }
        pipEnabled = enabled
        if !pipWarming {
            // Preserve the original manual PiP path when automatic mode is off.
            pipFeed.journal("flush:manualPiP\(enabled ? "On" : "Off")")
            resetPiPDecoder()
            pipDisplay.flushAndRemoveImage(); pipFeed.resetTimeline()
            waitingForIDR = true; requestKeyframe()
        } else if !enabled {
            pipFeed.journal("pipEnabledOff")
            // Automatic preview keeps its decoder/timeline throughout handoff.
            // Only the inline compressed renderer needs a new IDR on return.
            waitingForIDR = true; requestKeyframe()
        }
        if enabled { pipFeed.journal("pipEnabledOn") }
        if !enabled { pipFeed.journal("flush:inline"); display.flush() }
        if pipWarming { startPiPTimer() }
        showPreparedPiPSource(false)
    }
    private func resetPiPDecoder(preservePreview: Bool = false) {
        pipGeneration += 1; pipGate.reset()
        pipFeed.reset(generation: pipGeneration, clearImage: !preservePreview)
        if !preservePreview {
            pipTimer?.cancel(); pipTimer = nil
        }
        if let pipDecoder { VTDecompressionSessionInvalidate(pipDecoder) }
        pipDecoder = nil
    }
    private func startPiPTimer() {
        guard pipTimer == nil else { return }
        // Own queue, not main: the PiP window must keep receiving frames while the UI thread is busy.
        let timer = DispatchSource.makeTimerSource(queue: pipFeedQueue)
        timer.schedule(deadline: .now(), repeating: 1.0 / 30, leeway: .milliseconds(1))
        let feed = pipFeed
        timer.setEventHandler { feed.tick() }
        pipTimer = timer; timer.resume()
    }
    private func decodePiP(_ sample: CMSampleBuffer, format: CMVideoFormatDescription) {
        if pipDecoder == nil {
            let attributes: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferIOSurfacePropertiesKey: [:] as [String: Any]
            ]
            pipDecodeError = VTDecompressionSessionCreate(allocator: nil, formatDescription: format,
                decoderSpecification: nil, imageBufferAttributes: attributes as CFDictionary,
                outputCallback: nil, decompressionSessionOut: &pipDecoder)
        }
        guard let pipDecoder else { return }
        let gate = pipGate
        guard let gateToken = gate.begin(limit: 6) else {
            // Genuine overload. Keep the last picture and the feed timer running while a new keyframe is fetched,
            // so PiP keeps showing the previous image instead of running dry.
            pipFeed.journal("RESET:inFlight6")
            resetPiPDecoder(preservePreview: true); waitingForIDR = true; requestKeyframe(); return
        }
        let generation = pipGeneration
        pipSubmittedSequence += 1
        let sequence = pipSubmittedSequence
        let result = VTDecompressionSessionDecodeFrame(pipDecoder, sampleBuffer: sample,
            flags: [._EnableAsynchronousDecompression], infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            gate.end(gateToken)
            // Hand the picture to the feed right here, on the decoder's thread; only bookkeeping hops to main.
            if status == noErr, let image, let feed = self?.pipFeed {
                var description: CMVideoFormatDescription?
                if CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image,
                    formatDescriptionOut: &description) == noErr, let description {
                    feed.offer(image, format: description, generation: generation, luma: -1)
                }
            }
            DispatchQueue.main.async {
                guard let self, self.pipGeneration == generation, self.pipEnabled || self.pipWarming else { return }
                self.pipDecodeError = status
                guard status == noErr, image != nil else {
                    self.pipFeed.journal("DECODEFAIL\(status)")
                    self.waitingForIDR = true; self.requestKeyframe(); return
                }
                self.pipRenderedSequence = sequence
                if self.pipTimer == nil { self.startPiPTimer() }
            }
        }
        if result != noErr {
            pipFeed.journal("RESET:submit\(result)")
            pipDecodeError = result; resetPiPDecoder(); waitingForIDR = true; requestKeyframe()
        }
    }
    func requestSyncFrame() { requestKeyframe() }
    func configureCursor(_ data: Data) {}
    func configure(_ data: Data) {
        var offset = 0; var sets = [Data]()
        for _ in 0..<2 {
            guard offset + 4 <= data.count else { return }
            let size = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }; offset += 4
            guard size > 0, offset + size <= data.count else { return }
            sets.append(data.subdata(in: offset..<offset + size)); offset += size
        }
        var description: CMVideoFormatDescription?
        let result = sets[0].withUnsafeBytes { a in sets[1].withUnsafeBytes { b in
            let pointers = [a.bindMemory(to: UInt8.self).baseAddress!, b.bindMemory(to: UInt8.self).baseAddress!]
            return pointers.withUnsafeBufferPointer { ptr in
                let lengths = [sets[0].count, sets[1].count]
                return lengths.withUnsafeBufferPointer { sizes in
                    CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2,
                        parameterSetPointers: ptr.baseAddress!, parameterSetSizes: sizes.baseAddress!, nalUnitHeaderLength: 4, formatDescriptionOut: &description)
                }
            }
        } }
        guard result == noErr, let description else { return }
        // Identical parameter sets need no decoder reset. For a changed format,
        // preserve the last rendered image until a new IDR replaces it.
        if let format, CMFormatDescriptionEqual(format, otherFormatDescription: description) { return }
        let replacing = format != nil
        format = description
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        let size = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        if videoSize != size {
            videoSize = size
            setNeedsLayout()
        }
        if replacing {
            #if os(iOS)
            if freezeView != nil { freezeSawNewFormat = true }
            #endif
            display.flush()
            #if !os(macOS)
            menuVideo.flush()
            menuNeedsIDR = true
            #endif
            if pipEnabled || pipWarming {
                pipFeed.journal("flush:formatChange")
                resetPiPDecoder(preservePreview: pipWarming)
                pipDisplay.flush(); pipFeed.resetTimeline()
                #if PIP_VIDEO_CALL_EXPERIMENT && os(iOS)
                videoCallPiPDisplay?.flush()
                #endif
                if pipWarming { startPiPTimer() }
            }
        }
        waitingForIDR = true
    }
    func resumeAfterPiPPause() { waitingForIDR = true; display.flush(); requestKeyframe() }
    func enqueue(_ data: Data) {
        guard let format, !data.isEmpty else { return }
        if waitingForIDR {
            // Until a keyframe arrives, later frames cannot be decoded; keep asking in case a request was lost.
            guard H264AccessUnit.containsIDR(data) else {
                if idrDrops == 0, pipEnabled || pipWarming { pipFeed.journal("waitIDR") }
                idrDrops += 1; requestKeyframe(); return
            }
            if idrDrops > 0, pipEnabled || pipWarming { pipFeed.journal("idrAfter\(idrDrops)drops") }
            idrDrops = 0
            waitingForIDR = false
            #if os(iOS)
            if freezeView != nil && freezeSawNewFormat { releaseFreeze(after: 0.12) }
            #endif
        }
        // If the display layer failed or is not accepting frames, drop everything up to the next keyframe
        // rather than showing an ever-older queue. flush() keeps the last picture on screen meanwhile.
        if !pipEnabled && (display.status == .failed || !display.isReadyForMoreMediaData) {
            catchUpSkips += 1; waitingForIDR = true; display.flush(); requestKeyframe(); return
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count,
            blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: data.count, flags: 0, blockBufferOut: &block) == noErr, let block else { return }
        let copied = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: data.count) }
        guard copied == noErr else { return }
        var sample: CMSampleBuffer?; var size = data.count
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let presentation = timedPlayback ? CMTimeAdd(now, CMTime(value: 1, timescale: 60)) : now
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 60), presentationTimeStamp: presentation, decodeTimeStamp: .invalid)
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return }
        if !timedPlayback, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        if pipEnabled { decodePiP(sample, format: format) }
        else {
            display.enqueue(sample); submittedFrames += 1
            #if !os(macOS)
            if menuLogicalHeight != nil {
                if menuVideo.status == .failed || !menuVideo.isReadyForMoreMediaData {
                    menuVideo.flush()
                    menuNeedsIDR = true
                    requestKeyframe()
                    setNeedsLayout()
                } else if !menuNeedsIDR || H264AccessUnit.containsIDR(data) {
                    let starting = menuNeedsIDR
                    menuVideo.enqueue(sample)
                    menuNeedsIDR = false
                    if starting { setNeedsLayout() }
                } else { requestKeyframe() }
            }
            #endif
            // Keep one continuous preview decoder, avoiding a decoder/timeline
            // handoff when AVKit starts automatically.
            if pipWarming { decodePiP(sample, format: format) }
        }
    }
    private var desktopAspectSize: CGSize {
        #if os(iOS)
        if let phoneDesktopSize { return phoneDesktopSize }
        #endif
        return videoSize
    }

    var contentRect: CGRect { AVMakeRect(aspectRatio: desktopAspectSize, insideRect: videoFrame) }
}

#if !os(macOS)
struct RemoteCanvas: UIViewControllerRepresentable {
    @ObservedObject var client: ClientModel
    func makeUIViewController(context: Context) -> CanvasController { CanvasController(client: client) }
    func updateUIViewController(_ controller: CanvasController, context: Context) { controller.updateInputAvailability(); controller.updateLock()
        let height = client.largerTouchMenuBar && client.touchMode == "laptop" &&
            !client.pencilMode && client.textEntryMode != .keyboard && !client.floatingKeyboardPresented &&
            !client.portraitKeyboardActive ? client.hostConfiguration?.logicalHeight : nil
        controller.canvas.configureMagnifiedMenu(logicalHeight: height)
        if let cursor = client.cursorData { controller.canvas.configureCursor(cursor) } }
    static func dismantleUIViewController(_ controller: CanvasController, coordinator: ()) { controller.stop() }
}

// ScreenCaptureKit audio is transported as 48 kHz stereo planar Float32 PCM.
// PCM avoids codec accumulation delay; queue limits discard stale audio on congestion.
#endif
final class RemoteAudioPlayer {
    var onStatus: ((AudioPlaybackStatus) -> Void)?
    private let queue = DispatchQueue(label: "BareRemote.audio", qos: .userInteractive)
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private var started = false
    private var paused = false
    private var muted = false
    private var voiceCapture = false
    private var scheduledFrames = 0
    private var generation = UUID()
    private var receivedPackets = 0
    private var playedFrames = 0
    private var peak: Float = 0
    private var lastReport = -Double.infinity
    private var source = "Mac"
    private var sessionToken: UUID?
    private var underruns = 0
    private var resets = 0
    private var codec = "PCM Float32"
    private var compressedDecoder = LowBandwidthAudio.Decoder()
    private var priming: DispatchWorkItem?
    private var playout = AudioPlayoutPolicy()
    func suspendForVoice() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                voiceCapture = true; priming?.cancel(); priming = nil
                player.stop(); engine.stop(); generation = UUID(); scheduledFrames = 0; started = false
                continuation.resume()
            }
        }
    }
    func resumeAfterVoice() { queue.async { self.voiceCapture = false } }
    func beginSession(_ token: UUID) { queue.async { [self] in sessionToken = token; compressedDecoder = LowBandwidthAudio.Decoder() } }
    init() { engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: format) }
    func setPaused(_ value: Bool) {
        queue.async { [self] in
            paused = value
            if value { priming?.cancel(); priming = nil; player.pause() }
            else if started && scheduledFrames >= playout.targetFrames { player.play() }
            report(state: value ? "PiP paused" : "Playing", force: true)
        }
    }
    func setMuted(_ value: Bool) {
        queue.async { [self] in
            muted = value; engine.mainMixerNode.outputVolume = value ? 0 : 1
            report(state: value ? "Muted in app" : "Playing", force: true)
        }
    }
    func test() {
        for packet in AudioPacket.testTone() { receive(packet, source: "iPad test tone") }
    }
    private func report(state: String, force: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        guard force || now - lastReport >= 1 else { return }
        lastReport = now
        #if os(macOS)
        let route = "System audio output"
        let volume = engine.mainMixerNode.outputVolume
        let latency = engine.outputNode.presentationLatency
        let bufferDuration: Double = 0
        #else
        let session = AVAudioSession.sharedInstance()
        let route = session.currentRoute.outputs.map(\.portName).joined(separator: ", ")
        let volume = session.outputVolume
        let latency = session.outputLatency
        let bufferDuration = session.ioBufferDuration
        #endif
        onStatus?(AudioPlaybackStatus(packets: receivedPackets, framesPlayed: playedFrames, peak: peak,
            route: route, volume: volume,
            state: muted ? "Muted in app" : state, source: source,
            queuedMilliseconds: Double(scheduledFrames) / 48, outputMilliseconds: latency * 1000,
            ioMilliseconds: bufferDuration * 1000, underruns: underruns, resets: resets, codec: codec, targetMilliseconds: playout.primeDelay * 1000))
        peak = 0
    }
    func receive(_ wirePayload: Data, source: String = "Mac", signed16: Bool = false, compressed: Bool = false, session: UUID? = nil) {
        queue.async { [self] in
            if let session, session != sessionToken { return }
            let payload: Data
            if compressed {
                guard let decoded = compressedDecoder.decode(wirePayload) else { report(state: "Invalid AAC packet", force: true); return }
                if decoded.isEmpty { return }; payload = decoded
            } else { payload = wirePayload }
            guard let frames = AudioPacket.frames(payload, signed16: signed16) else { report(state: "Invalid audio packet", force: true); return }
            playout.arrived(frames: frames, now: ProcessInfo.processInfo.systemUptime)
            guard !voiceCapture else { return }
            receivedPackets += 1; self.source = source; codec = compressed ? "AAC-LC · 128 kb/s target · 48 kHz stereo" : signed16 ? "PCM signed 16-bit LE" : "PCM Float32"
            guard !paused else { report(state: "PiP paused"); return }
            do {
                if !started || !engine.isRunning {
                    player.stop(); generation = UUID(); scheduledFrames = 0
                    #if !os(macOS)
                    try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
                    try? AVAudioSession.sharedInstance().setPreferredSampleRate(48_000)
                    try? AVAudioSession.sharedInstance().setPreferredIOBufferDuration(0.01)
                    try AVAudioSession.sharedInstance().setActive(true)
                    #endif
                    try engine.start(); started = true
                    Logger(subsystem: "com.macmirroring", category: "audio").notice("Remote audio playback started")
                }
                engine.mainMixerNode.outputVolume = muted ? 0 : 1
                if scheduledFrames > playout.maximumFrames {
                    priming?.cancel(); priming = nil
                    player.stop(); generation = UUID(); scheduledFrames = 0; resets += 1
                }
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)), let output = buffer.floatChannelData else { return }
                buffer.frameLength = AVAudioFrameCount(frames)
                payload.withUnsafeBytes { bytes in
                    for channel in 0..<2 {
                        if signed16 {
                            for index in 0..<frames {
                                let value = bytes.loadUnaligned(fromByteOffset: 12 + (channel * frames + index) * 2, as: Int16.self)
                                output[channel][index] = Float(Int16(littleEndian: value)) / 32768
                            }
                        } else { memcpy(output[channel], bytes.baseAddress!.advanced(by: 12 + channel * frames * 4), frames * 4) }
                    }
                }
                for channel in 0..<2 { for index in 0..<frames { peak = max(peak, abs(output[channel][index])) } }
                let token = generation; scheduledFrames += frames
                player.scheduleBuffer(buffer, completionCallbackType: .dataRendered) { [weak self] _ in
                    self?.queue.async { [weak self] in
                        guard let self, self.generation == token else { return }
                        self.scheduledFrames = max(0, self.scheduledFrames - frames); self.playedFrames += frames
                        if self.scheduledFrames == 0, !self.paused { self.underruns += 1; self.playout.underrun(); self.player.pause() }
                        self.report(state: "Playing", force: source == "iPad test tone")
                    }
                }
                // Accumulate an adaptive 60–150 ms reserve after a gap. Render callbacks
                // exclude hardware output latency from the queue accounting.
                if !player.isPlaying && scheduledFrames >= playout.targetFrames {
                    priming?.cancel(); priming = nil; player.play()
                } else if !player.isPlaying && priming == nil {
                    // Also play short final sounds instead of holding them forever below the target.
                    let start = DispatchWorkItem { [weak self] in
                        guard let self else { return }; self.priming = nil
                        if !self.paused, self.engine.isRunning, self.scheduledFrames > 0 { self.player.play() }
                    }
                    priming = start; queue.asyncAfter(deadline: .now() + playout.primeDelay, execute: start)
                }
                report(state: player.isPlaying ? "Playing" : "Buffering \(Int(playout.primeDelay * 1000)) ms")
            } catch {
                Logger(subsystem: "com.macmirroring", category: "audio").error("Remote audio playback failed: \(error.localizedDescription, privacy: .public)")
                priming?.cancel(); priming = nil
                player.stop(); engine.stop(); generation = UUID(); scheduledFrames = 0; started = false
                // Don't deactivate the shared media session underneath an active PiP preview.
                report(state: "Playback error: \(error.localizedDescription)", force: true)
            }
        }
    }
    func stop() {
        queue.async { [self] in
            priming?.cancel(); priming = nil
            generation = UUID(); scheduledFrames = 0; player.stop(); engine.stop()
            started = false; paused = false; voiceCapture = false; sessionToken = nil; playout = AudioPlayoutPolicy(); underruns = 0; resets = 0; receivedPackets = 0; playedFrames = 0; peak = 0; lastReport = -Double.infinity
            #if !os(macOS)
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            #endif
        }
    }
}
