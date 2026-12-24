import SwiftUI
import PhotosUI
import Vision

@main struct DesktopApp: App {
    var body: some Scene {
        Window("Mac Mirroring", id: "viewer") {
            DesktopHome().frame(minWidth: 560, minHeight: 400)
        }.defaultSize(width: 1040, height: 720)
    }
}

struct DesktopHome: View {
    @StateObject private var session = DesktopSession()
    @State private var add = false
    @State private var scanCamera = false
    @State private var address = ""
    @State private var code = ""
    @State private var port: UInt16 = 49734
    @State private var rename: DesktopDevice?
    @State private var restarting: DesktopDevice?
    @State private var name = ""
    @State private var controls = true
    @State private var inspector = false
    @State private var dropBox = false
    @State private var textPanel = false
    @StateObject private var dictation = DesktopDictation()
    @State private var draft = ""
    @State private var textTarget: String?
    @State private var qrError = ""

    var body: some View {
        Group {
            if session.connected {
                DesktopSurface(session: session)
                    .overlay(alignment: .topTrailing) { if controls { toolbar.padding() } }
                    .overlay(alignment: .top) {
                        if session.locked {
                            Label("Press Esc twice to unlock pointer", systemImage: "lock.fill")
                                .font(.callout)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(.regularMaterial, in: Capsule())
                                .padding(.top)
                                .allowsHitTesting(false)
                        }
                    }
                    .overlay(alignment: .bottomTrailing) {
                        if !session.notice.isEmpty {
                            Text(session.notice).padding(10).background(.regularMaterial, in: Capsule()).padding()
                                .onTapGesture { session.notice = "" }
                                .task(id: session.notice) {
                                    do { try await Task.sleep(for: .seconds(5)) } catch { return }
                                    session.notice = ""
                                }
                        }
                    }
            } else { home }
        }
        .task { await session.poll() }
        .onDisappear { session.disconnect() }
        .onReceive(NotificationCenter.default.publisher(for: .desktopControls)) { _ in controls.toggle() }
        .sheet(isPresented: $add) { pairing }
        .sheet(isPresented: $inspector) { stats }
        .sheet(isPresented: $dropBox) { DesktopDropBox(session: session, upload: session.upload) }
        .sheet(isPresented: $textPanel, onDismiss: { dictation.cancel() }) {
            VStack(alignment: .leading) {
                Text("Send Text").font(.headline)
                TextEditor(text: $draft).frame(minHeight: 110)
                HStack {
                    Button(dictation.recording ? "Stop Recording" : "Voice", systemImage: "mic") {
                        if dictation.recording { dictation.stop() }
                        else { Task { await dictation.begin(client: session) } }
                    }.disabled(dictation.finalizing)
                    Text(dictation.status).foregroundStyle(.secondary)
                }
                .onChange(of: dictation.draft) { _, text in draft = text }
                HStack {
                    Button("Close") { textPanel = false }
                    Spacer()
                    Button("Insert") { if let textTarget { session.insert(draft, target: textTarget) }; textPanel = false }
                        .disabled(draft.isEmpty || session.textFocus?.editable != true || session.textFocus?.token != textTarget || dictation.recording || dictation.finalizing)
                }
            }.padding(20).frame(width: 420)
        }
        .onChange(of: session.connected) { _, connected in
            if connected { controls = true }
            else { inspector = false; dropBox = false; textPanel = false }
        }
        .alert("Switch to this Mac?", isPresented: Binding(get: { session.takeover != nil }, set: { _ in })) {
            Button("Cancel", role: .cancel) { session.disconnect() }
            Button("End Other Session") { session.confirmTakeover() }
        } message: { Text("Another device is connected. Continuing ends its session.") }
        .alert("Rename Mac", isPresented: Binding(get: { rename != nil }, set: { if !$0 { rename = nil } })) {
            TextField("Name", text: $name)
            Button("Save") { if let rename { session.rename(rename, to: name) }; rename = nil }
            Button("Cancel", role: .cancel) { rename = nil }
        }
        .alert("Restart Helper?", isPresented: Binding(get: { restarting != nil }, set: { if !$0 { restarting = nil } })) {
            Button("Restart", role: .destructive) { if let restarting { Task { await session.restart(restarting) } }; restarting = nil }
            Button("Cancel", role: .cancel) { restarting = nil }
        } message: { Text("This ends any active remote session on that Mac.") }
    }

