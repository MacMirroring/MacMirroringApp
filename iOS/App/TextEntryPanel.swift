import SwiftUI
import Speech
import AVFAudio

enum TextEntryMode: String, Identifiable {
    case scribble, voice, keyboard
    var id: String { rawValue }
    var title: String {
        switch self {
        case .scribble: "Scribble"
        case .voice: "Voice · English"
        case .keyboard: "Keyboard"
        }
    }
    var instruction: String {
        switch self {
        case .scribble: "Write with Apple Pencil. Scribble turns your handwriting into text."
        case .voice: "Speak in English, then review your text before inserting it."
        case .keyboard: "Type your text, then tap Insert to send it to the selected Mac field."
        }
    }
    var placeholder: String {
        switch self {
        case .scribble: "Write here…"
        case .voice: "Your words appear here…"
        case .keyboard: "Type here…"
        }
    }
}

@MainActor final class EnglishDictation: ObservableObject {
    @Published var draft = ""
    @Published var status = ""
    @Published var starting = false
    @Published var recording = false
    @Published var finalizing = false
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var tapInstalled = false
    private var generation = UUID()
    private weak var client: ClientModel?
    private var suspendedAudio = false
    private var limit: Task<Void, Never>?
    private var onText: ((String) -> Void)?
    /// Live mode: phrases are handed over as they settle instead of one block at the end.
    private var onSegment: ((String) -> Void)?
    private var sentInUtterance = ""
    private var sentAnything = false
    private var restarts = 0
    private var lastTranscription: SFTranscription?
    /// Whole-draft mode: phrases the recognizer has moved on from, kept so a restarted
    /// transcript doesn't replace what was already said.
    private var committed = ""
    private var lastText = ""
    private func mergedDraft(_ text: String) -> String {
        if lastText.count >= 6 {
            let common = zip(text, lastText).prefix { $0 == $1 }.count
            if common * 2 < lastText.count {
                committed += (committed.isEmpty ? "" : " ") + lastText.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        lastText = text
        return committed.isEmpty ? text : text.isEmpty ? committed : committed + " " + text
    }
    private final class RequestBox: @unchecked Sendable {
        private let lock = NSLock(); private var request: SFSpeechAudioBufferRecognitionRequest?
        func set(_ value: SFSpeechAudioBufferRecognitionRequest?) { lock.lock(); request = value; lock.unlock() }
        func append(_ buffer: AVAudioPCMBuffer) { lock.lock(); request?.append(buffer); lock.unlock() }
    }
    private let requestBox = RequestBox()
    func begin(client: ClientModel, onText: ((String) -> Void)? = nil, onSegment: ((String) -> Void)? = nil) async {
        guard !starting, !recording, !finalizing else { return }
        generation = UUID(); let token = generation; self.client = client
        self.onText = onText; self.onSegment = onSegment
        sentInUtterance = ""; sentAnything = false; restarts = 0
        committed = ""; lastText = ""
        draft = ""
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.arguments.contains("--demo") {
            draft = "Let’s move the review to Friday at two, and send everyone the new notes."
            recording = true; status = "Listening · English · On device"
            return
        }
        #endif
        starting = true
        defer { if generation == token { starting = false } }
        recognition?.cancel(); recognition = nil; request = nil
        status = "Preparing English dictation…"
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), recognizer.supportsOnDeviceRecognition else {
            status = "English on-device dictation is unavailable on this device."; return
        }
        let speech = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard generation == token else { return }
        guard speech == .authorized else { status = "Allow Speech Recognition for Mac Mirroring in Settings."; return }
        let microphone = await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { continuation.resume(returning: $0) }
        }
        guard generation == token else { return }
        guard microphone else { status = "Allow Microphone access for Mac Mirroring in Settings."; return }
        // The voice sheet has neither callback; keyboard dictation passes onSegment.
        let sheetMode = onText == nil && onSegment == nil
        func allowed() -> Bool { client.connected && (sheetMode ? client.textEntryMode == .voice : client.fullMacKeyboardActive) }
        guard generation == token else { return }
        guard allowed(), UIApplication.shared.applicationState == .active else {
            status = "Couldn’t start listening. Tap again."; return
        }
        await client.suspendAudioForVoice(); suspendedAudio = true
        guard generation == token, allowed() else { finishCapture(); status = "Couldn’t start listening. Tap again."; return }
        self.recognizer = recognizer
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
            try session.setActive(true)
            let input = engine.inputNode, format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else { throw NSError(domain: "MicrophoneUnavailable", code: 1) }
            startRecognitionTask(token: token)
            let box = requestBox
            input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in box.append(buffer) }
            tapInstalled = true; engine.prepare(); try engine.start()
            recording = true
            status = onSegment == nil ? "Listening · English · On device" : "Listening · typing as you speak"
            limit = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(onSegment == nil ? 60 : 900)) } catch { return }
                self?.stop()
            }
        } catch { finishCapture(); status = "Could not start microphone: \(error.localizedDescription)" }
    }
    private func startRecognitionTask(token: UUID) {
        guard let recognizer else { return }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true; request.shouldReportPartialResults = true
        request.taskHint = .dictation; request.addsPunctuation = true
        self.request = request; requestBox.set(request)
        sentInUtterance = ""; lastTranscription = nil
        recognition = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.generation == token, self.request === request else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    self.draft = self.onSegment == nil ? self.mergedDraft(text) : text
                    self.lastTranscription = result.bestTranscription
                    if self.onSegment != nil { self.stream(result.bestTranscription, final: result.isFinal) }
                }
                if result?.isFinal == true || error != nil {
                    if self.onSegment != nil, self.recording, self.restarts < 50 {
                        // The recognizer ended its utterance; keep listening without dropping audio.
                        if let last = self.lastTranscription { self.stream(last, final: true) }
                        self.restarts += 1; self.startRecognitionTask(token: token)
                    } else if result?.isFinal == true { self.completeRecognition() }
                    else if let error { self.finishCapture(); self.finalizing = false; self.status = error.localizedDescription }
                }
            }
        }
    }
    /// Send only words that have stopped changing, and never send the same characters twice.
    private func stream(_ transcription: SFTranscription, final: Bool) {
        let text = transcription.formattedString
        var target = text
        if !final {
            let segments = transcription.segments
            guard let last = segments.last else { return }
            let cutoff = last.timestamp + last.duration - 0.9
            guard let stable = segments.last(where: { $0.timestamp + $0.duration <= cutoff }),
                  let range = Range(stable.substringRange, in: text) else { return }
            target = String(text[..<range.upperBound])
        }
        if !target.hasPrefix(sentInUtterance) {
            // Earlier words were revised. They can't be retracted from the Mac, so only append what's new,
            // unless the transcript clearly restarted.
            let common = zip(target, sentInUtterance).prefix { $0 == $1 }.count
            if common * 2 < sentInUtterance.count { sentInUtterance = "" }
        }
        guard target.count > sentInUtterance.count else { return }
        var delta = String(target.dropFirst(sentInUtterance.count))
        if sentInUtterance.isEmpty, sentAnything, let first = delta.first, !first.isWhitespace { delta = " " + delta }
        sentInUtterance = target
        guard !delta.isEmpty else { return }
        sentAnything = true
        onSegment?(delta)
    }
    private func finishCapture() {
        limit?.cancel(); limit = nil; engine.stop()
        if tapInstalled { engine.inputNode.removeTap(onBus: 0); tapInstalled = false }
        recording = false
        if suspendedAudio {
            suspendedAudio = false
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try? AVAudioSession.sharedInstance().setActive(true)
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
            self.recognition?.cancel()
            self.completeRecognition()
        }
    }
    private func completeRecognition() {
        generation = UUID()
        finishCapture()
        starting = false
        finalizing = false
        let completion = onText
        onText = nil
        if onSegment != nil, let last = lastTranscription { stream(last, final: true) }
        let live = onSegment != nil
        onSegment = nil
        status = completion == nil && !live ? "Ready to insert" : ""
        completion?(draft)
    }
    func cancel() {
        onText = nil; onSegment = nil; starting = false; status = ""
        generation = UUID(); finishCapture(); recognition?.cancel(); recognition = nil; request = nil; recognizer = nil; finalizing = false
    }
}

