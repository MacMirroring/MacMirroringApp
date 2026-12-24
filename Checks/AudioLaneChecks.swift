import Foundation
import Network

@main struct AudioLaneChecks {
    static func main() throws {
        let code = RemoteLink.newCode()
        let parameters = try RemoteLink.parameters(code: code)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let done = DispatchSemaphore(value: 0)
        var links: [RemoteLink] = []
        var control: RemoteLink?
        var route: SessionAudioRoute?
        var compactReceived = false
        var fallbackReceived = false
        var compressedReceived = false
        let decoder = LowBandwidthAudio.Decoder()
        var invalidRejected = false
        var finished = false
        var videoReadPaused = false
        let packet = AudioPacket.testTone()[0]
        func finishIfReady() {
            if compactReceived && fallbackReceived && compressedReceived && invalidRejected && !finished { finished = true; done.signal() }
        }
        listener.newConnectionHandler = { connection in
            let probe = RemoteLink(connection); links.append(probe)
            probe.onFirstPacket = { type, data in
                print("Accepted TLS role", type)
                if type == 59 {
                    control = probe; let session = SessionAudioRoute(control: probe); route = session
                    probe.onPacket = { type, _ in
                        if type == 42 { probe.send(2, Data([0,1,2,3])) }
                        if type == 43 { session.send(packet) }
                    }
                    probe.send(8, Data(session.nonce.utf8)); probe.resumeAfterClassification()
                } else if type == 60, let session = route, String(data: data, encoding: .utf8) == session.nonce {
                    session.bind(probe)
                    probe.onClose = { _ in session.unbind(probe); control?.send(62, Data()) }
                    probe.send(61, Data()); probe.resumeAfterClassification()
                } else {
                    invalidRejected = true; probe.close("Invalid session binding"); finishIfReady()
                }
            }
            probe.start()
        }
        listener.stateUpdateHandler = { state in
            guard case .ready = state, let port = listener.port else { return }
            let client = RemoteLink(NWConnection(host: "127.0.0.1", port: port, using: try! RemoteLink.parameters(code: code)))
            links.append(client)
            client.onReady = { client.send(59, Data()) }
            client.onPacket = { type, data in
                print("Control packet", type)
                if type == 2 {
                    client.pauseReceiving(); videoReadPaused = true
                    client.send(43, Data())
                    RemoteLink.queue.asyncAfter(deadline: .now() + 0.2) {
                        videoReadPaused = false; client.resumeAfterClassification()
                    }
                }
                if type == 8 {
                    let lane = RemoteLink(NWConnection(host: "127.0.0.1", port: port, using: try! RemoteLink.parameters(code: code)))
                    links.append(lane)
                    lane.onReady = { lane.send(60, data) }
                    lane.onPacket = { type, bytes in
                        print("Dedicated audio packet", type)
                        if type == 61 { client.send(42, Data()) }
                        if type == 70 {
                            precondition(videoReadPaused, "Audio should be delivered while only control/video reads are paused")
                            precondition(bytes == AudioPacket.signed16(packet))
                            compactReceived = true; lane.close("Exercise shared fallback")
                        }
                    }
                    lane.start()
                }
                if type == 62 { client.send(42, Data()) }
                if type == 71 {
                    guard let pcm = decoder.decode(data) else { fatalError("AAC transport decode failed") }
                    if !pcm.isEmpty { precondition(AudioPacket.frames(pcm) != nil); compressedReceived = true; finishIfReady() }
                }
                if type == 7 {
                    precondition(data == packet); fallbackReceived = true
                    route?.setCompressed(true)
                    for pcm in AudioPacket.testTone() { route?.send(pcm) }
                    let invalid = RemoteLink(NWConnection(host: "127.0.0.1", port: port, using: try! RemoteLink.parameters(code: code)))
                    links.append(invalid)
                    invalid.onReady = { invalid.send(60, Data(UUID().uuidString.utf8)) }
                    invalid.start(); finishIfReady()
                }
            }
            client.start()
        }
        listener.start(queue: RemoteLink.queue)
        precondition(done.wait(timeout: .now() + 15) == .success, "Audio lane test timed out")
        let cleanup = DispatchSemaphore(value: 0)
        RemoteLink.queue.async { listener.cancel(); for link in links { link.close() }; cleanup.signal() }
        cleanup.wait()
        print("PASS: TLS role classification, audio delivery while control/video reads are paused, session-bound dedicated PCM16 audio, wrong-session rejection and Float32 compatibility fallback and negotiated AAC after audio-lane loss")
    }
}