    private var home: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack {
                    Text("Mac Mirroring").font(.largeTitle.bold())
                    Spacer()
                    Button("Add Mac", systemImage: "plus") {
                        address = ""; code = ""; qrError = ""; scanCamera = false; add = true
                    }.buttonStyle(.borderedProminent)
                }
                if session.devices.isEmpty {
                    ContentUnavailableView("Add your Mac", systemImage: "desktopcomputer",
                                           description: Text("Scan its pairing QR code or enter its address and pairing code."))
                } else {
                    Text("Saved Macs").font(.headline)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 215), spacing: 14)], spacing: 14) {
                        ForEach(session.devices) { mac in card(mac) }
                    }
                }
                HStack {
                    Text(session.status).foregroundStyle(.secondary)
                    if session.device != nil { Button("Cancel") { session.disconnect() } }
                }
            }.padding(28)
        }
    }

    private func card(_ mac: DesktopDevice) -> some View {
        HStack(spacing: 10) {
            Button {
                session.connect(mac)
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Image(systemName: "macstudio").font(.largeTitle)
                    Text(mac.name).font(.headline).lineLimit(1)
                    HStack(spacing: 5) {
                        let isOnline = session.online[mac.id]
                        Circle().fill(isOnline == true ? Color.green : isOnline == false ? .red : .gray).frame(width: 7, height: 7)
                        Text(session.device?.id == mac.id ? "Connecting…" : isOnline == true ? "Online" : isOnline == false ? "Unreachable" : "Checking…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).disabled(session.device != nil)
            Menu {
                Button("Rename") { name = mac.name; rename = mac }
                Button("Restart Helper") { restarting = mac }
                Button("Forget Mac", role: .destructive) { session.forget(mac) }
            } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize()
        }.padding(14).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var pairing: some View {
        Form {
            TextField("Mac address", text: $address)
            SecureField("Pairing code", text: $code)
            Picker("Host port", selection: $port) {
                Text("Current (49734)").tag(UInt16(49734))
                Text("Legacy (49732)").tag(UInt16(49732))
            }
            Button(scanCamera ? "Close Camera" : "Scan Pairing QR Code…") { scanCamera.toggle() }
            if scanCamera {
                DesktopQRScanner { pair in
                    address = pair.address; code = pair.code; qrError = ""; scanCamera = false
                }
            }
            Button("Read Pairing QR from Image…") { readQR() }
            if !qrError.isEmpty { Text(qrError).foregroundStyle(.secondary) }
            HStack {
                Button("Cancel") { add = false }
                Spacer()
                Button("Pair and Connect") {
                    let host = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    session.connect(DesktopDevice(address: host, port: port, name: host),
                                    code: code.filter { !$0.isWhitespace }.lowercased())
                    add = false
                }.buttonStyle(.borderedProminent).disabled(address.isEmpty || code.isEmpty)
            }
        }.padding(24).frame(width: 420)
    }

    private func readQR() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        do {
            try VNImageRequestHandler(url: url).perform([request])
            let pairs = (request.results ?? []).compactMap { $0.payloadStringValue.flatMap { MacPairingQR(scanned: $0) } }
            guard pairs.count == 1, let pair = pairs.first else { qrError = "Select an image with one Mac Mirroring pairing code."; return }
            address = pair.address; code = pair.code; qrError = ""
        } catch { qrError = "Could not read this image." }
    }

    private var toolbar: some View {
        HStack {
            Button { session.canvas?.toggleCapture() } label: {
                Image(systemName: session.locked ? "lock.fill" : "lock.open")
            }.help(session.locked ? "Release Pointer (press Esc twice)" : "Capture Pointer")
            Menu {
                Button("Drop Box…") { dropBox = true }.disabled(!session.files && !session.canUpload)
                Menu("Clipboard") {
                    Toggle("Share remote clipboard automatically", isOn: $session.shareClipboard)
                    Button("Copy from Mac") { session.send(11) }
                    Button("Send local clipboard to Mac") { session.sendClipboard() }
                }.disabled(!session.clipboard)
                Button("Send Text…") { draft = ""; textTarget = session.textFocus?.token; textPanel = true }.disabled(session.textFocus?.editable != true)
                Menu("Scrolling") {
                    Toggle("Reverse mouse scrolling", isOn: $session.reverseMouse)
                    Toggle("Reverse trackpad scrolling", isOn: $session.reverseTrackpad)
                    Toggle("Three-finger trackpad swipes", isOn: $session.threeFingerSwipes)
                }
                Menu("Video") {
                    Picker("Profile", selection: $session.optimized) {
                        Text("Standard").tag(false); Text("Optimized").tag(true)
                    }
                    Toggle("Black out remote monitor on next connection", isOn: $session.privacy)
                    Toggle("Pinch zoom inside Mac app", isOn: $session.zoomInsideApp)
                    Button("Reset Desktop Zoom") { session.canvas?.resetViewport() }
                }
                Menu("Audio") {
                    Toggle("Mute playback", isOn: $session.mute)
                    Button("Test local playback") { session.localAudioTest() }
                    Button("Test remote audio") { session.send(42) }
                }
                Menu("Remote Desktop") {
                    Button("Focus Dock") { session.desktopShortcut(60, modifier: 224, flags: 1 << 18) }
                    Button("Mission Control") { session.trackpadSwipe(.up) }
                    Button("Show Desktop") { session.trackpadSwipe(.down) }
                    Button("Previous Space") { session.trackpadSwipe(.right) }
                    Button("Next Space") { session.trackpadSwipe(.left) }
                    Button("Screenshot Window at Pointer") { session.canvas?.screenshotWindow() }
                }
                Button("Connection Details…") { inspector = true }
                Button("Hide Controls (Command–Shift–M)") { controls = false }
                Divider()
                Button("Disconnect", role: .destructive) { session.disconnect() }
            } label: { Image(systemName: "ellipsis.circle") }.fixedSize()
        }.padding(8).background(.regularMaterial, in: Capsule())
    }

    private var stats: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connection Details").font(.title2.bold())
            if let latency = session.latency { Text("Round trip \(latency, specifier: "%.1f") ms") }
            if let size = session.requestedWorkspace {
                Text("MacBook workspace requested: \(size.width) × \(size.height) points")
            }
            if let info = session.details {
                Text("Remote workspace: \(info.logicalWidth) × \(info.logicalHeight) points")
            }
            Text(session.path).foregroundStyle(.secondary)
            Text(session.throughput).monospacedDigit()
            ScrollView {
                ForEach(diagnosticLines, id: \.self) { line in Text(line).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled) }
            }.frame(minHeight: 220)
            Button("Done") { inspector = false }
        }.padding(24).frame(width: 520)
    }

    private var diagnosticLines: [String] {
        func lines<T: Encodable>(_ value: T?) -> [String] {
            guard let value, let data = try? JSONEncoder().encode(value),
                  let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return [] }
            return fields.keys.sorted().map { "\($0)  \(fields[$0] ?? "")" }
        }
        return lines(session.details) + lines(session.performance) + lines(session.localPerformance) + lines(session.audioCapture) + lines(session.playback)
    }
}

