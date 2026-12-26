import AppKit
import Network
import IOKit.ps
import SwiftUI

struct DesktopDevice: Codable, Identifiable {
    var address: String
    var port: UInt16
    var name: String
    var renamed = false
    var id: String { "\(address):\(port)" }
}

enum RemoteTrackpadSwipe {
    case left, right, up, down

    init?(from start: CGPoint, to end: CGPoint) {
        let x = end.x - start.x, y = end.y - start.y
        if abs(x) >= 0.12, abs(x) >= 1.4 * abs(y) { self = x > 0 ? .right : .left }
        else if abs(y) >= 0.12, abs(y) >= 1.4 * abs(x) { self = y > 0 ? .up : .down }
        else { return nil }
    }
}

@MainActor final class DesktopSession: ObservableObject {
    @Published var devices = (UserDefaults.standard.data(forKey: "Hosts")
        .flatMap { try? JSONDecoder().decode([DesktopDevice].self, from: $0) }) ?? []
    @Published var availability: [String: MacAvailability] = [:]
    @Published var status = "Ready"
    @Published var device: DesktopDevice?
    @Published var connected = false
    @Published var takeover: String?
    @Published private(set) var requestedWorkspace: RemoteDesktopViewport?
    @Published var details: StreamConfigurationDiagnostics?
    @Published var performance: HostPerformanceDiagnostics?
    @Published var playback: AudioPlaybackStatus?
    @Published var latency: Double?
    @Published var files = false
    @Published var canUpload = false
    @Published var clipboard = false
    @Published var canPasteDrops = false
    /// The Mac can play Spaces swipes as the fingers move.
    var canDockSwipe = false
    /// Newest last; the tray shows at most five.
    @Published var received: [URL] = []
    /// Files being dragged on the remote Mac right now, ready to be carried out of the viewer.
    private(set) var remoteDrag: RemoteDragOut?
    private var fetching: RemoteDragOut?
    @Published var notice = ""
    @Published var textFocus: RemoteTextFocus?
    @Published var optimized = UserDefaults.standard.bool(forKey: "Optimized") {
        didSet { UserDefaults.standard.set(optimized, forKey: "Optimized"); send(84, Data([optimized ? 1 : 0])) }
    }
    @Published var privacy = UserDefaults.standard.object(forKey: "Privacy") as? Bool ?? true {
        didSet { UserDefaults.standard.set(privacy, forKey: "Privacy") }
    }
    @Published var mute = false { didSet { audio.setMuted(mute) } }
    @Published var shareClipboard = false { didSet { send(9, Data([shareClipboard ? 1 : 0])) } }
    @Published var reverseMouse = false
    @Published var reverseTrackpad = false
    @Published var threeFingerSwipes = UserDefaults.standard.object(forKey: "ThreeFingerSwipes") as? Bool ?? true {
        didSet { UserDefaults.standard.set(threeFingerSwipes, forKey: "ThreeFingerSwipes") }
    }
    @Published var zoomInsideApp = false
    @Published var path = ""
    @Published var throughput = ""
    @Published var audioCapture: AudioCaptureStatus?
    @Published var localPerformance: ProcessDiagnostics?
    private var sampler = ProcessDiagnosticsSampler()
    private var lastSample: (time: Double, input: UInt64, output: UInt64, frames: Int)?
    private var lastBatteryData: Data?

    @Published var locked = false
    let upload = MacFileUpload()
    let incoming = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Mac Mirroring/Received", isDirectory: true)
    private lazy var inbox = FileInbox(destination: incoming, temporary: incoming.appendingPathComponent(".partial"))
    private let audio = RemoteAudioPlayer()
    private var link: RemoteLink?
    private var lane: RemoteLink?
    private var generation = UUID()
    private var heartbeat: Task<Void, Never>?
    private var format: Data?
    private var cursorData: Data?
    weak var canvas: DesktopCanvas? {
        didSet {
            if let format { canvas?.configure(format) }
            if let cursorData { canvas?.setRemoteCursor(cursorData) }
            canvas?.onNeedKeyframe = { [weak self] in self?.send(81) }
            canvas?.requestSyncFrame()
        }
    }

