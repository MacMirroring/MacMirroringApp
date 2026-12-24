import UIKit
@preconcurrency import AVKit
import AVFoundation

#if PIP_VIDEO_CALL_EXPERIMENT
private final class VideoCallPiPView: UIView {
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
}
#endif

@MainActor final class RemotePictureInPicture: NSObject, AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate {
    private weak var client: ClientModel?
    private weak var video: RemoteVideoView?
    private var controller: AVPictureInPictureController?
    #if PIP_VIDEO_CALL_EXPERIMENT
    private var videoCallController: AVPictureInPictureVideoCallViewController?
    #endif
    private var observation: NSKeyValueObservation?
    private var restoring = false
    private var recovery: Task<Void, Never>?
    private var startup: Task<Void, Never>?
    private var returnRetry: Task<Void, Never>?
    private var returningInline = false
    private(set) var paused = false
    var keepsSessionInBackground: Bool { controller?.isPictureInPictureActive == true || client?.pipStarting == true }
    func attach(video: RemoteVideoView, client: ClientModel) {
        guard self.video !== video else { return }
        detach(); self.video = video; self.client = client
        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            client.pipStatus = "Picture in Picture is unavailable on this device."; return
        }
        do {
            try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            client.pipStatus = "PiP media session could not start: \(error.localizedDescription)"; return
        }
        video.setTimedPlayback(true)
        #if PIP_VIDEO_CALL_EXPERIMENT
        let call = AVPictureInPictureVideoCallViewController()
        let preview = VideoCallPiPView()
        preview.backgroundColor = .black
        preview.translatesAutoresizingMaskIntoConstraints = false
        call.view.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: call.view.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: call.view.trailingAnchor),
            preview.topAnchor.constraint(equalTo: call.view.topAnchor),
            preview.bottomAnchor.constraint(equalTo: call.view.bottomAnchor)
        ])
        if let layer = preview.layer as? AVSampleBufferDisplayLayer {
            video.setVideoCallPiPDisplay(layer)
        }
        call.preferredContentSize = video.videoSize
        videoCallController = call
        let source = AVPictureInPictureController.ContentSource(activeVideoCallSourceView: video, contentViewController: call)
        #else
        let source = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: video.pipDisplay, playbackDelegate: self)
        #endif
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        controller.canStartPictureInPictureAutomaticallyFromInline = client.automaticPiP
        self.controller = controller
        updateAutomaticPreference()
        logState("attached")
        observation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self, weak controller] _, _ in
            Task { @MainActor in
                guard let self, let controller, self.controller === controller else { return }
                self.client?.pipPossible = controller.isPictureInPicturePossible
                self.logState("availability \(controller.isPictureInPicturePossible)")
                if self.client?.pipActive != true && self.client?.pipStarting != true {
                    self.client?.pipStatus = controller.isPictureInPicturePossible ? "Ready for Picture in Picture" : "Waiting for video or system PiP availability"
                }
            }
        }
    }
    func updateAutomaticPreference() {
        guard let controller, let client else { return }
        controller.canStartPictureInPictureAutomaticallyFromInline = client.automaticPiP
        video?.setPiPWarming(client.automaticPiP)
    }
    /// Keep manual and automatic starts on the same playback preparation path.
    private func preparePlaybackForPiP() throws {
        #if PIP_VIDEO_CALL_EXPERIMENT
        if let video { videoCallController?.preferredContentSize = video.videoSize }
        #endif
        try AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try AVAudioSession.sharedInstance().setActive(true)
        video?.setPiPEnabled(true)
        paused = false; client?.setPreviewPlaying(true)
        client?.setPiPRefresh(true); video?.requestSyncFrame()
        controller?.invalidatePlaybackState()
    }
    func prepareForPotentialBackground() {
        returningInline = false
        returnRetry?.cancel(); returnRetry = nil
        guard client?.automaticPiP == true, client?.connected == true,
              let controller, !controller.isPictureInPictureActive,
              client?.pipStarting != true else { return }
        do {
            try preparePlaybackForPiP()
            video?.showPreparedPiPSource(true)
            logState("departure prepared")
        } catch {
            client?.pipStatus = "PiP preparation failed: \(error.localizedDescription)"
            logState("departure preparation failed")
        }
        // AVKit chooses actual start on background; never explicitly start here.
    }
    func resumeInlinePresentation() {
        if client?.pipActive != true && client?.pipStarting != true {
            video?.setPiPEnabled(false); video?.showPreparedPiPSource(false)
            client?.setPiPRefresh(false)
        }
    }
    func allowAutomaticBackgroundTransition() {
        guard let client, let controller, client.connected, client.automaticPiP,
              !controller.isPictureInPictureActive, !client.pipStarting,
              controller.isPictureInPicturePossible else { return }
        let ready: Bool
        if #available(iOS 17.4, *) { ready = video?.pipDisplay.isReadyForDisplay == true }
        else { ready = (video?.pipFrames ?? 0) > 0 }
        if ready {
            client.pipStarting = true; client.pipStatus = "Starting automatic Picture in Picture…"
            client.setPiPRefresh(true)
            logState("automatic background transition")
        }
    }
    func returnedToForeground() {
        guard let controller, controller.isPictureInPictureActive || client?.pipActive == true ||
              client?.pipStarting == true || startup != nil else {
            resumeInlinePresentation()
            return
        }
        returningInline = true
        startup?.cancel(); startup = nil
        recovery?.cancel(); recovery = nil
        finishForegroundReturn()
    }

    func finishForegroundReturn() {
        guard returningInline, let controller else { return }
        if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
        guard returnRetry == nil else { return }
        // AVKit can still be transitioning when the scene first enters the foreground.
        returnRetry = Task { [weak self, weak controller] in
            for _ in 0..<8 {
                do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                guard let self, let controller, self.controller === controller, self.returningInline else { return }
                if controller.isPictureInPictureActive { controller.stopPictureInPicture() }
            }
            guard let self, let controller, self.controller === controller else { return }
            self.returnRetry = nil
            if !controller.isPictureInPictureActive {
                self.client?.pipStarting = false
                self.client?.pipActive = false
                self.resumeInlinePresentation()
            }
        }
    }
    func toggle() {
        guard let controller, let client, client.connected else { return }
        returningInline = false
        returnRetry?.cancel(); returnRetry = nil
        logState("toggle requested")
        if controller.isPictureInPictureActive { controller.stopPictureInPicture(); return }
        guard startup == nil, !client.pipStarting else { return }
        do {
            try preparePlaybackForPiP()
            client.lockRequested = false; client.send(RemoteInput(kind: "release"))
            client.pipStarting = true; client.pipStatus = "Starting Picture in Picture…"
            controller.invalidatePlaybackState()
            // AVKit's possible flag can be true for an empty layer. Do not
            // start until the dedicated renderer has actually presented video.
            startup = Task { [weak self, weak controller, weak client] in
                guard let self, let controller, let client else { return }
                defer { self.startup = nil }
                for _ in 0..<100 {
                    guard !Task.isCancelled, self.controller === controller, client.connected else { return }
                    let ready: Bool
                    if #available(iOS 17.4, *) { ready = self.video?.pipDisplay.isReadyForDisplay == true }
                    else { ready = (self.video?.pipFrames ?? 0) > 0 }
                    if ready && controller.isPictureInPicturePossible {
                        self.logState("preroll ready")
                        controller.invalidatePlaybackState()
                        self.startRecovery(for: controller)
                        controller.startPictureInPicture()
                        return
                    }
                    self.video?.requestSyncFrame()
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                }
                self.logState("preroll timeout")
                client.pipStarting = false; client.setPiPRefresh(false)
                self.video?.setPiPEnabled(false)
                client.pipStatus = "PiP video did not become ready. Reconnect and try again."
            }
        } catch { client.pipStarting = false; client.pipStatus = error.localizedDescription }
    }
    func detach() {
        returningInline = false; returnRetry?.cancel(); returnRetry = nil
        startup?.cancel(); startup = nil
        recovery?.cancel(); recovery = nil
        client?.setPiPRefresh(false); video?.setPiPWarming(false); video?.setPiPEnabled(false); video?.setTimedPlayback(false)
        observation?.invalidate(); observation = nil
        controller?.delegate = nil
        if controller?.isPictureInPictureActive == true { controller?.stopPictureInPicture() }
        controller?.contentSource = nil; controller = nil
        #if PIP_VIDEO_CALL_EXPERIMENT
        video?.setVideoCallPiPDisplay(nil)
        videoCallController = nil
        #endif
        client?.pipActive = false; client?.pipStarting = false; client?.pipPossible = false
        client = nil; video = nil; paused = false; restoring = false
    }
    private func logState(_ reason: String) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let ready: String
        if #available(iOS 17.4, *) { ready = String(video?.pipDisplay.isReadyForDisplay == true) }
        else { ready = "unknown" }
        let detail = "\(reason); client=\(Bundle.main.bundleIdentifier ?? "?") \(version)(\(build)), automatic=\(client?.automaticPiP == true), ready=\(ready), possible=\(controller?.isPictureInPicturePossible == true), active=\(controller?.isPictureInPictureActive == true), paused=\(paused), inline=\(video?.submittedFrames ?? 0), preview=\(video?.pipFrames ?? 0), decode=\(video?.pipDecodeError ?? 0), clockRate=\(video?.pipClockRate ?? -1), clockOffsetMs=\(video?.pipClockOffsetMilliseconds ?? -1), timing=\(video?.takePiPTimingReport() ?? "-"), renderer=\(video?.pipDisplay.status.rawValue ?? -1), error=\(video?.pipDisplay.error?.localizedDescription ?? "none")"
        client?.reportPiPState(detail)
        // Separate packet: the state line is capped at 1024 bytes and the journal needs room.
        if let journal = video?.takePiPJournal(), !journal.hasSuffix("|") {
            client?.reportPiPState("JOURNAL [\(reason)] \(journal)")
        }
    }
    private func startRecovery(for pip: AVPictureInPictureController) {
        recovery?.cancel()
        recovery = Task { [weak self, weak pip] in
            var ticks = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                guard let self, let pip, self.controller === pip,
                      self.client?.pipStarting == true || self.client?.pipActive == true else { return }
                ticks += 1
                // A separate PiP decoder may attach after the first IDR request.
                if ticks <= 3, !self.paused { self.video?.requestSyncFrame() }
                if ticks % 2 == 0 { self.logState("preview") }
                if ticks >= 8, self.client?.pipStarting == true {
                    pip.stopPictureInPicture()
                    self.client?.pipStarting = false; self.client?.setPiPRefresh(false); self.video?.setPiPEnabled(false)
                    self.client?.pipStatus = "PiP did not finish starting. Try again after the desktop appears."
                    self.logState("start timeout")
                    self.client?.pictureInPictureEnded(restoring: false)
                    return
                }
            }
        }
    }
    nonisolated private func onMain<T>(_ action: @MainActor () -> T) -> T {
        if Thread.isMainThread { return MainActor.assumeIsolated { action() } }
        return DispatchQueue.main.sync { MainActor.assumeIsolated { action() } }
    }
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pip: AVPictureInPictureController) {
        onMain {
            guard controller === pip else { return }
            video?.setPiPEnabled(true)
            paused = false; client?.setPreviewPlaying(true)
            client?.pipStarting = true
            startRecovery(for: pip)
            client?.setPiPRefresh(true); video?.requestSyncFrame(); logState("will start")
        }
    }
    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pip: AVPictureInPictureController) {
        onMain {
            guard controller === pip else { return }
            client?.pipStarting = false; client?.pipActive = true
            client?.pipStatus = "Picture in Picture active — you can switch apps"
            client?.finishBackgroundTransition(); video?.requestSyncFrame(); logState("did start")
            finishForegroundReturn()
        }
    }
    nonisolated func pictureInPictureController(_ pip: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        onMain {
            guard controller === pip else { return }
            client?.pipStarting = false; client?.pipActive = false
            recovery?.cancel(); recovery = nil; client?.setPiPRefresh(false); video?.setPiPEnabled(false)
            logState("start failed: \(String(reflecting: error))")
            client?.pipStatus = "PiP could not start: \(error.localizedDescription)"
            client?.pictureInPictureEnded(restoring: false)
        }
    }
    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pip: AVPictureInPictureController) {
        onMain {
            guard controller === pip else { return }
            returnRetry?.cancel(); returnRetry = nil
            recovery?.cancel(); recovery = nil; client?.setPiPRefresh(false); video?.setPiPEnabled(false)
            video?.showPreparedPiPSource(false); video?.requestSyncFrame(); logState("stopped")
            let wasRestoring = restoring; restoring = false
            client?.pipStarting = false; client?.pipActive = false
            client?.pipStatus = "Picture in Picture stopped"
            if paused { video?.resumeAfterPiPPause() }; paused = false
            client?.setPreviewPlaying(true)
            client?.pictureInPictureEnded(restoring: wasRestoring)
        }
    }
    nonisolated func pictureInPictureController(_ pip: AVPictureInPictureController,
                                   restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        onMain {
            guard controller === pip else { completionHandler(false); return }
            restoring = true; client?.controlsVisible = true
            completionHandler(video?.window != nil && client?.connected == true)
        }
    }
    nonisolated func pictureInPictureController(_ pip: AVPictureInPictureController, setPlaying playing: Bool) {
        onMain {
            guard controller === pip else { return }
            if paused && playing { video?.resumeAfterPiPPause() }
            paused = !playing; client?.setPreviewPlaying(playing)
            client?.setPiPRefresh(playing); if playing { video?.requestSyncFrame() }; logState("set playing \(playing)")
            pip.invalidatePlaybackState()
        }
    }
    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pip: AVPictureInPictureController) -> CMTimeRange {
        onMain { controller === pip && client?.connected == true ? CMTimeRange(start: .zero, duration: .positiveInfinity) : .invalid }
    }
    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pip: AVPictureInPictureController) -> Bool {
        onMain { paused }
    }
    nonisolated func pictureInPictureController(_ pip: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        onMain { guard controller === pip else { return }; video?.requestSyncFrame(); logState("render size \(newRenderSize.width)×\(newRenderSize.height)") }
    }
    nonisolated func pictureInPictureController(_ pip: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) { completionHandler() }
}
