import SwiftUI
import Speech
import AVFoundation

@MainActor final class DesktopDictation: ObservableObject {
    @Published var draft = ""
    @Published var status = ""
    @Published var recording = false
    @Published var finalizing = false
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var tapInstalled = false
    private var generation = UUID()
    private weak var client: DesktopSession?
    private var suspendedAudio = false
    private var limit: Task<Void, Never>?
    func begin(client: DesktopSession) async {
        guard !recording, !finalizing else { return }
        generation = UUID(); let token = generation; self.client = client
        recognition?.cancel(); recognition = nil; request = nil
        status = "Preparing English dictation…"
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.supportsOnDeviceRecognition else {
            status = "English on-device dictation is unavailable on this Mac."; return
        }
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard speech == .authorized else { status = "Allow Speech Recognition for Mac Mirroring in Settings."; return }
        let microphone = await withCheckedContinuation { continuation in
            AVCaptureDevice.requestAccess(for: .audio, completionHandler: { continuation.resume(returning: $0) })
        }
        guard microphone else { status = "Allow Microphone access for Mac Mirroring in Settings."; return }
        guard generation == token, client.connected else { return }
        await client.suspendAudioForVoice()
        guard generation == token, client.connected else { client.resumeAudioAfterVoice(); return }
        suspendedAudio = true
        self.recognizer = recognizer
        do {
            let input = engine.inputNode, format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw NSError(domain: "MicrophoneUnavailable", code: 1) }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.requiresOnDeviceRecognition = true; request.shouldReportPartialResults = true
            request.taskHint = .dictation; request.addsPunctuation = true
            self.request = request
            recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self, self.generation == token else { return }
                    if let result { self.draft = result.bestTranscription.formattedString }
                    if result?.isFinal == true { self.finishCapture(); self.finalizing = false; self.status = "Ready to insert" }
                    else if let error { self.finishCapture(); self.finalizing = false; self.status = error.localizedDescription }
                }
            }
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in request.append(buffer) }
            tapInstalled = true; engine.prepare(); try engine.start()
            recording = true; status = "Listening · English · On device"
            limit = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                self?.stop()
            }
        } catch { finishCapture(); status = "Could not start microphone: \(error.localizedDescription)" }
    }
    private func finishCapture() {
        limit?.cancel(); limit = nil; engine.stop()
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        recording = false
        if suspendedAudio {
            suspendedAudio = false
            client?.resumeAudioAfterVoice()
        }
    }
    func stop() {
        guard recording else { return }
        finishCapture(); request?.endAudio(); recognition?.finish(); finalizing = true; status = "Finishing…"
        let token = generation
        limit = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            guard let self, self.generation == token else { return }
            self.finalizing = false; self.status = "Ready to insert"
        }
    }
    func cancel() {
        generation = UUID(); finishCapture(); recognition?.cancel(); recognition = nil; request = nil; recognizer = nil; finalizing = false
    }
}