    init() {
        audio.onStatus = { [weak self] report in
            Task { @MainActor in
                self?.playback = report
                if let data = try? JSONEncoder().encode(report) { self?.send(41, data) }
            }
        }
    }

    private func persist() { UserDefaults.standard.set(try? JSONEncoder().encode(devices), forKey: "Hosts") }

    func rename(_ device: DesktopDevice, to name: String) {
        guard let index = devices.firstIndex(where: { $0.id == device.id }),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        devices[index].name = String(name.prefix(80)); devices[index].renamed = true; persist()
    }

    func forget(_ device: DesktopDevice) {
        PairingKeychain.forget(device.id); devices.removeAll { $0.id == device.id }; persist()
    }

    func poll() async {
        while !Task.isCancelled {
            if device == nil {
                for host in devices {
                    guard !Task.isCancelled else { return }
                    guard let code = PairingKeychain.read(host.id) else { availability[host.id] = .pairingRequired; continue }
                    let found = await HostAvailabilityProbe.check(host: host.address, code: code, port: host.port)
                    availability[host.id] = found ? .available : .unreachable
                }
            }
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
        }
    }

    func restart(_ device: DesktopDevice) async {
        guard self.device == nil, let code = PairingKeychain.read(device.id) else { return }
        status = "Requesting helper restart…"
        guard let accepted = await HelperManagementRequest.run(host: device.address, code: code, port: device.port, restart: true),
              accepted.state == "accepted" else { status = "Helper could not accept the restart request."; return }
        let deadline = ContinuousClock.now + .seconds(40)
        while ContinuousClock.now < deadline {
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            if let reply = await HelperManagementRequest.run(host: device.address, code: code, port: device.port, restart: false),
               reply.state == "online", reply.instance != accepted.instance {
                status = "Helper restarted. Select your Mac to reconnect."; return
            }
        }
        status = "The helper did not return before the timeout."
    }

