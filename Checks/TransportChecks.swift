import Foundation
import Network
import Darwin

@main struct TransportChecks {
    static func main() throws {
        do { _ = try RemoteLink.parameters(code: "123"); fatalError("Short code accepted") }
        catch RemoteError.invalidCode { }
        try roundTrip(wrongCode: false)
        try roundTrip(wrongCode: true)
        try roundTrip(wrongCode: false, rejectSetup: true)
        print("PASS: code validation, authenticated TLS framing/round-trip, audio beside two in-flight binary packets, wrong-code rejection, setup rejection reason delivered before close")
    }
    static func roundTrip(wrongCode: Bool, rejectSetup: Bool = false) throws {
        let code = RemoteLink.newCode()
        let parameters = try RemoteLink.parameters(code: code)
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let done = DispatchSemaphore(value: 0)
        var server: RemoteLink?
        var client: RemoteLink?
        var success = false
        var finished = false
        var binaryReplies = 0
        var audioReceived = false
        let audio = AudioPacket.testTone()[0]
        let expected = Data((0..<131_071).map { UInt8($0 % 251) })
        func finish(_ result: Bool) {
            guard !finished else { return }; finished = true; success = result; done.signal()
        }
        listener.newConnectionHandler = { connection in
            print("Server accepted connection"); fflush(stdout)
            let link = RemoteLink(connection); server = link
            link.onReady = { print("Server TLS ready"); fflush(stdout) }
            link.onClose = { reason in print("Server closed:",reason); fflush(stdout); if wrongCode { finish(true) } }
            link.onPacket = { type, data in
                guard type == 9, data == expected else { finish(false); return }
                if rejectSetup { link.reject("Virtual display unavailable"); return }
                link.send(10, data); link.send(10, data)
                link.sendRealtimeAudio(audio)
            }
            link.start()
        }
        listener.stateUpdateHandler = { state in
            print("Listener:",state); fflush(stdout)
            guard case .ready = state, let port = listener.port else { return }
            do {
                let parameters = try RemoteLink.parameters(code: wrongCode ? RemoteLink.newCode() : code)
                let link = RemoteLink(NWConnection(host: "127.0.0.1", port: port, using: parameters)); client = link
                link.onReady = {
                    print("Client TLS ready"); fflush(stdout)
                    if wrongCode { finish(false) } else { link.send(9, expected) }
                }
                link.onPacket = { type, data in
                    if rejectSetup { finish(type == 94 && data == Data("Virtual display unavailable".utf8)); return }
                    if type == 10 && data == expected { binaryReplies += 1 }
                    else if type == 7 && data == audio && AudioPacket.frames(data) == 2400 { audioReceived = true }
                    else { finish(false); return }
                    if binaryReplies == 2 && audioReceived { finish(!wrongCode) }
                }
                link.onClose = { reason in print("Client closed:",reason); fflush(stdout); finish(wrongCode) }
                link.start()
            } catch { finish(false) }
        }
        listener.start(queue: RemoteLink.queue)
        guard done.wait(timeout: .now() + 15) == .success else { fatalError("TLS test timed out") }
        precondition(success, "TLS transport check failed")
        let cleanup = DispatchSemaphore(value: 0)
        RemoteLink.queue.async { listener.cancel(); client?.close(); server?.close(); cleanup.signal() }
        cleanup.wait()
    }
}