struct TextEntryPanel: View {
    @ObservedObject var client: ClientModel
    let mode: TextEntryMode
    let target: String
    @StateObject private var dictation = EnglishDictation()
    @FocusState private var editorFocused: Bool
    @Environment(\.dismiss) private var dismiss
    @AppStorage("VoiceAutoInsert") private var autoInsert = false
    /// What has already been typed on the Mac from this recording.
    @State private var confirmed = ""
    @State private var submitted: String?
    private var sameField: Bool { client.textFocus.editable && client.textFocus.token == target }
    private var unsent: String { String(dictation.draft.dropFirst(confirmed.count)) }
    private var showInsertedColors: Bool { mode == .voice && !confirmed.isEmpty }
    private var hasUnsent: Bool { !unsent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private func sendEnter() { finish(enter: true) }
    /// Stop listening if needed, type whatever is still waiting, and optionally press Return.
    private func finish(enter: Bool) {
        Task {
            if dictation.recording { dictation.stop() }
            for _ in 0..<40 where dictation.finalizing || dictation.recording || client.textInsertionPending {
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard sameField, !client.textInsertionPending else { return }
            if hasUnsent {
                guard unsent.utf8.count <= 8192 else { return }
                submitted = dictation.draft
                if enter { client.insertTextAndEnter(unsent, target: target) }
                else { client.insertText(unsent, target: target) }
            } else if !enter {
                dictation.cancel(); client.closeTextEntry()
            } else {
                // Everything was already inserted automatically; just press Return.
                client.pressEnter(); dictation.cancel(); client.closeTextEntry()
            }
        }
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var styledTranscript: Bool { dictation.recording || dictation.finalizing || showInsertedColors }
    private var voiceBody: some View {
        ScrollView {
            VStack(spacing: 14) {
                HStack {
                    Button { dictation.cancel(); dismiss() } label: {
                        Image(systemName: "xmark").font(.system(size: 16, weight: .semibold))
                            .frame(width: 36, height: 36).background(Color(uiColor: .tertiarySystemFill), in: Circle())
                    }.buttonStyle(.plain).accessibilityLabel("Close")
                    Spacer()
                    HStack(spacing: 8) {
                        Text("Auto insert").font(.subheadline).foregroundStyle(.secondary)
                        Toggle("Auto insert", isOn: $autoInsert).labelsHidden().tint(.green)
                    }.padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 4)
                        .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                }
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $dictation.draft).font(.title3)
                        .focused($editorFocused).scrollContentBackground(.hidden).padding(8)
                        .accessibilityLabel("Text to insert on Mac")
                        .disabled(styledTranscript || client.textInsertionPending)
                        .opacity(styledTranscript ? 0 : 1).allowsHitTesting(!styledTranscript)
                    if styledTranscript {
                        ScrollViewReader { proxy in
                            ScrollView {
                                (Text(String(dictation.draft.prefix(confirmed.count))).foregroundStyle(.green)
                                    + Text(unsent)).font(.title3).contentTransition(.opacity)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                                Color.clear.frame(height: 1).id("end")
                            }.onChange(of: dictation.draft) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
                        }.transition(.opacity)
                    }
                    if dictation.draft.isEmpty {
                        Text("Say something…").font(.title3).foregroundStyle(.tertiary).padding(16).allowsHitTesting(false)
                    }
                }.frame(height: 132)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .animation(.easeInOut(duration: 0.45), value: styledTranscript)
                    .animation(.easeInOut(duration: 0.45), value: confirmed)
                Label("On your Mac", systemImage: "checkmark")
                    .font(.footnote).foregroundStyle(.green).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 4)
                    .opacity(showInsertedColors ? 1 : 0)
                    .animation(.easeInOut(duration: 0.45), value: showInsertedColors)
                    .accessibilityHidden(!showInsertedColors)
                listeningOrb
                VStack(spacing: 6) {
                    if !client.textFocus.editable {
                        Label("No text field is selected on the Mac. Click one there first.", systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(.orange).multilineTextAlignment(.center)
                    } else if !sameField {
                        Text("The Mac field changed. Close this and select it again.").font(.footnote).foregroundStyle(.secondary)
                    }
                    if !dictation.recording, !dictation.starting, !dictation.finalizing,
                       !dictation.status.isEmpty, dictation.status != "Ready to insert" {
                        Text(dictation.status).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                    if let failure = client.textInsertionResult, !failure.success, !client.textInsertionStatus.isEmpty {
                        Text(client.textInsertionStatus).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
                }
                HStack(spacing: 10) {
                    Button { finish(enter: false) } label: {
                        Text("Insert").font(.body.weight(.medium)).frame(maxWidth: .infinity, minHeight: 34)
                    }.buttonStyle(.bordered).controlSize(.large)
                        .disabled(!sameField || !hasUnsent || unsent.utf8.count > 8192 || client.textInsertionPending)
                    Button { finish(enter: true) } label: {
                        Label("Insert and Enter", systemImage: "return").font(.body.weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }.buttonStyle(.borderedProminent).controlSize(.large).tint(Color(uiColor: .label))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .disabled(!sameField || client.textInsertionPending || (!hasUnsent && !dictation.recording && confirmed.isEmpty))
                }
            }.padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 20)
        }.background(Color(uiColor: .systemGroupedBackground))
    }
    private var listeningOrb: some View {
        let live = dictation.recording
        return VStack(spacing: 8) {
            Button {
                Haptics.press()
                if dictation.recording { dictation.stop() } else { Task { await dictation.begin(client: client) } }
            } label: {
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !live || reduceMotion)) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    let pulse = live && !reduceMotion ? 0.5 + 0.5 * sin(t * 3.2) : 0
                    ZStack {
                        Circle().fill((live ? Color.red : Color.accentColor).opacity(0.12)).frame(width: 96, height: 96)
                            .scaleEffect(1 + 0.08 * pulse)
                        Circle().fill((live ? Color.red : Color.accentColor).opacity(0.22)).frame(width: 78, height: 78)
                            .scaleEffect(1 + 0.05 * (1 - pulse))
                        Circle().fill(live ? Color.red : Color.accentColor).frame(width: 60, height: 60)
                        Image(systemName: "mic.fill").font(.system(size: 26, weight: .medium)).foregroundStyle(.white)
                    }
                }
            }.buttonStyle(.plain).disabled(dictation.finalizing || client.textInsertionPending)
                .accessibilityLabel(live ? "Stop listening" : "Listen")
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !live || reduceMotion)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                HStack(alignment: .center, spacing: 3) {
                    ForEach(0..<9, id: \.self) { index in
                        let level = live ? (reduceMotion ? 0.5 : 0.5 + 0.5 * sin(t * 6 + Double(index) * 0.9)) : 0
                        Capsule().fill(live ? Color.red : Color.secondary.opacity(0.4))
                            .frame(width: 3, height: 4 + 14 * level)
                    }
                }.frame(height: 18)
            }.accessibilityHidden(true)
            Text(live ? "Listening · tap to stop" : dictation.starting ? "Getting ready…" : dictation.finalizing ? "Finishing…" : "Tap to listen")
                .font(.subheadline).foregroundStyle(.secondary)
        }.padding(.vertical, 4)
    }
    var body: some View {
        Group { if mode == .voice { voiceBody } else { NavigationStack {
            // Scrolls instead of overflowing underneath the top bar on a short sheet.
            ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if mode != .voice {
                    Text(mode.instruction)
                        .font(.callout).foregroundStyle(.secondary)
                }
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $dictation.draft).font(.title3)
                        .focused($editorFocused)
                        .scrollContentBackground(.hidden).padding(8)
                        .accessibilityLabel("Text to insert on Mac")
                        .disabled(dictation.recording || dictation.finalizing || client.textInsertionPending)
                        .opacity(showInsertedColors ? 0 : 1).allowsHitTesting(!showInsertedColors)
                    if showInsertedColors {
                        // Read-only view: green is already on the Mac, white is still waiting.
                        ScrollView {
                            (Text(String(dictation.draft.prefix(confirmed.count))).foregroundStyle(.green)
                                + Text(unsent)).font(.title3)
                                .contentTransition(.opacity)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        }.accessibilityLabel("Dictated text. Inserted part is highlighted.")
                        .transition(.opacity)
                    }
                    if dictation.draft.isEmpty {
                        Text(mode.placeholder)
                            .font(.title3).foregroundStyle(.tertiary).padding(16).allowsHitTesting(false)
                    }
                }.frame(minHeight: 180).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 20))
                    .animation(.easeInOut(duration: 0.45), value: showInsertedColors)
                    .animation(.easeInOut(duration: 0.45), value: confirmed)
                if mode == .voice {
                    // Space is always reserved so nothing below jumps when it fades in.
                    Label("Green text is already on the Mac", systemImage: "checkmark.circle.fill")
                        .font(.footnote).foregroundStyle(.green)
                        .opacity(showInsertedColors ? 1 : 0)
                        .animation(.easeInOut(duration: 0.45), value: showInsertedColors)
                        .accessibilityHidden(!showInsertedColors)
                }
                if mode == .scribble {
                    Text("Requires Scribble enabled in Settings → Apple Pencil.").font(.footnote).foregroundStyle(.secondary)
                }
                if dictation.draft.utf8.count > 8192 { Text("Insert a shorter passage.").font(.footnote).foregroundStyle(.secondary) }
                if mode == .voice {
                    Button {
                        if dictation.recording { dictation.stop() } else { Task { await dictation.begin(client: client) } }
                    } label: {
                        Label {
                            Text(dictation.recording ? "Stop Listening" : "Listen")
                        } icon: {
                            Image(systemName: dictation.recording ? "waveform" : "mic.fill")
                                .symbolEffect(.variableColor.iterative.reversing, isActive: dictation.recording)
                        }
                    }.buttonStyle(.borderedProminent).tint(dictation.recording ? .red : .accentColor)
                        .disabled(dictation.finalizing || client.textInsertionPending)
                    Toggle("Auto Insert", isOn: $autoInsert)
                    // Only problems are worth showing; normal progress is obvious from the button.
                    if !dictation.recording, !dictation.starting, !dictation.finalizing,
                       !dictation.status.isEmpty, dictation.status != "Ready to insert" {
                        Text(dictation.status).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if !client.textFocus.editable {
                    Label("No text field is selected on the Mac. Click one there, then tap Insert.", systemImage: "exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                } else if !sameField {
                    Text("The Mac field changed. Close this panel and select it again.").font(.callout).foregroundStyle(.secondary)
                }
                if let failure = client.textInsertionResult, !failure.success, !client.textInsertionStatus.isEmpty {
                    Text(client.textInsertionStatus).font(.callout).foregroundStyle(.secondary)
                } else if mode != .voice, !client.textInsertionStatus.isEmpty {
                    Text(client.textInsertionStatus).font(.callout).foregroundStyle(.secondary)
                }
            }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            }.background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle(mode.title).navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Close") { dictation.cancel(); dismiss() } }
                    if mode == .voice {
                        ToolbarItem(placement: .principal) {
                            Button("Enter", systemImage: "return") { sendEnter() }
                                .buttonStyle(.bordered).controlSize(.small)
                                .disabled(!sameField || client.textInsertionPending || (!hasUnsent && !dictation.recording && confirmed.isEmpty))
                        }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Insert") { submitted = dictation.draft; client.insertText(unsent, target: target) }
                            .disabled(!sameField || !hasUnsent || unsent.utf8.count > 8192 || dictation.recording || dictation.finalizing || client.textInsertionPending)
                    }
                }
        } } }.presentationDetents(mode == .voice ? [.height(540), .large] : mode == .keyboard ? [.large] : [.medium, .large])
            .presentationDragIndicator(mode == .voice ? .visible : .automatic)
            .interactiveDismissDisabled(dictation.recording)
            .task {
                if mode == .voice { await dictation.begin(client: client) }
                if mode == .keyboard {
                    // Let the sheet mount its native editor before focusing it.
                    do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                    editorFocused = true
                }
            }
            .onDisappear { editorFocused = false; dictation.cancel() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in dictation.stop() }
            .onChange(of: dictation.draft) { _, draft in if draft.isEmpty { confirmed = ""; submitted = nil } }
            .onChange(of: client.textInsertionResult?.request) { _, _ in
                guard let result = client.textInsertionResult else { return }
                if result.success, let sent = submitted {
                    confirmed = sent
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
                submitted = nil
            }
            // A pause (no change for a moment) types what's new and keeps recording.
            .task(id: "\(autoInsert)-\(dictation.draft)-\(dictation.recording)-\(client.textInsertionPending)-\(confirmed)") {
                guard mode == .voice, autoInsert, dictation.recording, sameField, !client.textInsertionPending, hasUnsent,
                      unsent.utf8.count <= 8192 else { return }
                do { try await Task.sleep(for: .seconds(1.2)) } catch { return }
                guard autoInsert, dictation.recording, sameField, !client.textInsertionPending, hasUnsent else { return }
                submitted = dictation.draft
                client.insertText(unsent, target: target, keepOpen: true)
            }
    }
}

