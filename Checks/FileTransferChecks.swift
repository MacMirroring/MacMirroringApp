import Foundation
import CryptoKit

@main struct FileTransferChecks {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BareRemote-checks-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Received")
        let temporary = root.appendingPathComponent("Temporary")
        let inbox = FileInbox(destination: destination, temporary: temporary)
        let session = UUID(); inbox.start(session: session)
        func packet(_ type: UInt8, _ data: Data) -> FileReply? { inbox.receive(type: type, data: data, session: session) }
        func offer(_ name: String, size: Int64) throws -> UUID {
            let id = UUID()
            let reply = packet(21, try JSONEncoder().encode(FileOffer(id: id, name: name, size: size)))
            precondition(reply?.state == "ready")
            return id
        }
        func finish(_ id: UUID, bytes: Data) throws -> FileReply? {
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            return packet(23, try JSONEncoder().encode(FileFinish(id: id, sha256: digest)))
        }
        let bytes = Data((0..<(FileInbox.chunkSize * 2 + 17)).map { UInt8($0 % 251) })
        let id = try offer("example.bin", size: Int64(bytes.count))
        for offset in stride(from: 0, to: bytes.count, by: FileInbox.chunkSize) {
            let reply = packet(22, bytes.subdata(in: offset..<min(offset + FileInbox.chunkSize, bytes.count)))
            precondition(reply?.state == "chunk")
        }
        let verified1 = try finish(id, bytes: bytes)?.state == "complete"
        precondition(verified1)
        let verified2 = try Data(contentsOf: destination.appendingPathComponent("example.bin")) == bytes
        precondition(verified2)
        let duplicate = try offer("example.bin", size: 0)
        let verified3 = try finish(duplicate, bytes: Data())?.message == "example (2).bin"
        precondition(verified3)
        let verified4 = try Data(contentsOf: destination.appendingPathComponent("example.bin")) == bytes
        precondition(verified4)
        for name in ["../escape", "/absolute", "..", "a\\b", "bad\u{0}name"] {
            let reply = packet(21, try JSONEncoder().encode(FileOffer(id: UUID(), name: name, size: 1)))
            precondition(reply?.state == "error")
        }
        let large = packet(21, try JSONEncoder().encode(FileOffer(id: UUID(), name: "large", size: FileInbox.maximumSize + 1)))
        precondition(large?.state == "error")
        let pasteID = try offer("paste.bin", size: 0)
        let emptyDigest = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        var pasted: URL?
        let pasteFinish = try JSONEncoder().encode(FileFinish(id: pasteID, sha256: emptyDigest, pasteOnMac: true))
        let pasteReply = inbox.receive(type: 23, data: pasteFinish, session: session, onPaste: { pasted = $0 })
        precondition(pasteReply?.state == "complete" && pasted == destination.appendingPathComponent("paste.bin"))
        _ = try offer("corrupt.bin", size: 1)
        precondition(packet(22, Data([1]))?.state == "chunk")
        let corrupt = try JSONEncoder().encode(FileFinish(id: UUID(), sha256: "bad", pasteOnMac: true))
        let mismatch = inbox.receive(type: 23, data: corrupt, session: session, onPaste: { _ in
            preconditionFailure("Corrupt file must never be pasted.")
        })
        precondition(mismatch?.state == "error")
        precondition(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("corrupt.bin").path))
        _ = try offer("interrupted.bin", size: 100)
        precondition(packet(22, Data([1, 2]))?.state == "chunk")
        inbox.abort()
        let verified5 = try FileManager.default.contentsOfDirectory(atPath: temporary.path).isEmpty
        precondition(verified5)
        precondition(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("interrupted.bin").path))
        precondition(inbox.receive(type: 21, data: Data(), session: UUID()) == nil)
        print("PASS: multi-chunk file/hash round-trip, collision rename, empty file, path traversal rejection, size limit, corrupt file rejection, disconnect cleanup and stale-session rejection")
    }
}
