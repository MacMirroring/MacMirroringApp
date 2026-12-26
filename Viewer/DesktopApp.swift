import SwiftUI
import PhotosUI
import Vision

@main struct DesktopApp: App {
    private let updater = ViewerUpdater()
    var body: some Scene {
        Window("Mac Mirroring", id: "viewer") {
            DesktopHome(updater: updater).frame(minWidth: 560, minHeight: 400)
                .task { updater.start() }
        }.defaultSize(width: 1040, height: 720)
            .commands {
                CommandGroup(after: .appInfo) { Button("Check for Updates…") { updater.check() } }
            }
    }
}

struct DesktopHome: View {
    let updater: ViewerUpdater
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
    @AppStorage("UnlockHintShown") private var hintsShown = 0
    @AppStorage("UnlockHintNever") private var hintNever = false
    @State private var hinting = false
    @State private var offerNever = false

    var body: some View {
        Group {
            if session.connected {
                DesktopSurface(session: session)
                    .overlay(alignment: .topTrailing) { if controls { toolbar.padding() } }
                    .overlay { if session.locked && hinting { UnlockHint() } }
                    .overlay(alignment: .top) {
                        if offerNever {
                            Button("Don't show the unlock message again") { hintNever = true; offerNever = false }
                                .buttonStyle(.bordered).controlSize(.large)
                                .background(.regularMaterial, in: Capsule()).padding(.top)
                                .task {
                                    do { try await Task.sleep(for: .seconds(8)) } catch { return }
                                    offerNever = false
                                }
                        }
                    }
                    .overlay(alignment: .bottomLeading) {
                        if !session.received.isEmpty && !session.locked { ReceivedTray(session: session) }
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
        .background(WindowChrome(home: !session.connected))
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
        .onChange(of: session.locked) { _, locked in
            if locked {
                offerNever = false
                hinting = !hintNever && hintsShown < 3
                if hinting { hintsShown += 1 }
            } else {
                // The pointer is free only now, so this is when the choice can be clicked.
                offerNever = hinting && !hintNever
                hinting = false
            }
        }
        .onChange(of: session.connected) { _, connected in
            updater.inSession = connected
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
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Your Macs").font(.system(size: 40, weight: .bold)).tracking(-0.8)
                            .accessibilityAddTraits(.isHeader)
                        Text("Choose a Mac to connect.").font(.system(size: 17)).foregroundStyle(.white.opacity(0.72))
                    }
                    Spacer()
                    Button { addMac() } label: { circle("plus") }
                        .buttonStyle(.plain).disabled(session.device != nil)
                        .help("Add Mac").accessibilityLabel("Add Mac")
                }
                if homeDevices.isEmpty {
                    ContentUnavailableView {
                        Label("Your Mac, on this Mac", systemImage: "macstudio")
                    } description: {
                        Text("Add your Mac to get started. Your connection is saved for next time.")
                    } actions: {
                        Button("Add Mac", systemImage: "plus") { addMac() }
                            .buttonStyle(.borderedProminent).controlSize(.large)
                    }.frame(minHeight: 320)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280, maximum: 380), spacing: 28)], alignment: .leading, spacing: 28) {
                        ForEach(homeDevices) { mac in card(mac) }
                    }.padding(.top, 36)
                }
                if session.device == nil && !["Ready", "Disconnected"].contains(session.status) {
                    Label(session.status, systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.white.opacity(0.62)).textSelection(.enabled)
                        .padding(.top, 28)
                }
            }
            .padding(.horizontal, 40).padding(.top, 12).padding(.bottom, 40)
            .frame(maxWidth: 1240, alignment: .leading).frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !homeDevices.isEmpty {
                Text("Click + to pair another Mac.")
                    .font(.system(size: 13)).foregroundStyle(.white.opacity(0.62))
                    .frame(maxWidth: .infinity).padding(.vertical, 14).background(Color.black)
            }
        }
        .background(Color.black.ignoresSafeArea())
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    /// Includes a Mac that is still pairing, so it has a card to show progress on.
    private var homeDevices: [DesktopDevice] {
        guard let pending = session.device, !session.devices.contains(where: { $0.id == pending.id }) else { return session.devices }
        return session.devices + [pending]
    }

    private func addMac() { address = ""; code = ""; qrError = ""; scanCamera = false; add = true }

    private func circle(_ symbol: String) -> some View {
        Image(systemName: symbol).font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
            .frame(width: 40, height: 40)
            .background(.white.opacity(0.12), in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.22), lineWidth: 1))
            .contentShape(Circle())
    }

    private func card(_ mac: DesktopDevice) -> some View {
        let availability = session.availability[mac.id] ?? .checking
        let name = mac.name == mac.address ? "Mac" : mac.name
        let connecting = session.device?.id == mac.id
        return VStack(alignment: .leading, spacing: 18) {
            Button { session.connect(mac) } label: {
                VStack(alignment: .leading, spacing: 18) {
                    HomeMacPreview(availability: availability)
                    HStack(spacing: 14) {
                        Image(systemName: HomeMacPreview.symbol(for: name))
                            .font(.system(size: 26)).foregroundStyle(.white.opacity(0.84))
                            .frame(width: 40, height: 30).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(name).font(.system(size: 20, weight: .semibold)).lineLimit(1)
                            HStack(spacing: 8) {
                                Circle().fill(HomeMacPreview.dotColor(availability)).frame(width: 9, height: 9)
                                Text(HomeMacPreview.statusLine(availability, address: mac.address))
                                    .lineLimit(1).minimumScaleFactor(0.8)
                            }.font(.system(size: 14)).foregroundStyle(.white.opacity(0.72))
                        }
                    }.padding(.leading, 8).padding(.trailing, 52)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).disabled(session.device != nil)
            .accessibilityLabel("Connect to \(name)")
            .contextMenu { if !connecting { macOptions(mac) } }
            if connecting {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(session.status)
                    Spacer()
                    Button("Cancel") { session.disconnect() }
                }.font(.system(size: 13)).foregroundStyle(.white.opacity(0.62)).padding(.horizontal, 8)
            }
        }
        .padding(.horizontal, 14).padding(.top, 14).padding(.bottom, 20)
        .overlay(alignment: .bottomTrailing) {
            if !connecting {
                Menu { macOptions(mac) } label: { circle("ellipsis") }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .accessibilityLabel("Options for \(name)")
                    .padding(.bottom, 22).padding(.trailing, 20)
            }
        }
        .modifier(HomeGlassCard(online: availability != .unreachable && availability != .pairingRequired))
    }

    @ViewBuilder private func macOptions(_ mac: DesktopDevice) -> some View {
        Button("Restart Helper", systemImage: "arrow.clockwise") { restarting = mac }
        Divider()
        Button("Rename", systemImage: "pencil") { name = mac.name; rename = mac }
        Button("Forget Mac", systemImage: "trash", role: .destructive) { session.forget(mac) }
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

/// Centered for a few seconds after locking, then a small reminder at the top.
struct UnlockHint: View {
    @State private var prominent = true
    var body: some View {
        VStack {
            if prominent { Spacer() }
            VStack(spacing: 10) {
                if prominent {
                    Label("Pointer locked", systemImage: "lock.fill").font(.title3.bold())
                }
                HStack(spacing: 6) {
                    Text("Double-press")
                    key; key
                    Text("to unlock")
                }.font(prominent ? .title2 : .callout)
            }
            .padding(.horizontal, prominent ? 28 : 12)
            .padding(.vertical, prominent ? 20 : 7)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: prominent ? 18 : 14))
            .padding(.top)
            Spacer()
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Pointer locked. Press Escape twice to unlock.")
        .task {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            withAnimation { prominent = false }
        }
    }
    private var key: some View {
        Text("esc").font((prominent ? Font.body : Font.caption).weight(.semibold).monospaced())
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(.background, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary))
    }
}

/// Lets the black home screen run under the title bar, and puts the bar back for a session.
private struct WindowChrome: NSViewRepresentable {
    var home: Bool
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = home
            window.titleVisibility = home ? .hidden : .visible
            window.backgroundColor = home ? .black : .windowBackgroundColor
            window.appearance = home ? NSAppearance(named: .darkAqua) : nil
        }
    }
}

/// Files the remote Mac sent, ready to drag into any app.
private struct ReceivedTray: View {
    @ObservedObject var session: DesktopSession
    var body: some View {
        HStack(spacing: 14) {
            ForEach(session.received, id: \.self) { url in
                VStack(spacing: 4) {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: url.path)).resizable().frame(width: 48, height: 48)
                    Text(url.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle).frame(width: 90)
                }
                .onDrag { NSItemProvider(contentsOf: url) ?? NSItemProvider() }
                .onTapGesture(count: 2) { NSWorkspace.shared.open(url) }
                .help("Drag into any app, or double-click to open")
                .contextMenu { Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) } }
            }
            Button { session.received = [] } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).accessibilityLabel("Clear received files")
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
        .padding()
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