/// A nonmodal card: only the visible card participates in hit testing.
/// Empty space in the geometry overlay passes through to the remote canvas.
struct FloatingWritingPanel: View {
    @ObservedObject var client: ClientModel
    let mode: TextEntryMode
    @State private var draft = ""
    @State private var normalizedCenter: CGPoint?
    @State private var dragOrigin: CGPoint?
    @State private var keyboardFrame = CGRect.zero
    @State private var followKeyboard = true
    @State private var showFloatingKeyboardTip = false
    @State private var editorFocused = false
    @State private var composing = false
    @AppStorage("autoSendText") private var autoSend = false
    @State private var submittedDraft: String?
    @State private var confirmedDraft = ""
    @State private var autoSendStopped = false
    private var sameField: Bool {
        client.textFocus.editable && client.textFocus.token == client.textEntryTarget
    }
    private var unsentText: String? { TextDraftAcknowledgement.remaining(current: draft, sent: confirmedDraft) }
    private var canInsert: Bool {
        sameField && unsentText?.isEmpty == false && (unsentText?.utf8.count ?? 0) <= 8192
            && !client.textInsertionPending && !composing
    }
    var body: some View {
        GeometryReader { geometry in
            let width = min(380.0, max(0, geometry.size.width - 32))
            let height = min((mode == .scribble ? 354.0 : 298.0) + (showFloatingKeyboardTip ? 44 : 0), max(0, geometry.size.height - 32))
            let size = CGSize(width: width, height: height)
            let center = placement(in: geometry.size, card: size)
            card(size: size, drag: DragGesture(minimumDistance: 0, coordinateSpace: .named("WritingPanelArea"))
                .onChanged { value in
                    let start = dragOrigin ?? center
                    if dragOrigin == nil { dragOrigin = start; followKeyboard = false }
                    let moved = clamped(CGPoint(x: start.x + value.translation.width,
                                                y: start.y + value.translation.height),
                                        in: geometry.size, card: size)
                    normalizedCenter = CGPoint(x: moved.x / max(1, geometry.size.width),
                                               y: moved.y / max(1, geometry.size.height))
                }
                .onEnded { _ in dragOrigin = nil })
                .position(center)
                .transaction { if dragOrigin != nil { $0.animation = nil } }
        }
        .background(KeyboardFrameObserver(frame: $keyboardFrame))
        .coordinateSpace(name: "WritingPanelArea")
        .task(id: "\(autoSend)-\(draft)-\(confirmedDraft)-\(composing)-\(client.textEntryTarget ?? "")") {
            guard autoSend, !autoSendStopped, canInsert else { return }
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard autoSend, !autoSendStopped, canInsert, client.connected,
                  UIApplication.shared.applicationState == .active else { return }
            sendDraft(keepOpen: true)
        }
        .onChange(of: autoSend) { _, _ in autoSendStopped = false }
        .onChange(of: client.textEntryTarget) { _, _ in
            autoSendStopped = false; confirmedDraft = ""; submittedDraft = nil
        }
        .onChange(of: draft) { _, _ in
            if unsentText == nil {
                autoSendStopped = true
                client.textInsertionStatus = "Already-sent text changed. Correct it on the Mac, or reopen this panel."
            }
        }
        .onChange(of: client.textInsertionResult?.request) { _, _ in consumeTextResult() }
        .onChange(of: composing) { _, marked in if !marked { consumeTextResult() } }
        .onChange(of: editorFocused) { _, focused in client.textEditorFocused = focused }
        .onChange(of: client.textEditorFocused) { _, focused in
            if !focused { editorFocused = false }
        }
        .task {
            if mode == .keyboard {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                editorFocused = true
            }
        }
        .onDisappear { client.textEditorFocused = false }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            editorFocused = false
        }
    }
    private func card<G: Gesture>(size: CGSize, drag: G) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: mode == .scribble ? "pencil.tip" : "keyboard")
                    Text(mode.title).font(.headline)
                    Image(systemName: "line.3.horizontal").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 32).contentShape(Rectangle()).gesture(drag)
                .accessibilityHint("Drag to move this panel")
                if mode == .keyboard {
                    Menu {
                        Button("Use floating keyboard", systemImage: "keyboard") {
                            editorFocused = true; followKeyboard = true; showFloatingKeyboardTip = true
                        }
                        Toggle("Follow floating keyboard", isOn: $followKeyboard)
                    } label: {
                        Image(systemName: "keyboard.badge.ellipsis").frame(width: 36, height: 36)
                    }.accessibilityLabel("Keyboard options")
                }
                Button { editorFocused = false; client.closeTextEntry() } label: {
                    Image(systemName: "xmark").font(.subheadline.weight(.semibold))
                        .frame(width: 36, height: 36).background(.quaternary, in: Circle())
                }.buttonStyle(.plain).accessibilityLabel("Close text panel")
            }
            ZStack(alignment: .topLeading) {
                WritingDraftEditor(text: $draft, focused: $editorFocused, composing: $composing)
                    .padding(4)
                    .accessibilityLabel(mode == .scribble ? "Write text for Mac" : "Type text for Mac")

                if draft.isEmpty {
                    Text(mode.placeholder).foregroundStyle(.secondary).padding(12).allowsHitTesting(false)
                }
            }
            .frame(maxHeight: .infinity)
            .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 14))
            if !sameField {
                HStack {
                    Text(client.textFocus.editable ? "Selected field changed" : "Select a text field on the Mac")
                        .font(.caption).foregroundStyle(.secondary)
                    if client.textFocus.editable {
                        Button("Use Field") { client.useSelectedTextField() }
                            .font(.caption.weight(.semibold)).disabled(client.textInsertionPending)
                    }
                }
            } else if !client.textInsertionStatus.isEmpty {
                Text(client.textInsertionStatus).font(.caption).foregroundStyle(.secondary)
            } else if draft.utf8.count > 8192 {
                Text("Insert a shorter passage.").font(.caption).foregroundStyle(.secondary)
            }
            if showFloatingKeyboardTip {
                HStack(alignment: .top) {
                    Text("Pinch the onscreen keyboard inward, then swipe to type. Drag its bottom handle to move both.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button { showFloatingKeyboardTip = false } label: { Image(systemName: "xmark.circle.fill") }
                        .accessibilityLabel("Dismiss keyboard tip")
                }
            }
            Toggle(isOn: $autoSend) {
                Text("Auto-send").font(.subheadline)
            }.toggleStyle(.switch).controlSize(.small)
            HStack {
                Text(autoSendStopped ? "Paused · check the Mac text" : autoSend ? "Sends after a brief pause" : mode == .scribble ? "Write with Apple Pencil" : "Type, then insert")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button { autoSendStopped = false; sendDraft(keepOpen: autoSend) } label: {
                    if client.textInsertionPending { ProgressView().controlSize(.small) }
                    else { Label("Insert", systemImage: "arrow.up") }
                }
                .buttonStyle(.borderedProminent).controlSize(.regular).disabled(!canInsert)
            }
        }
        .padding(16).frame(width: size.width, height: size.height)
        .modifier(WritingPanelGlass())
        .shadow(color: .black.opacity(0.16), radius: 18, y: 8)
    }
    private func consumeTextResult() {
        guard let sent = submittedDraft, let result = client.textInsertionResult else { return }
        if !result.success { submittedDraft = nil; autoSendStopped = true; return }
        // Keep the local text for handwriting/autocorrection context. Advance
        // only the acknowledged prefix, after any marked text commits.
        guard !composing else { return }
        submittedDraft = nil
        if TextDraftAcknowledgement.remaining(current: draft, sent: sent) != nil { confirmedDraft = sent }
        else {
            autoSendStopped = true
            client.textInsertionStatus = "Text changed while sending. Check the Mac before sending more."
        }
    }
    private func sendDraft(keepOpen: Bool) {
        guard canInsert, let target = client.textEntryTarget, let text = unsentText else { return }
        submittedDraft = draft
        client.insertText(text, target: target, keepOpen: keepOpen)
    }
    private func placement(in bounds: CGSize, card: CGSize) -> CGPoint {
        if mode == .keyboard, followKeyboard,
           keyboardFrame.width > 100, keyboardFrame.width < bounds.width * 0.8,
           keyboardFrame.height > 100, keyboardFrame.intersects(CGRect(origin: .zero, size: bounds)) {
            // Follow the system-owned keyboard; its bottom handle moves the pair.
            // If it approaches the top edge, place the card below it instead.
            let y = keyboardFrame.minY >= card.height + 24
                ? keyboardFrame.minY - card.height / 2 - 8
                : keyboardFrame.maxY + card.height / 2 + 8
            return clamped(CGPoint(x: keyboardFrame.midX, y: y), in: bounds, card: card)
        }
        let proposed = normalizedCenter.map { CGPoint(x: $0.x * bounds.width, y: $0.y * bounds.height) }
            ?? CGPoint(x: bounds.width - card.width / 2 - 16, y: bounds.height - card.height / 2 - 16)
        return clamped(proposed, in: bounds, card: card)
    }
    private func clamped(_ point: CGPoint, in bounds: CGSize, card: CGSize) -> CGPoint {
        CGPoint(x: min(bounds.width - card.width / 2 - 16, max(card.width / 2 + 16, point.x)),
                y: min(bounds.height - card.height / 2 - 16, max(card.height / 2 + 16, point.y)))
    }
}

private struct WritingPanelGlass: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @ViewBuilder func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)
        if reduceTransparency { content.background(Color(uiColor: .secondarySystemBackground), in: shape) }
        else if #available(iOS 26.0, *) { content.glassEffect(.regular, in: shape) }
        else { content.background(.regularMaterial, in: shape) }
    }
}

/// Native text editing with composition visibility: do not auto-send unfinished
/// IME/Scribble marked text, or replace the editor while the user is typing.
private struct WritingDraftEditor: UIViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    @Binding var composing: Bool
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.delegate = context.coordinator
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 8, left: 4, bottom: 8, right: 4)
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.parent = self
        if view.text != text, view.markedTextRange == nil { view.text = text }
        if focused && !view.isFirstResponder { view.becomeFirstResponder() }
        else if !focused && view.isFirstResponder { view.resignFirstResponder() }
    }
    static func dismantleUIView(_ view: UITextView, coordinator: Coordinator) { view.delegate = nil; view.resignFirstResponder() }
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: WritingDraftEditor
        init(_ parent: WritingDraftEditor) { self.parent = parent }
        func textViewDidChange(_ view: UITextView) {
            parent.composing = view.markedTextRange != nil
            parent.text = view.text
        }
        func textViewDidChangeSelection(_ view: UITextView) {
            let marked = view.markedTextRange != nil
            if parent.composing != marked { parent.composing = marked }
        }
        func textViewDidBeginEditing(_ view: UITextView) { if !parent.focused { parent.focused = true } }
        func textViewDidEndEditing(_ view: UITextView) {
            if parent.focused { parent.focused = false }
            if parent.composing { parent.composing = false }
        }
    }
}

