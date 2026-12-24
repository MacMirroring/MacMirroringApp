import Foundation
import Network
import Combine

// Keychain-free stand-ins for Shared/SharedPairings.swift.
struct SharedMac { var address: String; var name: String; var secret: String; var port: UInt16 }
enum SharedPairings { static var lastUsed: String? }

/// A Mac that answers every packet, slowly. An upload longer than the reply timeout must
/// still finish, because each reply arrives well inside it.
@main struct ShareUploaderChecks {
    static func main() async throws {
        let code = RemoteLink.newCode()
        let parameters = try RemoteLink.parameters(code: code)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        var server: RemoteLink?
        listener.newConnectionHandler = { connection in
            let link = RemoteLink(connection); server = link
            func reply(_ type: UInt8, _ data: Data) { RemoteLink.queue.asyncAfter(deadline: .now() + 0.12) { link.send(type, data) } }
            let ok = try! JSONEncoder().encode(FileReply(id: UUID(), state: "ok"))
            link.onPacket = { type, _ in
                if type == 108 { reply(109, Data()) }
                if (21...23).contains(type) { reply(24, ok) }
            }
            link.start()
        }
        let port = await withCheckedContinuation { (ready: CheckedContinuation<UInt16, Never>) in
            listener.stateUpdateHandler = { if case .ready = $0 { ready.resume(returning: listener.port!.rawValue) } }
            listener.start(queue: RemoteLink.queue)
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".bin")
        try Data(count: 8 * 1_048_576).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let uploader = await ShareUploader()
        await MainActor.run { uploader.replyTimeout = 1.5 }
        await uploader.send([ShareItem(url: file)], to: SharedMac(address: "127.0.0.1", name: "Test", secret: code, port: port))
        let phase = await uploader.phase
        _ = server; listener.cancel()
        guard phase == .done(1) else { print("FAIL: \(phase)"); exit(1) }
        print("Share uploader checks passed")
    }
}
