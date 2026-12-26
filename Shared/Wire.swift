import Foundation
import CoreGraphics
import Network
import Security

enum RemoteError: Error { case invalidCode, invalidPacket, codec(OSStatus) }

enum PairingKeychain {
    private static var service: String { (Bundle.main.bundleIdentifier ?? "BareRemote") + ".pairing" }
    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: account.lowercased()]
    }
    static func read(_ account: String) -> String? {
        var request = query(account); request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess, let data = value as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    @discardableResult static func save(_ secret: String, account: String) -> Bool {
        let request = query(account)
        let values: [String: Any] = [kSecValueData as String: Data(secret.utf8)]
        let result = SecItemUpdate(request as CFDictionary, values as CFDictionary)
        if result == errSecSuccess { return true }
        guard result == errSecItemNotFound else { return false }
        var item = request.merging(values) { _, new in new }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
    static func forget(_ account: String) { SecItemDelete(query(account) as CFDictionary) }
}

/// Packet 123: files being dragged on the Mac, or no items once the drag is over.
struct RemoteDrag: Codable, Equatable {
    struct Item: Codable, Equatable {
        var name: String
        var folder: Bool
        var size: Int64
    }
    var id: UUID
    var items: [Item]
}
/// Packet 125: the viewer asks for one of those items. A folder arrives zipped.
struct RemoteDragFetch: Codable {
    var id: UUID
    var index: Int
}

// Host cursor artwork, logical dimensions, and hotspot.
struct NativeCursor: Codable {
    var png: Data
    var width: Double
    var height: Double
    var hotX: Double
    var hotY: Double
}

/// Packet 97: the Mac's answer to a Touch Laptop "touchProbe" input with the same id.
struct TouchProbeAnswer: Codable, Equatable {
    var id: Int
    var grab: Bool
    /// Set when the touch landed near a window edge: the real edge point, normalized to the display like the
    /// probe's own x/y. Clients that don't know it ignore it and keep the touch point.
    var snapX: Double?
    var snapY: Double?
}

struct RemoteInput: Codable {
    var kind: String
    var x: Double = 0
    var y: Double = 0
    var code: Int = 0
    var down: Bool = false
    var modifiers: UInt = 0
    /// Match native Mac arrow-key event flags, on both down and up.
    /// These are key-identity flags, independent of the physical Fn key.
    var withMacArrowFlags: RemoteInput {
        guard kind == "key", (79...82).contains(code) else { return self }
        var event = self
        event.modifiers |= (1 << 21) | (1 << 23) // numeric pad + secondary Fn
        return event
    }
}

/// A one-use confirmation bound by the host to one authenticated socket/session.
struct SessionTakeoverConsent {
    let nonce = UUID().uuidString
    private let expires: Double
    private var consumed = false
    init(now: Double) { expires = now + 30 }
    mutating func consume(_ response: Data, now: Double) -> Bool {
        guard !consumed, now.isFinite, now < expires, response == Data(nonce.utf8) else { return false }
        consumed = true; return true
    }
}

// Every packet has a big-endian length followed by a one-byte type and payload.
// TLS authenticates both endpoints with the random, out-of-band pairing secret.
// Mutable link state is confined to queue after start; handlers are set before start.
final class RemoteLink: @unchecked Sendable {
    static let queue = DispatchQueue(label: "BareRemote.transport", qos: .userInteractive)
    let connection: NWConnection
    var onPacket: ((UInt8, Data) -> Void)?
    var onReady: (() -> Void)?
    var onClose: ((String) -> Void)?
    var onWaiting: ((String) -> Void)?
    var onFirstPacket: ((UInt8, Data) -> Void)?
    private var awaitingClassification = false
    // Pause only this socket's reads while a bounded main-thread video delivery completes.
    func pauseReceiving() { awaitingClassification = true }
    func resumeAfterClassification() {
        guard awaitingClassification, !closed else { return }
        awaitingClassification = false; receiveHeader()
    }
    private(set) var sentBytes: UInt64 = 0
    private(set) var receivedBytes: UInt64 = 0
    private(set) var videoPackets = 0
    var pathDescription: String {
        guard let path = connection.currentPath else { return "Unavailable" }
        let names: [(NWInterface.InterfaceType, String)] = [(.wifi, "Wi-Fi"), (.wiredEthernet, "Ethernet"), (.cellular, "Cellular"), (.loopback, "Loopback"), (.other, "VPN/Other")]
        return names.filter { path.usesInterfaceType($0.0) }.map { $0.1 }.joined(separator: ", ")
    }
    private var closed = false
    private var sends = 0
    private var audioQueue = RealtimeAudioQueue()
    private var sendingAudio = false
    private var audioPacketType: UInt8 = 7
    func useDedicatedAudioFormat() { audioPacketType = 70; audioQueue.limit = 38400 }
    private(set) var audioSentPackets = 0
    var audioDroppedPackets: Int { audioQueue.dropped }
    func sendRealtimeAudio(_ payload: Data, type: UInt8? = nil) {
        guard !closed else { return }
        let packetType = type ?? audioPacketType
        // Keep about a quarter-second of compressed audio, not the PCM byte budget.
        audioQueue.limit = packetType == 71 ? 4096 : packetType == 70 ? 38400 : 48000
        audioQueue.append(Data([packetType]) + payload); drainAudio()
    }
    private func drainAudio() {
        guard !closed, !sendingAudio, let payload = audioQueue.pop() else { return }
        sendingAudio = true
        send(payload[payload.startIndex], Data(payload.dropFirst())) { [weak self] in
            guard let self else { return }
            self.sendingAudio = false
            guard !self.closed else { return }
            self.audioSentPackets += 1; self.drainAudio()
        }
    }
    init(_ connection: NWConnection) { self.connection = connection }
    static func parameters(code: String) throws -> NWParameters {
        let clean = String(code.filter { !$0.isWhitespace }).lowercased()
        guard clean.count == 32 else { throw RemoteError.invalidCode }
        var bytes = [UInt8](); var index = clean.startIndex
        while index < clean.endIndex {
            let end = clean.index(index, offsetBy: 2)
            guard let byte = UInt8(clean[index..<end], radix: 16) else { throw RemoteError.invalidCode }
            bytes.append(byte); index = end
        }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(tls.securityProtocolOptions, tls_ciphersuite_t(rawValue: 0x00A8)!)
        let key = bytes.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data("BareRemote-v1".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, key as __DispatchData, identity as __DispatchData)
        let tcp = NWProtocolTCP.Options(); tcp.noDelay = true
        let parameters = NWParameters(tls: tls, tcp: tcp)
        parameters.includePeerToPeer = false
        return parameters
    }
    static func newCode() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.onReady?(); self.receiveHeader()
            case .failed(let error): self.close(Self.message(error))
            case .waiting(let error):
                if case .tls = error { self.close(Self.message(error)) }
                else { self.onWaiting?(error.localizedDescription) }
            case .cancelled: self.close("Disconnected")
            default: break
            }
        }
        connection.start(queue: Self.queue)
    }
    private static func message(_ error: NWError) -> String {
        if case .tls = error { return "Secure pairing failed. Copy the current pairing code from the Mac." }
        return error.localizedDescription
    }
    // Deliver an authenticated setup failure before closing the transport, so
    // the peer can distinguish host configuration from network reachability.
    func reject(_ reason: String) {
        send(94, Data(reason.utf8.prefix(4096))) { [weak self] in self?.close(reason) }
    }
    func close(_ reason: String = "Disconnected") {
        guard !closed else { return }; closed = true; audioQueue.clear()
        connection.stateUpdateHandler = nil; connection.cancel(); onClose?(reason)
    }
    // Call on the transport queue. Bounded in-flight frames prevent growing video latency.
    var canSendVideo: Bool { sends < 2 && !closed }
    func send(_ type: UInt8, _ payload: Data, completion: (() -> Void)? = nil) {
        guard !closed, payload.count < 16_777_216 else { completion?(); return }
        var length = UInt32(payload.count + 1).bigEndian
        var packet = Data(bytes: &length, count: 4); packet.append(type); packet.append(payload)
        sends += 1
        connection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self else { return }; self.sends -= 1
            if let error { self.close(error.localizedDescription) }
            else { self.sentBytes += UInt64(packet.count) }
            completion?()
        })
    }
    private func receiveHeader() {
        connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, done, error in
            guard let self, !self.closed else { return }
            guard let data, data.count == 4, error == nil else { self.close("Connection ended"); return }
            let count = data.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard count > 0, count <= 16_777_216 else { self.close("Invalid packet"); return }
            self.connection.receive(minimumIncompleteLength: Int(count), maximumLength: Int(count)) { [weak self] data, _, _, error in
                guard let self, !self.closed else { return }
                guard let data, data.count == count, error == nil else { self.close("Incomplete packet"); return }
                let type = data[data.startIndex], payload = Data(data.dropFirst())
                self.receivedBytes += UInt64(data.count + 4)
                if type == 2 { self.videoPackets += 1 }
                if let first = self.onFirstPacket {
                    self.onFirstPacket = nil; self.awaitingClassification = true
                    first(type, payload)
                    // The classifier owns resuming reads, even if it resumes synchronously.
                    return
                }
                self.onPacket?(type, payload)
                if !self.awaitingClassification { self.receiveHeader() }
            }
        }
    }
}