/// Observe the public layout guide, including the user-positioned floating
/// keyboard. This view never handles touches or tries to move Apple's keyboard.
private struct KeyboardFrameObserver: UIViewRepresentable {
    @Binding var frame: CGRect
    func makeUIView(context: Context) -> TrackingView {
        let view = TrackingView()
        view.isUserInteractionEnabled = false
        view.keyboardLayoutGuide.followsUndockedKeyboard = true
        // Referencing the guide in constraints keeps layout callbacks active
        // while the system keyboard moves, even though the observer is clear.
        let probe = UIView()
        probe.isHidden = true; probe.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(probe)
        NSLayoutConstraint.activate([
            probe.leadingAnchor.constraint(equalTo: view.keyboardLayoutGuide.leadingAnchor),
            probe.trailingAnchor.constraint(equalTo: view.keyboardLayoutGuide.trailingAnchor),
            probe.topAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            probe.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.bottomAnchor)
        ])
        return view
    }
    func updateUIView(_ view: TrackingView, context: Context) {
        view.changed = { value in if frame != value { frame = value } }
    }
    static func dismantleUIView(_ view: TrackingView, coordinator: ()) { view.changed = nil }
    final class TrackingView: UIView {
        var changed: ((CGRect) -> Void)?
        private var previous = CGRect.null
        override func layoutSubviews() {
            super.layoutSubviews()
            let rect = keyboardLayoutGuide.layoutFrame
            guard rect != previous else { return }
            previous = rect
            DispatchQueue.main.async { [weak self] in
                guard let self, self.previous == rect else { return }
                self.changed?(rect)
            }
        }
    }
}

/// The system needs a local UITextInput responder to own its floating keyboard.
/// Its text is never displayed as a draft: committed edits are forwarded live.
struct DirectMacKeyboard: View {
    @ObservedObject var client: ClientModel
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            NativeDirectKeyboard(client: client)
                .frame(width: 1, height: 1)
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            HStack(spacing: 10) {
                if !client.liveKeyboardError.isEmpty {
                    Text(client.liveKeyboardError).font(.caption).frame(maxWidth: 260)
                }
                Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down") { client.finishLiveKeyboard() }
                    .labelStyle(.iconOnly).accessibilityLabel("Hide Keyboard")
            }
            .padding(10).background(.regularMaterial, in: Capsule()).padding(16)
        }
        .onChange(of: client.keyboardConnected) { _, connected in if connected { client.closeTextEntry() } }
        .onDisappear { client.textEditorFocused = false }
    }
}

/// Touch Bar style shortcuts above the iOS keyboard, in a keyboard-material input accessory view.
/// Centers its content when it fits; otherwise it starts at the left, where the general shortcuts are.
final class CenteringScrollView: UIScrollView {
    override func layoutSubviews() {
        super.layoutSubviews()
        let slack = max(0, bounds.width - contentSize.width)
        let inset = slack / 2
        if contentInset.left != inset { contentInset.left = inset; contentInset.right = inset }
    }
}

/// Touch Bar style shortcuts above the iOS keyboard: a floating, rounded glass pill that hugs its buttons,
/// centered over the keyboard, with the general set on the left and the front app's own buttons on the right.
enum ShortcutAccessory {
    static var enabled: Bool { UserDefaults.standard.object(forKey: "ShortcutRow") as? Bool ?? true }
    @MainActor static func make(client: ClientModel) -> UIView {
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 52))
        bar.autoresizingMask = .flexibleWidth
        bar.backgroundColor = .clear
        let pill: UIVisualEffectView
        if #available(iOS 26.0, *) { pill = UIVisualEffectView(effect: UIGlassEffect()) }
        else { pill = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial)) }
        pill.clipsToBounds = true; pill.layer.cornerRadius = 22; pill.layer.cornerCurve = .continuous
        pill.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(pill)
        let scroll = CenteringScrollView(); scroll.showsHorizontalScrollIndicator = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        pill.contentView.addSubview(scroll)
        let stack = UIStackView(); stack.axis = .horizontal; stack.spacing = 2; stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false
        var separated = false
        for shortcut in MacShortcut.set(for: client.frontAppBundle) {
            if shortcut.contextual && !separated {
                separated = true
                let rule = UIView(); rule.backgroundColor = .separator; rule.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([rule.widthAnchor.constraint(equalToConstant: 1), rule.heightAnchor.constraint(equalToConstant: 22)])
                stack.addArrangedSubview(rule)
            }
            var configuration = UIButton.Configuration.plain()
            configuration.image = UIImage(systemName: shortcut.symbol)
            configuration.baseForegroundColor = shortcut.contextual ? .tintColor : .label
            configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 11, bottom: 8, trailing: 11)
            let button = UIButton(configuration: configuration, primaryAction: UIAction { [weak client] _ in
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                client?.sendShortcut(modifiers: shortcut.modifiers, key: shortcut.key)
            })
            button.accessibilityLabel = shortcut.id
            stack.addArrangedSubview(button)
        }
        scroll.addSubview(stack)
        let natural = pill.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: 16)
        natural.priority = .defaultHigh
        NSLayoutConstraint.activate([
            pill.centerXAnchor.constraint(equalTo: bar.centerXAnchor),
            pill.topAnchor.constraint(equalTo: bar.topAnchor, constant: 4),
            pill.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -4),
            pill.widthAnchor.constraint(lessThanOrEqualTo: bar.widthAnchor, constant: -24),
            natural,
            scroll.leadingAnchor.constraint(equalTo: pill.contentView.leadingAnchor), scroll.trailingAnchor.constraint(equalTo: pill.contentView.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: pill.contentView.topAnchor), scroll.bottomAnchor.constraint(equalTo: pill.contentView.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
        ])
        return bar
    }
    /// Phone only; sets or clears the bar to match Settings. Returns whether it changed (the keyboard must reload).
    @MainActor static func apply(to view: UITextView, client: ClientModel) {
        let wanted = enabled
        let name = MacShortcut.setName(for: client.frontAppBundle)
        if wanted == (view.inputAccessoryView != nil) && (!wanted || view.inputAccessoryView?.accessibilityIdentifier == name) { return }
        let bar = wanted ? make(client: client) : nil
        bar?.accessibilityIdentifier = name
        view.inputAccessoryView = bar
        if view.isFirstResponder { view.reloadInputViews() }
    }
}

/// Native software keyboard with ordinary key delivery; no remote field token.
struct PortraitKeyboardHost: UIViewRepresentable {
    @ObservedObject var client: ClientModel
    func makeCoordinator() -> Coordinator { Coordinator(client) }
    func makeUIView(context: Context) -> KeyboardView {
        let view = KeyboardView()
        view.backgroundColor = .clear; view.textColor = .clear; view.tintColor = .clear
        view.autocorrectionType = .no; view.spellCheckingType = .no
        view.autocapitalizationType = .none; view.smartQuotesType = .no; view.smartDashesType = .no
        view.textContentType = nil; view.isScrollEnabled = false
        view.inputAssistantItem.leadingBarButtonGroups = []; view.inputAssistantItem.trailingBarButtonGroups = []
        view.delegate = context.coordinator
        view.emptyBackspace = { [weak client] in client?.sendPortraitKeyboard(.init(backspaces:1,text:"")) }
        view.hardwareKey = { [weak client] in client?.physicalKeyboardKey($0,$1,$2) }
        context.coordinator.epoch = client.portraitKeyboardEpoch
        ShortcutAccessory.apply(to: view, client: client)
        return view
    }
    func updateUIView(_ view: KeyboardView, context: Context) {
        context.coordinator.client = client
        ShortcutAccessory.apply(to: view, client: client)
        if context.coordinator.epoch != client.portraitKeyboardEpoch {
            context.coordinator.epoch = client.portraitKeyboardEpoch
            context.coordinator.clear(view)
        }
        if client.rawSoftwareKeyboardActive {
            if !view.isFirstResponder {
                DispatchQueue.main.async { [weak view, weak client] in
                    guard let client, client.rawSoftwareKeyboardActive, let view, view.window != nil else { return }
                    client.textEditorFocused = true; UIView.performWithoutAnimation { view.becomeFirstResponder() }
                }
            }
        } else if view.isFirstResponder { UIView.performWithoutAnimation { view.resignFirstResponder() } }
    }
    static func dismantleUIView(_ view: KeyboardView, coordinator: Coordinator) {
        view.delegate = nil; view.emptyBackspace = nil; view.hardwareKey = nil; view.resignFirstResponder()
    }
    final class KeyboardView: UITextView {
        var emptyBackspace: (() -> Void)?
        var hardwareKey: ((Int,Bool,UIKeyModifierFlags) -> Void)?
        override func deleteBackward() {
            if text.isEmpty && markedTextRange == nil { emptyBackspace?() } else { super.deleteBackward() }
        }
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses { if let key = press.key { hardwareKey?(Int(key.keyCode.rawValue),true,key.modifierFlags) } }
        }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses { if let key = press.key { hardwareKey?(Int(key.keyCode.rawValue),false,key.modifierFlags) } }
        }
        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var client: ClientModel
        var epoch: UUID?
        private var last = ""
        private var synchronizing = false
        init(_ client: ClientModel) { self.client = client }
        func clear(_ view: UITextView) {
            synchronizing = true; last = ""; view.text = ""; synchronizing = false
        }
        func textViewDidChange(_ view: UITextView) { commit(view) }
        func textViewDidChangeSelection(_ view: UITextView) {
            guard !synchronizing, view.markedTextRange == nil else { return }
            let end = (view.text as NSString).length
            if view.selectedRange != NSRange(location:end,length:0) { view.selectedRange = NSRange(location:end,length:0) }
            commit(view)
        }
        private func commit(_ view: UITextView) {
            guard !synchronizing, view.markedTextRange == nil, client.rawSoftwareKeyboardActive else { return }
            let next = view.text ?? ""
            guard next != last else { return }
            guard let edit = RemoteKeyboardEdit.delta(from:last,to:next) else {
                client.portraitKeyboardStatus = "Text change too large"; clear(view); return
            }
            last = next; client.sendPortraitKeyboard(edit)
            // Local context is only for native composition, never the Mac field.
            if next.utf8.count > 2048 || edit.text.contains("\n") || edit.text.contains("\t") { clear(view) }
        }
    }
}

