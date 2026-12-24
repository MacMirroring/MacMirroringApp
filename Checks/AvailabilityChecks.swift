import Foundation
import Network

// Mutable state is confined to RemoteLink.queue, including the final assertion.
final class ProbeTestState: @unchecked Sendable {
    var connections = [RemoteLink]()
    var receivedRole = false
}
@main struct AvailabilityChecks {
    static func main() async throws {
        let code = RemoteLink.newCode()
        let parameters = try RemoteLink.parameters(code: code)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let state = ProbeTestState()
        listener.newConnectionHandler = { connection in
            let link = RemoteLink(connection); state.connections.append(link)
            link.onFirstPacket = { _, _ in state.receivedRole = true }
            link.start()
        }
        let port: UInt16 = await withCheckedContinuation { continuation in
            listener.stateUpdateHandler = { state in
                if case .ready = state, let port = listener.port { continuation.resume(returning: port.rawValue) }
            }
            listener.start(queue: RemoteLink.queue)
        }
        let available = await HostAvailabilityProbe.check(host: "127.0.0.1", code: code, port: port)
        precondition(available, "Correct pairing should authenticate")
        let invalid = await HostAvailabilityProbe.check(host: "127.0.0.1", code: RemoteLink.newCode(), port: port)
        precondition(!invalid, "Wrong key must not show Online")
        let cancelled = Task { await HostAvailabilityProbe.check(host: "127.0.0.1", code: code, port: port) }
        cancelled.cancel()
        let result = await cancelled.value
        precondition(!result)
        await withCheckedContinuation { continuation in
            RemoteLink.queue.async {
                precondition(!state.receivedRole, "Checking online status must never start a control session")
                listener.cancel(); for connection in state.connections { connection.close() }
                continuation.resume()
            }
        }
        let offline = await HostAvailabilityProbe.check(host: "127.0.0.1", code: code, port: port)
        precondition(!offline)
        print("PASS: authenticated Online, incorrect pairing/unreachable rejection, cancellation, offline helper and no session role packets")
    }
}