// One remote session, with audio on a separately authenticated TCP connection.
// Mutable routing state is confined to RemoteLink.queue.
final class SessionAudioRoute: @unchecked Sendable {
    let nonce = UUID().uuidString
    private weak var control: RemoteLink?
    private var dedicated: RemoteLink?
    var onDiagnostic: ((String) -> Void)?
    private var compressed = false
    private var audioEncoder: LowBandwidthAudio.Encoder?
    func setCompressed(_ value: Bool) {
        compressed = value; audioEncoder = nil
    }
    private var completedSent = 0
    private var completedDropped = 0
    private var closed = false
    init(control: RemoteLink) { self.control = control }
    var sent: Int { completedSent + (control?.audioSentPackets ?? 0) + (dedicated?.audioSentPackets ?? 0) }
    var dropped: Int { completedDropped + (control?.audioDroppedPackets ?? 0) + (dedicated?.audioDroppedPackets ?? 0) }
    func bind(_ link: RemoteLink) {
        guard !closed else { link.close(); return }
        dedicated?.close(); dedicated = link; link.useDedicatedAudioFormat()
    }
    func isBound(_ link: RemoteLink) -> Bool { dedicated === link }
    func unbind(_ link: RemoteLink) {
        if dedicated === link { completedSent += link.audioSentPackets; completedDropped += link.audioDroppedPackets; dedicated = nil }
    }
    func send(_ payload: Data) {
        guard !closed else { return }
        if compressed {
            if audioEncoder == nil { audioEncoder = LowBandwidthAudio.Encoder() }
            if let packets = audioEncoder?.encode(payload) {
                for packet in packets { (dedicated ?? control)?.sendRealtimeAudio(packet, type: 71) }
                return
            }
            compressed = false; audioEncoder = nil
            onDiagnostic?("AAC converter failed; PCM fallback active")
        }
        if let dedicated, let pcm = AudioPacket.signed16(payload) { dedicated.sendRealtimeAudio(pcm) }
        else { control?.sendRealtimeAudio(payload) }
    }
    func close() { closed = true; dedicated?.close(); dedicated = nil }
}