private struct NativeDirectKeyboard: UIViewRepresentable {
    @ObservedObject var client: ClientModel
    func makeCoordinator() -> Coordinator { Coordinator(client) }
    func makeUIView(context: Context) -> LiveInputView {
        let view = LiveInputView()
        view.backgroundColor = .clear; view.textColor = .clear; view.tintColor = .clear
        view.delegate = context.coordinator
        view.autocorrectionType = .yes; view.spellCheckingType = .yes
        view.smartQuotesType = .no; view.smartDashesType = .no
        view.textContentType = nil
        view.inputAssistantItem.leadingBarButtonGroups = []; view.inputAssistantItem.trailingBarButtonGroups = []
        view.emptyBackspace = { [weak client] in client?.backspaceFromLiveKeyboard() }
        view.hardwareKey = { [weak client] in client?.physicalKeyboardKey($0, $1, $2) }
        context.coordinator.epoch = client.liveKeyboardEpoch
        ShortcutAccessory.apply(to: view, client: client)
        return view
    }
    func updateUIView(_ view: LiveInputView, context: Context) {
        context.coordinator.client = client
        ShortcutAccessory.apply(to: view, client: client)
        if context.coordinator.epoch != client.liveKeyboardEpoch {
            context.coordinator.epoch = client.liveKeyboardEpoch
            context.coordinator.synchronizing = true
            view.text = ""
            context.coordinator.synchronizing = false
        }
        if !client.liveKeyboardError.isEmpty || (client.portraitWorkspaceActive && !client.portraitKeyboardActive) {
            if view.isFirstResponder { view.resignFirstResponder() }
        } else if client.connected && (client.textEntryMode == .keyboard || client.portraitKeyboardActive) && !view.isFirstResponder {
            DispatchQueue.main.async { [weak view, weak client] in
                guard let client, client.connected, (client.textEntryMode == .keyboard || client.portraitKeyboardActive), client.liveKeyboardError.isEmpty else { return }
                client.textEditorFocused = true; view?.becomeFirstResponder()
            }
        }
    }
    static func dismantleUIView(_ view: LiveInputView, coordinator: Coordinator) {
        view.delegate = nil; view.emptyBackspace = nil; view.resignFirstResponder()
    }
    final class LiveInputView: UITextView {
        var emptyBackspace: (() -> Void)?
        var hardwareKey: ((Int, Bool, UIKeyModifierFlags) -> Void)?
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses { if let key = press.key { hardwareKey?(Int(key.keyCode.rawValue), true, key.modifierFlags) } }
        }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            for press in presses { if let key = press.key { hardwareKey?(Int(key.keyCode.rawValue), false, key.modifierFlags) } }
        }
        override func deleteBackward() {
            if text.isEmpty && markedTextRange == nil { emptyBackspace?() }
            else { super.deleteBackward() }
        }
        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
    }
    final class Coordinator: NSObject, UITextViewDelegate {
        var client: ClientModel
        var epoch: UUID?
        var synchronizing = false
        init(_ client: ClientModel) { self.client = client }
        func textViewDidChange(_ view: UITextView) { commit(view) }
        func textViewDidChangeSelection(_ view: UITextView) {
            guard !synchronizing, view.markedTextRange == nil else { return }
            // The local buffer models the Mac caret at its end; don't permit a
            // hidden local caret to diverge through keyboard cursor gestures.
            let end = (view.text as NSString).length
            if view.selectedRange != NSRange(location: end, length: 0) { view.selectedRange = NSRange(location: end, length: 0) }
            commit(view)
        }
        private func commit(_ view: UITextView) {
            guard !synchronizing, view.markedTextRange == nil, client.liveKeyboardError.isEmpty else { return }
            guard client.textFocus.editable, let target = client.textEntryTarget, target == client.textFocus.token,
                  client.textEntryMode == .keyboard else {
                if !view.text.isEmpty { view.text = "" }; return
            }
            client.updateLiveKeyboard(view.text)
        }
    }
}

/// A native Scribble field placed over AX-reported remote field geometry. Its
/// characters are transparent: the stream supplies the actual Mac text image.
/// Only Pencil hits are captured; fingers and pointers pass through to canvas.
final class DirectPencilField: UITextView, UITextViewDelegate, UIIndirectScribbleInteractionDelegate {
    typealias ElementIdentifier = String
    private weak var client: ClientModel?
    private var fieldToken: String?
    private var epoch: UUID?
    private var syncing = false
    init() {
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        backgroundColor = .clear; textColor = .clear; tintColor = .clear
        font = .preferredFont(forTextStyle: .body)
        isScrollEnabled = false; isHidden = true
        inputView = UIView(frame: .zero) // Handwriting doesn't summon the software keyboard.
        inputAssistantItem.leadingBarButtonGroups = []; inputAssistantItem.trailingBarButtonGroups = []
        smartQuotesType = .no; smartDashesType = .no
        accessibilityElementsHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }
    func sync(client: ClientModel, contentRect: CGRect) {
        guard !syncing else { return }; syncing = true; defer { syncing = false }
        self.client = client
        if isFirstResponder && !client.directPencilWriting { resignFirstResponder() }
        let enabled = client.connected && client.pencilMode && client.canWriteOnMacField &&
            (client.textEntryMode == nil || client.directPencilWriting) && client.liveKeyboardError.isEmpty
        guard enabled, let rect = client.textFocus.rect else {
            isHidden = true
            if isFirstResponder { resignFirstResponder() }
            if client.directPencilWriting && !client.pencilMode {
                DispatchQueue.main.async { [weak client] in client?.closeTextEntry() }
            }
            return
        }
        guard let mapped = rect.frame(in: contentRect), mapped.width >= 8, mapped.height >= 8 else { isHidden = true; return }
        frame = mapped
        if fieldToken != client.textFocus.token || epoch != client.liveKeyboardEpoch {
            if isFirstResponder && fieldToken != client.textFocus.token { resignFirstResponder() }
            fieldToken = client.textFocus.token; epoch = client.liveKeyboardEpoch; text = ""
        }
        isHidden = false
    }
    // The canvas interaction receives Pencil strokes; this proxy doesn't need
    // to win UIKit hit testing (event.allTouches can be empty during hit test).
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? { nil }
    func indirectScribbleInteraction(_ interaction: UIInteraction, requestElementsIn rect: CGRect,
                                    completion: @escaping ([String]) -> Void) {
        guard (superview as? InputVideoView)?.pencilTools.excludesScribble(rect) != true,
              !isHidden, let token = fieldToken, frame.intersects(rect) else { completion([]); return }
        completion([token])
    }
    func indirectScribbleInteraction(_ interaction: UIInteraction, frameForElement elementIdentifier: String) -> CGRect {
        elementIdentifier == fieldToken && !isHidden ? frame : .null
    }
    func indirectScribbleInteraction(_ interaction: UIInteraction, isElementFocused elementIdentifier: String) -> Bool {
        elementIdentifier == fieldToken && isFirstResponder
    }
    func indirectScribbleInteraction(_ interaction: UIInteraction, focusElementIfNeeded elementIdentifier: String,
                                    referencePoint: CGPoint, completion: @escaping ((UIResponder & UITextInput)?) -> Void) {
        guard (superview as? InputVideoView)?.pencilTools.excludesScribble(CGRect(origin: referencePoint, size: CGSize(width: 1, height: 1))) != true,
              !isHidden, elementIdentifier == fieldToken, let client, client.canWriteOnMacField else { completion(nil); return }
        client.beginDirectPencilWriting(); epoch = client.liveKeyboardEpoch
        selectedRange = NSRange(location: (text as NSString).length, length: 0)
        let focused = becomeFirstResponder()
        client.reportPencilText("Scribble focus=\(focused)")
        completion(focused ? self : nil)
    }
    func indirectScribbleInteraction(_ interaction: UIInteraction, willBeginWritingInElement elementIdentifier: String) {
        (superview as? InputVideoView)?.pencilTools.noteWritingActivity()
        client?.reportPencilText("Scribble began")
    }
    func indirectScribbleInteraction(_ interaction: UIInteraction, didFinishWritingInElement elementIdentifier: String) {
        commit(); client?.reportPencilText("Scribble finished")
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { if let key = press.key { client?.physicalKeyboardKey(Int(key.keyCode.rawValue), true, key.modifierFlags) } }
    }
    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        for press in presses { if let key = press.key { client?.physicalKeyboardKey(Int(key.keyCode.rawValue), false, key.modifierFlags) } }
    }
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
    func textViewShouldBeginEditing(_ textView: UITextView) -> Bool {
        guard let client, client.canWriteOnMacField, client.pencilMode else { return false }
        client.beginDirectPencilWriting()
        epoch = client.liveKeyboardEpoch
        return client.directPencilWriting
    }
    func textViewDidBeginEditing(_ textView: UITextView) { client?.textEditorFocused = true }
    func textViewDidEndEditing(_ textView: UITextView) { client?.textEditorFocused = false }
    func textViewDidChange(_ textView: UITextView) { commit() }
    func textViewDidChangeSelection(_ textView: UITextView) {
        guard markedTextRange == nil else { return }
        let end = (text as NSString).length
        if selectedRange != NSRange(location: end, length: 0) { selectedRange = NSRange(location: end, length: 0) }
        commit()
    }
    private func commit() {
        guard !syncing, markedTextRange == nil, let client, client.directPencilWriting,
              fieldToken == client.textFocus.token else { return }
        (superview as? InputVideoView)?.pencilTools.noteWritingActivity()
        client.reportPencilText("Scribble committed \(text.utf16.count) units")
        client.updateLiveKeyboard(text)
    }
}