struct DesktopDropBox: View {
    let session: DesktopSession
    @ObservedObject var upload: MacFileUpload
    @State private var photos: [PhotosPickerItem] = []
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Drop Box").font(.title2.bold())
            if session.files {
                Button("Show Drop Box on Remote Mac") { session.send(20); dismiss() }
                Button("Open Received Files") {
                    try? FileManager.default.createDirectory(at: session.incoming, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(session.incoming)
                }
            }
            if session.canUpload {
                Button("Choose Files…") {
                    let panel = NSOpenPanel(); panel.allowsMultipleSelection = true
                    if panel.runModal() == .OK { upload.sendFiles(panel.urls) }
                }.disabled(upload.busy || upload.preparing)
                PhotosPicker(selection: $photos, matching: .images) { Text("Choose Photos…") }
                    .disabled(upload.busy || upload.preparing)
                    .onChange(of: photos) { _, items in
                        if !items.isEmpty { upload.sendPhotos(items); photos = [] }
                    }
                Text(upload.message).foregroundStyle(.secondary)
                if upload.busy || upload.preparing {
                    ProgressView(value: upload.progress)
                    Button("Cancel Transfer", role: .destructive) { upload.cancel() }
                }
            }
            Button("Done") { dismiss() }
        }.padding(24).frame(width: 360)
    }
}