/// Foreground-only, authenticated app reachability; never starts capture or a session.
final class HostAvailabilityProbe: @unchecked Sendable {
    private var link: RemoteLink?
    private var continuation: CheckedContinuation<Bool, Never>?
    private var cancelled = false
    static func check(host: String, code: String, port: UInt16 = 49732) async -> Bool {
        let probe = HostAvailabilityProbe()
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in probe.start(host: host, code: code, port: port, continuation: continuation) }
        }, onCancel: { probe.cancel() })
    }
    private func start(host: String, code: String, port: UInt16, continuation: CheckedContinuation<Bool, Never>) {
        RemoteLink.queue.async { [self] in
            guard !cancelled else { continuation.resume(returning: false); return }
            self.continuation = continuation
            do {
                guard let endpoint = NWEndpoint.Port(rawValue: port) else { finish(false); return }
                let link = RemoteLink(NWConnection(host: NWEndpoint.Host(host), port: endpoint, using: try RemoteLink.parameters(code: code)))
                self.link = link
                // TLS readiness proves the saved pairing key authenticated at the
                // helper endpoint. Send no role packet: even older helpers must
                // never mistake a status check for a new remote session.
                link.onReady = { [weak self] in self?.finish(true) }
                link.onPacket = { [weak self] _, _ in self?.finish(false) }
                link.onClose = { [weak self] _ in self?.finish(false) }
                link.start()
                RemoteLink.queue.asyncAfter(deadline: .now() + 3) { [weak self] in self?.finish(false) }
            } catch { finish(false) }
        }
    }
    private func finish(_ available: Bool) {
        guard let continuation else { return }
        self.continuation = nil
        let link = self.link; self.link = nil
        link?.onClose = nil; link?.onPacket = nil; link?.onReady = nil
        link?.close("Reachability check complete")
        continuation.resume(returning: available)
    }
    private func cancel() {
        RemoteLink.queue.async { [self] in cancelled = true; finish(false) }
    }
}

struct HelperManagementResponse: Codable {
    var state: String
    var instance: String
    var sessionActive: Bool? = nil
    var restarting: Bool? = nil
}

/// Short-lived PSK-authenticated connection, independent of a desktop session.
final class HelperManagementRequest: @unchecked Sendable {
    private var link: RemoteLink?
    private var continuation: CheckedContinuation<HelperManagementResponse?, Never>?
    static func run(host: String, code: String, port: UInt16, restart: Bool) async -> HelperManagementResponse? {
        let request = HelperManagementRequest()
        return await withCheckedContinuation { continuation in
            RemoteLink.queue.async { request.start(host: host, code: code, port: port, restart: restart, continuation: continuation) }
        }
    }
    private func start(host: String, code: String, port: UInt16, restart: Bool,
                       continuation: CheckedContinuation<HelperManagementResponse?, Never>) {
        self.continuation = continuation
        do {
            let link = RemoteLink(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: try RemoteLink.parameters(code: code)))
            self.link = link
            link.onReady = { [weak link] in link?.send(restart ? 105 : 107, Data((restart ? "restart-v1" : "status-v1").utf8)) }
            link.onPacket = { [weak self] type, data in
                guard type == 106, data.count <= 512, let response = try? JSONDecoder().decode(HelperManagementResponse.self, from: data),
                      UUID(uuidString: response.instance) != nil else { return }
                self?.finish(response)
            }
            link.onClose = { [weak self] _ in self?.finish(nil) }
            link.start()
        } catch { finish(nil) }
        RemoteLink.queue.asyncAfter(deadline: .now() + 6) { self.finish(nil) }
    }
    private func finish(_ response: HelperManagementResponse?) {
        guard let continuation else { return }; self.continuation = nil
        let link = self.link; self.link = nil
        link?.onClose = nil; link?.onPacket = nil; link?.close("Management request complete")
        continuation.resume(returning: response)
    }
}