/// Session-positioned glass controls appear for handwriting, dim when idle,
/// and hide later. Hover never moves them or keeps them awake.
final class PencilTextToolsBubble: UIView {
    var onKey: ((Int) -> Void)?
    private let container: UIVisualEffectView
    private var circles: [UIVisualEffectView] = []
    private let toggle = PencilToolButton(type: .system)
    private var available = false
    private var positioned = false
    private(set) var expanded = false
    private var pinnedCenter: CGPoint?
    private var preferredSide = "left"
    private var dragOrigin: CGPoint?
    private var dragWindowOrigin: CGPoint?
    private let dragHandle = PencilToolsDragHandle()
    private let grip = UIView()
    private var idle = PencilControlsIdle()
    private var idleWork: DispatchWorkItem?
    override init(frame: CGRect) {
        if #available(iOS 26.0, *) {
            let effect = UIGlassContainerEffect(); effect.spacing = 12
            container = UIVisualEffectView(effect: effect)
        } else { container = UIVisualEffectView(effect: nil) }
        super.init(frame: frame)
        isHidden = true; addSubview(container)
        dragHandle.isHidden = true
        dragHandle.isAccessibilityElement = true
        dragHandle.accessibilityLabel = "Move Pencil controls"
        dragHandle.accessibilityHint = "Drag to reposition the controls"
        grip.backgroundColor = .secondaryLabel; grip.layer.cornerRadius = 2
        grip.isUserInteractionEnabled = false
        dragHandle.addSubview(grip); container.contentView.addSubview(dragHandle)
        dragHandle.onDrag = { [weak self] point, phase in self?.dragControls(to: point, phase: phase) }
        toggle.onDrag = { [weak self] point, phase in self?.dragControls(to: point, phase: phase) }
        toggle.setImage(UIImage(systemName: "keyboard.badge.ellipsis"), for: .normal)
        toggle.accessibilityLabel = "Pencil text tools"
        toggle.addAction(UIAction { [weak self] _ in self?.setExpanded(!(self?.expanded ?? false)) }, for: .touchUpInside)
        addCircle(toggle)
        for (title, symbol, code) in [("Backspace", "delete.left",42), ("Delete forward", "delete.right",76),
                                     ("Enter", "return",40), ("Left", "arrow.left",80), ("Up", "arrow.up",82),
                                     ("Down", "arrow.down",81), ("Right", "arrow.right",79)] {
            let button = PencilToolButton(type: .system)
            button.setImage(UIImage(systemName: symbol), for: .normal)
            button.accessibilityLabel = title
            button.addAction(UIAction { [weak self] _ in
                self?.noteWritingActivity(); self?.onKey?(code)
            }, for: .touchUpInside)
            addCircle(button)
        }
    }
    required init?(coder: NSCoder) { fatalError() }
    private func addCircle(_ button: UIButton) {
        let effect: UIVisualEffect
        if #available(iOS 26.0, *) {
            let glass = UIGlassEffect(style: .regular); glass.isInteractive = true; effect = glass
        } else { effect = UIBlurEffect(style: .systemMaterial) }
        let circle = UIVisualEffectView(effect: effect)
        circle.layer.cornerRadius = 22; circle.clipsToBounds = true
        button.tintColor = .label; button.setPreferredSymbolConfiguration(.init(pointSize: 17, weight: .medium), forImageIn: .normal)
        circle.contentView.addSubview(button); container.contentView.addSubview(circle)
        circle.isHidden = !circles.isEmpty; circles.append(circle)
    }
    func updateAvailable(_ value: Bool, side: String) {
        guard dragOrigin == nil else { return }
        let side = side == "right" ? "right" : "left"
        if preferredSide != side { preferredSide = side; pinnedCenter = nil }
        available = value
        if !value { idleWork?.cancel(); idleWork = nil; isHidden = true; return }
        guard positioned else { return }
        if let parent = superview { place(in: parent.bounds) }
        updateIdleAppearance()
    }
    func noteWritingActivity() {
        guard available, let parent = superview else { return }
        idle.record(at: ProcessInfo.processInfo.systemUptime)
        if !positioned {
            positioned = true
            place(in: parent.bounds)
        }
        updateIdleAppearance()
    }
    private func updateIdleAppearance() {
        let now = ProcessInfo.processInfo.systemUptime
        let state = idle.state(at: now)
        if state != .hidden { isHidden = false }
        let target: CGFloat = state == .active ? 1 : state == .dimmed ? 0.35 : 0
        if alpha != target {
            UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.25,
                           delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
                self.alpha = target
            } completion: { [weak self] _ in
                guard let self, self.idle.state(at: ProcessInfo.processInfo.systemUptime) == .hidden else { return }
                self.isHidden = true
            }
        } else if state == .hidden { isHidden = true }
        guard available, state != .hidden, idleWork == nil, let last = idle.lastActivity else { return }
        let deadline = last + (state == .active ? PencilControlsIdle.dimAfter : PencilControlsIdle.hideAfter)
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.idleWork = nil
            if self.dragOrigin != nil { self.idle.record(at: ProcessInfo.processInfo.systemUptime) }
            self.updateIdleAppearance()
        }
        idleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, deadline - now), execute: work)
    }
    deinit { idleWork?.cancel() }
    func excludesScribble(_ rect: CGRect) -> Bool { !isHidden && frame.insetBy(dx: -10, dy: -10).contains(CGPoint(x: rect.midX, y: rect.midY)) }
    private func setExpanded(_ value: Bool) {
        noteWritingActivity()
        expanded = value; updateCircles()
        toggle.setImage(UIImage(systemName: value ? "chevron.down" : "keyboard.badge.ellipsis"), for: .normal)
        guard let parent = superview else { return }
        UIView.animate(withDuration: 0.22, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0) {
            self.place(in: parent.bounds); self.layoutIfNeeded()
        }
    }
    private func updateCircles() {
        dragHandle.isHidden = !expanded
        for (index, circle) in circles.enumerated() { circle.isHidden = index > 0 && !expanded }
    }
    private func dragControls(to windowPoint: CGPoint, phase: UITouch.Phase) {
        guard let parent = superview, let window else { return }
        switch phase {
        case .began:
            noteWritingActivity()
            layer.removeAllAnimations()
            dragOrigin = parent.convert(center, to: window)
            dragWindowOrigin = windowPoint
        case .moved:
            guard let origin = dragOrigin, let initial = dragWindowOrigin else { return }
            let target = CGPoint(x: origin.x + windowPoint.x - initial.x,
                                 y: origin.y + windowPoint.y - initial.y)
            let local = parent.convert(target, from: window)
            pinnedCenter = local
            idle.record(at: ProcessInfo.processInfo.systemUptime)
            UIView.performWithoutAnimation { place(in: parent.bounds); layoutIfNeeded() }
        case .ended, .cancelled:
            pinnedCenter = center
            dragOrigin = nil; dragWindowOrigin = nil
            noteWritingActivity()
        default: break
        }
    }
    private func place(in bounds: CGRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let size = expanded ? CGSize(width: 204, height: 132) : CGSize(width: 44, height: 44)
        let insets = superview?.safeAreaInsets ?? .zero
        let defaultX = preferredSide == "right" ? bounds.maxX - insets.right - size.width / 2 - 20
                                                : bounds.minX + insets.left + size.width / 2 + 20
        let preferred = pinnedCenter ?? CGPoint(x: defaultX,
                                                y: (bounds.minY + insets.top + bounds.maxY - insets.bottom) / 2)
        let minX = bounds.minX + insets.left + 12, minY = bounds.minY + insets.top + 12
        let maxX = max(minX, bounds.maxX - insets.right - size.width - 12)
        let maxY = max(minY, bounds.maxY - insets.bottom - size.height - 12)
        frame = CGRect(x: min(maxX, max(minX, preferred.x - size.width / 2)),
                       y: min(maxY, max(minY, preferred.y - size.height / 2)),
                       width: size.width, height: size.height)
        pinnedCenter = center
        setNeedsLayout()
    }
    override func layoutSubviews() {
        super.layoutSubviews(); container.frame = bounds
        dragHandle.frame = CGRect(x: (bounds.width - 88) / 2, y: 0, width: 88, height: 32)
        grip.frame = CGRect(x: 26, y: 13, width: 36, height: 4)
        for (index, circle) in circles.enumerated() {
            circle.frame = expanded ? CGRect(x: (index % 4) * 52 + 2, y: (index / 4) * 52 + 34, width: 44, height: 44) : CGRect(x: 0, y: 0, width: 44, height: 44)
            circle.contentView.subviews.first?.frame = circle.bounds
        }
    }
}

private final class PencilToolButton: UIButton {
    var onDrag: ((CGPoint, UITouch.Phase) -> Void)?
    private var dragStart: CGPoint?
    private var didDrag = false
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    private var pencilTap = false
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let onDrag, let touch = touches.first, let window {
            let point = touch.location(in: window)
            dragStart = point; didDrag = false; isHighlighted = true
            onDrag(point, .began); return
        }
        if touches.first?.type == .pencil { pencilTap = true; isHighlighted = true }
        else { super.touchesBegan(touches, with: event) }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let onDrag, let initial = dragStart, let touch = touches.first, let window {
            let point = touch.location(in: window)
            didDrag = didDrag || hypot(point.x - initial.x, point.y - initial.y) >= 6
            if didDrag { isHighlighted = false; onDrag(point, .moved) }
            return
        }
        if pencilTap, let touch = touches.first { isHighlighted = bounds.contains(touch.location(in: self)) }
        else { super.touchesMoved(touches, with: event) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let onDrag, dragStart != nil, let touch = touches.first, let window {
            onDrag(touch.location(in: window), .ended)
            let tapped = !didDrag && bounds.contains(touch.location(in: self))
            dragStart = nil; didDrag = false; isHighlighted = false
            if tapped { sendActions(for: .touchUpInside) }
            return
        }
        if pencilTap {
            let inside = touches.first.map { bounds.contains($0.location(in: self)) } ?? false
            pencilTap = false; isHighlighted = false
            if inside { sendActions(for: .touchUpInside) }
        } else { super.touchesEnded(touches, with: event) }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let onDrag, dragStart != nil {
            onDrag(touches.first?.location(in: window) ?? .zero, .cancelled)
        }
        dragStart = nil; didDrag = false
        pencilTap = false; isHighlighted = false; super.touchesCancelled(touches, with: event)
    }
}

/// Raw window-coordinate tracking is independent of the moving panel's frame.
private final class PencilToolsDragHandle: UIView {
    var onDrag: ((CGPoint, UITouch.Phase) -> Void)?
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first, let window { onDrag?(touch.location(in: window), .began) }
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first, let window { onDrag?(touch.location(in: window), .moved) }
    }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = touches.first, let window { onDrag?(touch.location(in: window), .ended) }
    }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        onDrag?(touches.first?.location(in: window) ?? .zero, .cancelled)
    }
}

/// Position-only observer. Never recognizes/cancels a gesture or stores strokes.
final class PencilToolsTrackingGesture: UIGestureRecognizer {
    var onPosition: ((CGPoint) -> Void)?
    var onContact: ((CGPoint) -> Void)?
    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        if let view, let touch = touches.first { onContact?(touch.location(in: view)) }
        update(touches)
    }
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { update(touches) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .cancelled }
    private func update(_ touches: Set<UITouch>) {
        guard let touch = touches.first, touch.type == .pencil, let view else { state = .failed; return }
        onPosition?(touch.location(in: view))
    }
}