    func connect(_ host: DesktopDevice, code: String? = nil) {
        guard !host.address.isEmpty, !host.address.contains(":"), !host.address.contains("/"),
              let secret = code ?? PairingKeychain.read(host.id),
              let parameters = try? RemoteLink.parameters(code: secret),
              let port = NWEndpoint.Port(rawValue: host.port) else {
            status = "Enter the Mac address and its 32-character pairing code."; return
        }
        disconnect()
        device = host; status = "Connecting…"
        let token = generation
        let screen = NSApp.keyWindow?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
        let geometry = screen.flatMap { screen in
            let frame = screen.frame, safe = screen.safeAreaInsets
            return MacViewerGeometry.fitting(width: frame.width - safe.left - safe.right,
                                             height: frame.height - safe.top - safe.bottom)
        }
        requestedWorkspace = geometry?.macViewer
        let transport = RemoteLink(NWConnection(host: NWEndpoint.Host(host.address), port: port, using: parameters))
        link = transport
        let audio = self.audio, inbox = self.inbox
        audio.beginSession(token)
        RemoteLink.queue.async { inbox.start(session: token) }
        transport.onWaiting = { [weak self] _ in
            DispatchQueue.main.async { if self?.generation == token { self?.status = "Waiting for network. Check Tailscale or your VPN." } }
        }
        transport.onReady = { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                var hello = Data([self.optimized ? 1 : 0, 2, self.privacy ? 1 : 0, 1,
                                  (geometry?.macViewer.height ?? 0) > (geometry?.macViewer.width ?? 0) ? 1 : 0])
                if let geometry, let data = try? JSONEncoder().encode(geometry) { hello.append(data) }
                self.send(59, hello)
            }
        }
        transport.onClose = { [weak self] reason in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.disconnect(); self.status = reason
            }
        }
        var receipt = Data()
        transport.onPacket = { [weak self, weak transport] type, data in
            if [7, 70, 71].contains(type) {
                audio.receive(data, signed16: type == 70, compressed: type == 71, session: token); return
            }
            if type == 83, data.count == 8 { receipt = data; return }
            if type == 2 {
                let frame = receipt; receipt = Data()
                transport?.pauseReceiving()
                DispatchQueue.main.async {
                    if let self, self.generation == token { self.canvas?.enqueue(data) }
                    RemoteLink.queue.async {
                        if frame.count == 8 { transport?.send(82, frame) }
                        transport?.resumeAfterClassification()
                    }
                }
                return
            }
            if [21, 22, 23, 25].contains(type) {
                if let reply = inbox.receive(type: type, data: data, session: token) {
                    if let encoded = try? JSONEncoder().encode(reply) { transport?.send(24, encoded) }
                    if reply.state == "complete" || reply.state == "error" {
                        DispatchQueue.main.async {
                            guard let self, self.generation == token else { return }
                            if reply.state == "complete", let drag = self.fetching {
                                self.fetching = nil
                                drag.received(self.incoming.appendingPathComponent(reply.message))
                                return
                            }
                            self.notice = reply.message
                            if reply.state == "complete" {
                                self.received = Array((self.received + [self.incoming.appendingPathComponent(reply.message)]).suffix(5))
                            }
                        }
                    }
                }
                return
            }
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                if type == 8 {
                    let metadata = (try? JSONDecoder().decode([String: String].self, from: data)) ?? [:]
                    self.connected = true; self.status = "Connected"
                    if PairingKeychain.save(secret, account: host.id) {
                        if let index = self.devices.firstIndex(where: { $0.id == host.id }) {
                            if !self.devices[index].renamed, let name = metadata["name"] { self.devices[index].name = String(name.prefix(80)) }
                        } else {
                            var saved = host; saved.name = String((metadata["name"] ?? host.name).prefix(80)); self.devices.append(saved)
                        }
                        self.persist()
                    }
                    self.clipboard = metadata["clipboard"] == "text-v1"
                    self.files = metadata["files"] == "files-v1"
                    self.canUpload = metadata["fileUpload"] == "v1"
                    self.canPasteDrops = metadata["dropPaste"] == "v1"
                    self.canDockSwipe = metadata["dockSwipe"] == "v1"
                    if let link = self.link { self.upload.bind(link) }
                    self.send(9, Data([self.shareClipboard ? 1 : 0]))
                    self.send(93, Data([1]))
                    self.send(122, Data([1]))
                    if let nonce = metadata["audioLaneNonce"] { self.openAudio(host, secret, nonce, token) }
                    self.startHeartbeat()
                } else { self.receive(type, data) }
            }
        }
        transport.start()
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.generation == token, !self.connected, self.takeover == nil else { return }
            self.disconnect(); self.status = "Could not connect. Check the host and your VPN."
        }
    }

    private func receive(_ type: UInt8, _ data: Data) {
        let decoder = JSONDecoder()
        switch type {
        case 1: format = data; canvas?.configure(data)
        case 123 where data.count <= 65_536:
            guard let drag = try? decoder.decode(RemoteDrag.self, from: data), !drag.items.isEmpty else { return }
            remoteDrag = RemoteDragOut(drag) { [weak self] owner, index in
                guard let self, let request = try? JSONEncoder().encode(RemoteDragFetch(id: owner.drag.id, index: index)) else { return }
                self.fetching = owner
                self.send(125, request)
            }
            remoteDrag?.prefetch()
        case 126 where data.count <= 4096:
            notice = String(decoding: data, as: UTF8.self)
            let drag = fetching; fetching = nil
            drag?.failed(notice)
        case 12: cursorData = data; canvas?.setRemoteCursor(data)
        case 10 where clipboard && data.count <= 1_048_576:
            if let text = String(data: data, encoding: .utf8) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                notice = "Copied remote text"
            }
        case 24: if let reply = try? decoder.decode(FileReply.self, from: data) { upload.reply(reply) }
        case 40: audioCapture = try? decoder.decode(AudioCaptureStatus.self, from: data)
        case 44: details = try? decoder.decode(StreamConfigurationDiagnostics.self, from: data)
        case 45: performance = try? decoder.decode(HostPerformanceDiagnostics.self, from: data)
        case 51 where data.count <= 64:
            if let start = Double(String(decoding: data, as: UTF8.self)), start.isFinite {
                let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                if (0...60_000).contains(elapsed) { latency = elapsed }
            }
        case 90: textFocus = try? decoder.decode(RemoteTextFocus.self, from: data)
        case 92: notice = (try? decoder.decode(RemoteTextResult.self, from: data))?.message ?? ""
        case 94: disconnect(); status = String(decoding: data.prefix(4096), as: UTF8.self)
        case 95 where data.count <= 64:
            let value = String(decoding: data, as: UTF8.self)
            if UUID(uuidString: value) != nil { takeover = value }
        case 115: notice = data.first == 1 ? "Screenshot saved on the Mac" : "Could not save the screenshot"
        default: break
        }
    }

    private func openAudio(_ host: DesktopDevice, _ secret: String, _ nonce: String, _ token: UUID) {
        guard UUID(uuidString: nonce) != nil,
              let parameters = try? RemoteLink.parameters(code: secret),
              let port = NWEndpoint.Port(rawValue: host.port) else { return }
        let lane = RemoteLink(NWConnection(host: NWEndpoint.Host(host.address), port: port, using: parameters))
        self.lane = lane
        let audio = self.audio
        lane.onReady = { [weak lane] in lane?.send(60, Data(nonce.utf8)) }
        lane.onPacket = { type, data in
            if type == 70 || type == 71 { audio.receive(data, signed16: type == 70, compressed: type == 71, session: token) }
        }
        lane.start()
    }

    func send(_ type: UInt8, _ data: Data = Data()) {
        guard let link else { return }
        RemoteLink.queue.async { link.send(type, data) }
    }
    func confirmTakeover() { if let takeover { send(96, Data(takeover.utf8)); self.takeover = nil; status = "Switching sessions…" } }
    func input(_ event: RemoteInput) {
        if connected, let data = try? JSONEncoder().encode(event.withMacArrowFlags) { send(3, data) }
    }
    func trackpadSwipe(_ direction: RemoteTrackpadSwipe) {
        switch direction {
        case .left: desktopShortcut(79, modifier: 224, flags: 1 << 18)
        case .right: desktopShortcut(80, modifier: 224, flags: 1 << 18)
        case .up: desktopShortcut(82, modifier: 224, flags: 1 << 18)
        case .down: desktopShortcut(68, flags: 1 << 23)
        }
    }

    func desktopShortcut(_ code: Int, modifier: Int? = nil, flags: UInt = 0) {
        if let modifier { input(RemoteInput(kind: "key", code: modifier, down: true, modifiers: flags)) }
        input(RemoteInput(kind: "key", code: code, down: true, modifiers: flags))
        input(RemoteInput(kind: "key", code: code, modifiers: flags))
        if let modifier { input(RemoteInput(kind: "key", code: modifier)) }
    }
    /// Clicks where the files were dropped so that app has focus, then has the Mac paste them there.
    func drop(_ urls: [URL], at point: CGPoint, removing directory: URL) {
        guard connected, canUpload, !upload.busy, !upload.preparing else {
            try? FileManager.default.removeItem(at: directory)
            notice = connected && canUpload ? "Wait for the current transfer to finish." : "This Mac cannot receive files."
            return
        }
        if canPasteDrops {
            input(RemoteInput(kind: "move", x: point.x, y: point.y))
            input(RemoteInput(kind: "button", code: 1, down: true))
            input(RemoteInput(kind: "button", code: 1))
        }
        guard upload.sendFiles(urls, paste: canPasteDrops, removing: directory) else { return }
        notice = "Sending…"
        let token = generation
        Task { [weak self] in
            while self?.upload.busy == true { try? await Task.sleep(for: .milliseconds(100)) }
            guard let self, self.generation == token else { return }
            self.notice = self.upload.message
        }
    }
    func forgetRemoteDrag() { remoteDrag = nil }
    /// Cancels the drag on the remote Mac, which this Mac now carries.
    func takeRemoteDrag() -> RemoteDragOut? {
        guard let drag = remoteDrag else { return nil }
        remoteDrag = nil
        send(124)
        return drag
    }
    func sendClipboard() {
        guard let text = NSPasteboard.general.string(forType: .string), text.utf8.count <= 1_048_576 else { return }
        send(10, Data(text.utf8))
    }
    func localAudioTest() { audio.test() }
    func suspendAudioForVoice() async { await audio.suspendForVoice() }
    func resumeAudioAfterVoice() { audio.resumeAfterVoice() }
    func insert(_ text: String, target: String) {
        guard textFocus?.token == target, textFocus?.editable == true, !text.isEmpty, text.utf8.count <= 8192,
              let data = try? JSONEncoder().encode(RemoteTextInsertion(request: UUID().uuidString, target: target, text: text)) else { return }
        send(91, data)
    }

    private func startHeartbeat() {
        heartbeat?.cancel()
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.connected else { return }
                self.send(30)
                self.sampleConnection()
                self.updateBattery()
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func sampleConnection() {
        guard let link else { return }
        let lane = self.lane, token = generation
        localPerformance = sampler.sample()
        RemoteLink.queue.async { [weak self] in
            let now = ProcessInfo.processInfo.systemUptime
            let input = link.receivedBytes + (lane?.receivedBytes ?? 0)
            let output = link.sentBytes + (lane?.sentBytes ?? 0)
            let frames = link.videoPackets
            let path = link.pathDescription
            link.send(50, Data(String(now).utf8))
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                if let previous = self.lastSample, now > previous.time,
                   input >= previous.input, output >= previous.output {
                    let duration = now - previous.time
                    self.throughput = String(format: "%.2f Mbps in · %.2f Mbps out · %.1f fps received",
                        Double(input - previous.input) * 8 / duration / 1e6,
                        Double(output - previous.output) * 8 / duration / 1e6,
                        Double(frames - previous.frames) / duration)
                }
                self.lastSample = (now, input, output, frames)
                self.path = path
            }
        }
    }

    private func updateBattery() {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return }
        for source in sources {
            guard let values = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  values[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = values[kIOPSCurrentCapacityKey] as? Int,
                  let maximum = values[kIOPSMaxCapacityKey] as? Int, maximum > 0 else { continue }
            let state: RemoteBatteryStatus.State
            if values[kIOPSIsChargingKey] as? Bool == true { state = .charging }
            else if current >= maximum && values[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue { state = .full }
            else { state = .unplugged }
            let percent = Int(min(100, max(0, (100 * Double(current) / Double(maximum)).rounded())))
            let battery = RemoteBatteryStatus(percent: percent, state: state)
            if let data = try? JSONEncoder().encode(battery), data != lastBatteryData {
                lastBatteryData = data; send(104, data)
            }
            break
        }
    }

    func disconnect() {
        canvas?.stopCapture()
        input(RemoteInput(kind: "release"))
        generation = UUID(); heartbeat?.cancel()
        let oldLink = link, oldLane = lane, inbox = self.inbox
        upload.stop(); audio.stop()
        RemoteLink.queue.async { oldLink?.close(); oldLane?.close(); inbox.abort() }
        link = nil; lane = nil; device = nil; connected = false; takeover = nil
        requestedWorkspace = nil; details = nil; performance = nil; playback = nil; latency = nil
        path = ""; throughput = ""; audioCapture = nil; localPerformance = nil; lastSample = nil; lastBatteryData = nil
        files = false; canUpload = false; clipboard = false; locked = false
        format = nil; remoteDrag = nil; fetching = nil; received = []; cursorData = nil; canPasteDrops = false; canDockSwipe = false; textFocus = nil; notice = ""
        status = "Disconnected"
    }
}
