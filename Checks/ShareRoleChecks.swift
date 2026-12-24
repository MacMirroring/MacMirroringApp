import Foundation
import Network
import CryptoKit

/// End to end over a real PSK-authenticated socket: the "share-v1" role saves a file
/// into the destination, answers every packet, and cleans its temp folder on close.
@main struct ShareRoleChecks {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BareRemote-role-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Received"), temp = root.appendingPathComponent("Temp")
        let code = RemoteLink.newCode()
        let parameters = try RemoteLink.parameters(code: code)
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let done = DispatchSemaphore(value: 0)
        var server: RemoteLink?, client: RemoteLink?
        var attached = false, passed = false, finished = false
        let payload = Data((0..<300_000).map { UInt8($0 % 241) })
        let id = UUID()
        var step = 0
        func finish(_ ok: Bool) { guard !finished else { return }; finished = true; passed = ok; done.signal() }
        listener.newConnectionHandler = { connection in
            let link = RemoteLink(connection); server = link
            link.onFirstPacket = { type, data in
                guard type == ShareReceiver.roleType, data == ShareReceiver.role else { finish(false); return }
                attached = ShareReceiver.attach(link, destination: destination, tempRoot: temp)
            }
            link.start()
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener.port else { return }
            let link = RemoteLink(NWConnection(host: "127.0.0.1", port: port, using: try! RemoteLink.parameters(code: code))); client = link
            func send(_ type: UInt8, _ data: Data) { link.send(type, data) }
            link.onReady = { send(ShareReceiver.roleType, ShareReceiver.role) }
            link.onPacket = { type, data in
                switch (step, type) {
                case (0, 109): // role accepted -> offer
                    step = 1; send(21, try! JSONEncoder().encode(FileOffer(id: id, name: "shared.bin", size: Int64(payload.count))))
                case (1, 24):
                    guard (try? JSONDecoder().decode(FileReply.self, from: data))?.state == "ready" else { finish(false); return }
                    step = 2; send(22, payload.prefix(FileInbox.chunkSize))
                case (2, 24):
                    step = 3; send(22, payload.dropFirst(FileInbox.chunkSize))
                case (3, 24):
                    let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
                    step = 4; send(23, try! JSONEncoder().encode(FileFinish(id: id, sha256: digest)))
                case (4, 24):
                    let reply = try? JSONDecoder().decode(FileReply.self, from: data)
                    finish(reply?.state == "complete" && reply?.message == "shared.bin")
                default: finish(false)
                }
            }
            link.onClose = { _ in finish(false) }
            link.start()
        }
        listener.start(queue: RemoteLink.queue)
        guard done.wait(timeout: .now() + 15) == .success else { fatalError("Share role check timed out") }
        precondition(passed && attached, "share role did not complete")
        let saved = try Data(contentsOf: destination.appendingPathComponent("shared.bin"))
        precondition(saved == payload, "saved bytes differ")
        let closed = DispatchSemaphore(value: 0)
        RemoteLink.queue.async { client?.close(); server?.close(); listener.cancel(); closed.signal() }
        closed.wait()
        Thread.sleep(forTimeInterval: 0.5)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: temp.path)) ?? []
        precondition(leftovers.isEmpty, "temp folder not cleaned: \(leftovers)")
        print("PASS: share-v1 role saved a file over an authenticated socket and cleaned up")
    }
}