/// Native UIKit keycaps in a compact Mac layout; events use the physical-key route.
struct FullMacKeyboard: UIViewRepresentable {
    @ObservedObject var client: ClientModel
    var compactBaseHeight: CGFloat? = nil
    var onFunctionPageChanged: ((Bool) -> Void)? = nil
    var onDictation: (() -> Void)? = nil
    var dictationRecording = false
    func makeUIView(context: Context) -> KeyboardDeck { KeyboardDeck(compact: true) }
    func updateUIView(_ view: KeyboardDeck, context: Context) {
        view.send = { [weak client] in client?.fullKeyboardKey($0) }
        view.modifiersChanged = { [weak client] in
            guard let client, client.portraitFullModifiers != $0 else { return }
            client.portraitFullModifiers = $0
        }
        view.onDictation = onDictation
        view.dictationAvailable = onDictation != nil && client.hostSupportsRawKeyboard && !client.textInsertionPending
        view.dictationRecording = dictationRecording
        view.compactBaseHeight = compactBaseHeight
        view.onFunctionPageChanged = onFunctionPageChanged
        view.active = client.fullMacKeyboardActive
    }
    static func dismantleUIView(_ view: KeyboardDeck, coordinator: ()) { view.releaseKeys(); view.send = nil; view.modifiersChanged = nil }
    final class KeyboardDeck: UIView {
        var send: ((FullKeyboardStroke) -> Void)?
        var onFunctionPageChanged: ((Bool) -> Void)?
        var onDictation: (() -> Void)?
        var dictationRecording = false { didSet {
            if dictationRecording != oldValue {
                caps.first { $0.spec.code == FullKeyboardLayout.screenshotCode }?.isSelected = dictationRecording
            }
        } }
        var dictationAvailable = false { didSet {
            if dictationAvailable != oldValue { updateEnabledKeys() }
        } }
        var modifiersChanged: ((UInt) -> Void)?
        var active = false { didSet {
            guard active != oldValue else { return }
            if oldValue && !active { releaseKeys() }
            updateEnabledKeys()
        } }
        private func updateEnabledKeys() {
            for key in caps {
                key.isEnabled = active
            }
        }
        /// Empty space under the iPhone keys, so the keyboard sits slightly up.
        static var compactBottomLift: CGFloat { UIDevice.current.userInterfaceIdiom == .pad ? 36 : 12 }
        private var policy = FullKeyboardState()
        private var caps = [Keycap]()
        private let compact: Bool
        private var functionPage = false
        private let functionExtension = UIView()
        var compactBaseHeight: CGFloat? {
            didSet { if oldValue != compactBaseHeight { setNeedsLayout() } }
        }
        init(compact: Bool) {
            self.compact = compact
            super.init(frame: .zero)
            isMultipleTouchEnabled = true; backgroundColor = .secondarySystemBackground
            functionExtension.clipsToBounds = true
            functionExtension.accessibilityElementsHidden = true
            addSubview(functionExtension)
            buildKeys()
        }
        private func buildKeys() {
            let baseKeys = compact ? FullKeyboardLayout.phoneKeys(functionPage: false) : FullKeyboardLayout.keys
            let extraKeys = compact ? FullKeyboardLayout.keys.filter { $0.frame.minY < 2 }.map { key in
                // Delete remains in the base keyboard; use its extra slot for backslash.
                key.code == 42 ? FullKeyboardKey(code: 49, label: "\\", frame: key.frame) : key
            } : []
            for (index, spec) in (baseKeys + extraKeys).enumerated() {
                let cap = Keycap(spec, compact: compact)
                cap.isEnabled = active
                if spec.code == 55 {
                    cap.suffix = { [weak self] text in
                        guard let self, self.active else { return }
                        for scalar in text.unicodeScalars where scalar.value >= 97 && scalar.value <= 122 {
                            let code = Int(scalar.value) - 97 + 4
                            self.send?(.init(code: code, down: true, modifiers: 0))
                            self.send?(.init(code: code, down: false, modifiers: 0))
                        }
                    }
                }
                cap.phase = { [weak self] phase in
                    guard let self else { return }
                    if self.compact && spec.code == 255 {
                        if phase == 2 && self.active {
                            self.releaseKeys()
                            self.functionPage.toggle()
                            self.caps.first { $0.spec.code == 255 }?.showsFunctionKeys = self.functionPage
                            self.functionExtension.accessibilityElementsHidden = !self.functionPage
                            self.onFunctionPageChanged?(self.functionPage)
                        }
                        return
                    }
                    if spec.code == FullKeyboardLayout.screenshotCode {
                        if phase == 2 && self.active {
                            self.releaseKeys()
                            // Shift-Command-3: the Mac saves a full-screen screenshot to its Desktop.
                            let command = UInt(1<<20), shift = UInt(1<<17)
                            self.send?(.init(code:227,down:true,modifiers:command))
                            self.send?(.init(code:225,down:true,modifiers:command|shift))
                            self.send?(.init(code:32,down:true,modifiers:command|shift))
                            self.send?(.init(code:32,down:false,modifiers:command|shift))
                            self.send?(.init(code:225,down:false,modifiers:command))
                            self.send?(.init(code:227,down:false,modifiers:0))
                        }
                        return
                    }
                    if spec.code == 256 {
                        if phase == 2 && self.active { self.releaseKeys(); self.send?(.init(code:256,down:true,modifiers:0)) }
                        return
                    }
                    if spec.code == 55 {
                        // "." is tapped, never held: press and release at once, so holding it can't make the Mac
                        // repeat it while the domain-ending picker is open.
                        guard phase == 1, self.active else { return }
                        let events = self.policy.begin(spec.code) + self.policy.end(spec.code, cancelled: false)
                        self.deliver(events)
                        return
                    }
                    let events: [FullKeyboardStroke]
                    if phase == 1 { guard self.active else { return }; events = self.policy.begin(spec.code) }
                    else { events = self.policy.end(spec.code,cancelled:phase == 3) }
                    self.deliver(events.map { stroke in
                        guard spec.shifted, stroke.code == spec.code else { return stroke }
                        return FullKeyboardStroke(code: stroke.code, down: stroke.down, modifiers: stroke.modifiers | (1 << 17))
                    })
                }
                let container = index < baseKeys.count ? self : functionExtension
                container.addSubview(cap); caps.append(cap)
            }
            setNeedsLayout()
        }
        required init?(coder: NSCoder) { fatalError() }
        /// Keys are inset for looks; a touch in the gap between caps still belongs to the nearest one.
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            guard hit === self, active, bounds.contains(point) else { return hit }
            var best: (Keycap, CGFloat)?
            for cap in caps where cap.isEnabled && !cap.isHidden && cap.superview === self {
                let frame = cap.frame
                let dx = max(frame.minX - point.x, 0, point.x - frame.maxX)
                let dy = max(frame.minY - point.y, 0, point.y - frame.maxY)
                let distance = hypot(dx, dy)
                if distance <= 10, distance < (best?.1 ?? .infinity) { best = (cap, distance) }
            }
            return best?.0 ?? hit
        }
        func releaseKeys() { deliver(policy.cancel()); modifiersChanged?(0) }
        private func deliver(_ events: [FullKeyboardStroke]) {
            for event in events { send?(event) }
            modifiersChanged?(active ? policy.modifiers : 0)
            for cap in caps {
                if cap.spec.code == FullKeyboardLayout.screenshotCode { continue }
                cap.isSelected = cap.showsFunctionKeys || (cap.spec.code == 57 || FullKeyboardState.modifierBits[cap.spec.code] != nil) && policy.selected(cap.spec.code)
                cap.setPreviewModifiers(policy.modifiers)
            }
        }
        override func safeAreaInsetsDidChange() { super.safeAreaInsetsDidChange(); setNeedsLayout() }
        override func layoutSubviews() {
            super.layoutSubviews()
            var area = bounds.insetBy(dx: compact ? 5 : 8, dy: compact ? 3 : 8)
            if compact {
                let lift = Self.compactBottomLift
                let baseHeight = compactBaseHeight ?? (bounds.height - lift)
                area.origin.y = bounds.maxY - lift - baseHeight + 3
                area.size.height = max(1, baseHeight - 9)
                functionExtension.frame = CGRect(x: 0, y: 0, width: bounds.width,
                                                 height: max(0, bounds.height - lift - baseHeight))
            } else {
                area.size.height = max(1, area.height - max(safeAreaInsets.bottom, window?.safeAreaInsets.bottom ?? 0))
            }
            let unitX = area.width / 14.5
            let unitY = area.height / (compact ? 4 : 6)
            CATransaction.begin(); CATransaction.setDisableActions(true)
            for cap in caps {
                let rect = cap.spec.frame
                let originY = cap.superview === functionExtension ? functionExtension.bounds.maxY - 2 * unitY : area.minY
                cap.frame = CGRect(x: area.minX + rect.minX * unitX + 3,
                    y: originY + rect.minY * unitY + 3,
                    width: max(1, rect.width * unitX - 6), height: max(1, rect.height * unitY - 6)).integral
            }
            CATransaction.commit()
        }
    }
    /// The domain endings shown while "." is held: keyboard-material capsule, current pick in a lighter rounded rect.
    final class SuffixPopup: UIView {
        let items: [String]
        private let blur = UIVisualEffectView(effect: UIBlurEffect(style: .systemThinMaterial))
        private let highlight = UIView()
        private var labels = [UILabel]()
        init(items: [String]) {
            self.items = items
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            layer.shadowColor = UIColor.black.cgColor; layer.shadowOpacity = 0.25; layer.shadowRadius = 8; layer.shadowOffset = CGSize(width: 0, height: 3)
            blur.clipsToBounds = true; addSubview(blur)
            highlight.backgroundColor = UIColor.label.withAlphaComponent(0.14); highlight.layer.cornerRadius = 9
            blur.contentView.addSubview(highlight)
            for item in items {
                let label = UILabel(); label.text = item; label.textAlignment = .center
                label.font = .systemFont(ofSize: 17); label.textColor = .label; label.adjustsFontSizeToFitWidth = true
                blur.contentView.addSubview(label); labels.append(label)
            }
        }
        required init?(coder: NSCoder) { fatalError() }
        private var current = 0
        func index(atX x: CGFloat) -> Int { min(items.count - 1, max(0, Int(x / max(1, bounds.width / CGFloat(items.count))))) }
        func select(_ index: Int) { current = index; UIView.animate(withDuration: 0.08) { self.layoutHighlight() } }
        private func layoutHighlight() {
            let width = bounds.width / CGFloat(items.count)
            highlight.frame = CGRect(x: width * CGFloat(current) + 3, y: 4, width: width - 6, height: bounds.height - 8)
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            blur.frame = bounds; blur.layer.cornerRadius = min(bounds.height / 2, 20)
            let width = bounds.width / CGFloat(items.count)
            for (i, label) in labels.enumerated() { label.frame = CGRect(x: width * CGFloat(i), y: 0, width: width, height: bounds.height) }
            layoutHighlight()
        }
    }
    final class Keycap: UIControl {
        let spec: FullKeyboardKey
        var showsFunctionKeys = false {
            didSet {
                isSelected = showsFunctionKeys
                accessibilityLabel = showsFunctionKeys ? "Hide number and function rows" : "Show number and function rows"
            }
        }
        private let compact: Bool
        var phase: ((Int) -> Void)?
        private let face = UIView()
        private let title = UILabel()
        private let alternate = UILabel()
        /// What this key types with Shift held (symbols only); letters just change case.
        private var shiftedLegend: String?
        private let returnSymbol = UIImageView(image: UIImage(systemName:"return")?.withRenderingMode(.alwaysTemplate))
        private let preview = UILabel()
        private let stem = UIView()
        private var beganAt = 0.0
        /// Press and hold "." for domain endings, like the iOS keyboard. The "." is already typed, so only the rest is sent.
        var suffix: ((String) -> Void)?
        private var holdWork: DispatchWorkItem?
        private var popup: SuffixPopup?
        private var suffixIndex = 2
        private var previewable: Bool { (4...39).contains(spec.code) || (45...56).contains(spec.code) }
        override var isEnabled: Bool { didSet { colors() } }
        override var isHighlighted: Bool { didSet { colors(); pop(isHighlighted) } }
        override var isSelected: Bool { didSet { colors() } }
        init(_ spec: FullKeyboardKey, compact: Bool) {
            self.spec = spec
            self.compact = compact
            super.init(frame:.zero)
            backgroundColor = .clear
            face.isUserInteractionEnabled = false
            face.layer.cornerRadius = 5; face.layer.shadowOpacity = 0.18; face.layer.shadowRadius = 0
            face.layer.shadowOffset = CGSize(width:0,height:1)
            title.text = spec.label; title.textAlignment = .center
            title.isUserInteractionEnabled = false; alternate.isUserInteractionEnabled = false
            alternate.textAlignment = .center
            let secondary = ["`":"~","1":"!","2":"@","3":"#","4":"$","5":"%","6":"^","7":"&","8":"*","9":"(","0":")","−":"_","=":"+","[":"{","]":"}","\\":"|",";":":","'":"\"",",":"<",".":">","/":"?"]
            shiftedLegend = secondary[spec.label]
            addSubview(face); face.addSubview(title); face.addSubview(alternate)
            returnSymbol.contentMode = .center; returnSymbol.isUserInteractionEnabled = false
            returnSymbol.preferredSymbolConfiguration = .init(pointSize:20,weight:.regular)
            if spec.code == 256 { returnSymbol.image = UIImage(systemName:"lock.fill")?.withRenderingMode(.alwaysTemplate) }
            if spec.code == FullKeyboardLayout.screenshotCode {
                returnSymbol.image = UIImage(systemName: "camera.viewfinder")?.withRenderingMode(.alwaysTemplate)
            }
            // The phone's Delete key is too narrow for its name.
            if compact && spec.code == 42 {
                returnSymbol.image = UIImage(systemName: "delete.left")?.withRenderingMode(.alwaysTemplate)
            }
            let usesSymbol = spec.code == 40 || spec.code == 256 || spec.code == FullKeyboardLayout.screenshotCode || (compact && spec.code == 42)
            returnSymbol.isHidden = !usesSymbol
            title.isHidden = usesSymbol
            face.addSubview(returnSymbol)
            preview.textAlignment = .center; preview.font = .systemFont(ofSize:30,weight:.regular)
            preview.layer.cornerRadius = 10; preview.layer.shadowRadius = 5; preview.layer.shadowOpacity = 0.22
            preview.layer.shadowOffset = CGSize(width:0,height:2)
            preview.isHidden = true; preview.alpha = 0; preview.isUserInteractionEnabled = false
            stem.isHidden = true; stem.alpha = 0; stem.isUserInteractionEnabled = false
            addSubview(stem); addSubview(preview)
            isAccessibilityElement = true; accessibilityTraits = .keyboardKey
            let names = [41:"Escape",42:"Delete",43:"Tab",44:"Space",40:"Return",57:"Caps Lock",76:"Delete forward",256:"Lock Mac",257:"Screenshot",224:"Control",225:"Shift",229:"Shift",226:"Option",230:"Option",227:"Command",231:"Command",255:"Function",79:"Right arrow",80:"Left arrow",81:"Down arrow",82:"Up arrow"]
            accessibilityLabel = compact && spec.code == 255
                ? "Show number and function rows"
                : names[spec.code] ?? spec.label
            if FullKeyboardState.modifierBits[spec.code] != nil && !(compact && spec.code == 255) { accessibilityHint = "Tap to latch for the next key, or hold while pressing another key" }
            setPreviewModifiers(0); colors()
        }
        required init?(coder: NSCoder) { fatalError() }
        func setPreviewModifiers(_ flags: UInt) {
            let shift = flags & (1<<17) != 0, caps = flags & (1<<16) != 0
            let legend: String
            if (4...29).contains(spec.code) { legend = shift != caps ? spec.label : spec.label.lowercased() }
            else { legend = shift && !spec.shifted ? shiftedLegend ?? spec.label : spec.label }
            // The key face always shows what the next press will type.
            if !title.isHidden, title.text != legend { title.text = legend }
            // Keep the just-typed legend steady while its preview fades away.
            guard isHighlighted || preview.isHidden else { return }
            preview.text = legend
        }
        private func colors() {
            face.backgroundColor = isSelected ? .systemBlue : isHighlighted ? .tertiarySystemFill : .tertiarySystemBackground
            title.textColor = isSelected ? .white : .label
            returnSymbol.tintColor = isEnabled ? title.textColor : .tertiaryLabel
            alternate.textColor = isSelected ? .white : .secondaryLabel
            preview.backgroundColor = .secondarySystemBackground; stem.backgroundColor = .secondarySystemBackground
            preview.textColor = .label; face.layer.shadowColor = UIColor.black.cgColor
            preview.layer.shadowColor = UIColor.black.cgColor
            accessibilityValue = isSelected ? "On" : nil
        }
        private func pop(_ down: Bool) {
            if compact {
                guard previewable else { return }
                layer.zPosition = down ? 20 : 0
                preview.isHidden = !down
                preview.alpha = down ? 1 : 0
                return
            }
            let target = down ? CGAffineTransform(translationX:0,y:-2).scaledBy(x:1.035,y:1.035) : .identity
            UIView.animate(withDuration:down ? 0.09 : 0.23, delay:0, usingSpringWithDamping:0.68,
                initialSpringVelocity:0.3, options:[.beginFromCurrentState,.allowUserInteraction]) { self.face.transform = target }
            guard previewable else { return }
            if down { preview.isHidden = false; stem.isHidden = false; layer.zPosition = 20 }
            UIView.animate(withDuration:down ? 0.07 : 0.12, delay:0, options:[.beginFromCurrentState,.allowUserInteraction]) {
                self.preview.alpha = down ? 1 : 0; self.stem.alpha = down ? 1 : 0
            } completion: { [weak self] _ in
                guard let self, !self.isHighlighted else { return }
                self.preview.isHidden = true; self.stem.isHidden = true; self.layer.zPosition = 0
            }
        }
        override func layoutSubviews() {
            super.layoutSubviews()
            // Keep the actual touch target fixed while its inner key face lifts.
            face.bounds = bounds; face.center = CGPoint(x:bounds.midX,y:bounds.midY)
            let base: CGFloat = compact
                ? (spec.label.count > 1 ? 14 : 19)
                : (spec.frame.minY == 0 || spec.code == 255 || spec.code == 42 ? 13 : 19)
            title.font = .systemFont(ofSize:min(base,max(9,bounds.height * (alternate.text == nil ? 0.65 : 0.35))))
            alternate.font = .systemFont(ofSize:min(12,max(8,bounds.height * 0.25)))
            if alternate.text == nil { title.frame = bounds; alternate.frame = .zero }
            else {
                alternate.frame = CGRect(x:0,y:2,width:bounds.width,height:bounds.height * 0.42)
                title.frame = CGRect(x:0,y:bounds.height * 0.42,width:bounds.width,height:bounds.height * 0.52)
            }
            returnSymbol.frame = bounds
            let height = compact ? 42 : min(64,max(44,bounds.height+8))
            let width = compact ? max(38, min(68, bounds.width + 4)) : max(60,bounds.width+14)
            preview.frame = CGRect(x:bounds.midX-width/2,y:(compact ? -5 : 3)-height,width:width,height:height)
            stem.frame = CGRect(x:bounds.midX-10,y:-3,width:20,height:10)
        }
        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            beganAt = ProcessInfo.processInfo.systemUptime
            UISelectionFeedbackGenerator().selectionChanged()
            isHighlighted = true; phase?(1)
            if spec.code == 55, suffix != nil {
                let work = DispatchWorkItem { [weak self] in self?.showSuffixes() }
                holdWork = work
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            }
            return true
        }
        private func showSuffixes() {
            guard popup == nil, isTracking, let host = superview else { return }
            let view = SuffixPopup(items: [".us", ".edu", ".com", ".net", ".org"])
            let width = min(host.bounds.width - 16, 5 * 62), height: CGFloat = 46
            let x = min(max(8, frame.midX - width / 2), host.bounds.width - 8 - width)
            view.frame = CGRect(x: x, y: frame.minY - height - 10, width: width, height: height)
            host.addSubview(view); host.bringSubviewToFront(view)
            popup = view; suffixIndex = 2; view.select(2)
            preview.alpha = 0; preview.isHidden = true
            UISelectionFeedbackGenerator().selectionChanged()
        }
        private func hideSuffixes() {
            holdWork?.cancel(); holdWork = nil
            guard let view = popup else { return }
            popup = nil
            UIView.animate(withDuration: 0.12, animations: { view.alpha = 0 }) { _ in view.removeFromSuperview() }
        }
        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            if let popup, let host = superview {
                let point = touch.location(in: host)
                // Over the popup or its row: pick by position. Elsewhere the last pick stays (".com" at first).
                if popup.frame.insetBy(dx: 0, dy: -12).contains(point) {
                    let index = popup.index(atX: point.x - popup.frame.minX)
                    if index != suffixIndex { suffixIndex = index; popup.select(index); UISelectionFeedbackGenerator().selectionChanged() }
                }
                return true
            }
            isHighlighted = bounds.contains(touch.location(in:self)); return true
        }
        override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
            if let popup {
                let choice = popup.items[suffixIndex]
                hideSuffixes(); isHighlighted = false; phase?(2)
                suffix?(String(choice.dropFirst()))
                return
            }
            holdWork?.cancel(); holdWork = nil
            // Fingers drift a little on release; a few points off the cap is still a tap.
            let releasedInside = touch.map { bounds.insetBy(dx: -12, dy: -12).contains($0.location(in: self)) } ?? false
            isHighlighted = false
            phase?(releasedInside && ProcessInfo.processInfo.systemUptime - beganAt <= 0.45 ? 2 : 3)
        }
        override func cancelTracking(with event: UIEvent?) { hideSuffixes(); isHighlighted = false; phase?(3) }
        override func accessibilityActivate() -> Bool { guard isEnabled else { return false }; phase?(1); phase?(2); return true }
    }
}
