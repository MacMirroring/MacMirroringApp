import Foundation
import CryptoKit

struct FileOffer: Codable {
    let id: UUID
    let name: String
    let size: Int64
}
struct FileFinish: Codable {
    let id: UUID
    let sha256: String
    var pasteOnMac: Bool? = nil
}
struct FileReply: Codable { let id: UUID; var state: String; var message: String = "" }

// Used only on RemoteLink.queue. One bounded, acknowledged chunk is in flight.
final class FileInbox: @unchecked Sendable {
    static let chunkSize = 262_144
    static let maximumSize: Int64 = 2_147_483_648
    private let destination: URL
    private let temporary: URL
    private var session: UUID?
    private var offer: FileOffer?
    private var handle: FileHandle?
    private var partial: URL?
    private var received: Int64 = 0
    private var hash = SHA256()
    init(destination: URL, temporary: URL) { self.destination = destination; self.temporary = temporary }
    func start(session: UUID) {
        abort(); self.session = session
        // A prior app crash may leave an incomplete file in our private cache.
        if let files = try? FileManager.default.contentsOfDirectory(at: temporary, includingPropertiesForKeys: nil) {
            for file in files where file.pathExtension == "partial" { try? FileManager.default.removeItem(at: file) }
        }
    }
    func abort() {
        try? handle?.close(); handle = nil
        if let partial { try? FileManager.default.removeItem(at: partial) }
        partial = nil; offer = nil; received = 0; hash = SHA256(); session = nil
    }
    var status: String {
        guard let offer else { return "Ready to receive files" }
        let percent = offer.size == 0 ? 100 : Int(Double(received) / Double(offer.size) * 100)
        return "Receiving \(offer.name) · \(percent)%"
    }
    enum Failure: LocalizedError {
        case invalid(String)
        var errorDescription: String? { if case .invalid(let text) = self { return text }; return nil }
    }
    func receive(type: UInt8, data: Data, session: UUID, onPaste: ((URL) -> Void)? = nil) -> FileReply? {
        guard self.session == session else { return nil }
        var id = offer?.id
        do {
            switch type {
            case 25:
                abort(); self.session = session; return nil
            case 21:
                guard data.count <= 4096 else { throw Failure.invalid("Invalid file offer.") }
                let incoming = try JSONDecoder().decode(FileOffer.self, from: data); id = incoming.id
                guard offer == nil else { throw Failure.invalid("Another transfer is in progress.") }
                guard incoming.size >= 0, incoming.size <= Self.maximumSize else { throw Failure.invalid("Files must be 2 GB or smaller.") }
                guard !incoming.name.isEmpty, incoming.name != ".", incoming.name != "..",
                      incoming.name == (incoming.name as NSString).lastPathComponent,
                      !incoming.name.contains("/"), !incoming.name.contains("\\"),
                      !incoming.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                      incoming.name.utf8.count <= 240 else { throw Failure.invalid("Invalid file name.") }
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                guard (try destination.resourceValues(forKeys: [.isSymbolicLinkKey])).isSymbolicLink != true else { throw Failure.invalid("Destination cannot be a symbolic link.") }
                try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
                let part = temporary.appendingPathComponent(UUID().uuidString + ".partial")
                guard FileManager.default.createFile(atPath: part.path, contents: nil) else { throw Failure.invalid("Could not create the received file.") }
                partial = part; handle = try FileHandle(forWritingTo: part)
                offer = incoming; received = 0; hash = SHA256()
                return FileReply(id: incoming.id, state: "ready")
            case 22:
                guard let offer, let handle, !data.isEmpty, data.count <= Self.chunkSize,
                      received + Int64(data.count) <= offer.size else { throw Failure.invalid("Invalid or oversized file chunk.") }
                try handle.write(contentsOf: data); hash.update(data: data); received += Int64(data.count)
                return FileReply(id: offer.id, state: "chunk")
            case 23:
                guard data.count <= 4096, let offer, let partial else { throw Failure.invalid("No file transfer is active.") }
                let finish = try JSONDecoder().decode(FileFinish.self, from: data)
                let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                guard finish.id == offer.id, received == offer.size, finish.sha256 == digest else { throw Failure.invalid("File integrity verification failed. Please retry.") }
                try handle?.synchronize(); try handle?.close(); handle = nil
                var target = destination.appendingPathComponent(offer.name)
                let base = (offer.name as NSString).deletingPathExtension
                let ext = (offer.name as NSString).pathExtension
                var number = 2
                while FileManager.default.fileExists(atPath: target.path) {
                    target = destination.appendingPathComponent("\(base) (\(number))" + (ext.isEmpty ? "" : ".\(ext)")); number += 1
                }
                // Move only after size and digest validation; never overwrite an existing file.
                try FileManager.default.moveItem(at: partial, to: target)
                self.partial = nil; self.offer = nil; received = 0; hash = SHA256()
                if finish.pasteOnMac == true { onPaste?(target) }
                return FileReply(id: offer.id, state: "complete", message: target.lastPathComponent)
            default: return nil
            }
        } catch {
            abort(); self.session = session
            return id.map { FileReply(id: $0, state: "error", message: error.localizedDescription) }
        }
    }
}
