import Foundation
import CryptoKit

/// The share role gives each connection its own temp folder. A share that starts, finishes
/// or aborts must never disturb a transfer that is in flight in another inbox.
@main struct ShareInboxChecks {
    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("BareRemote-share-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Received")
        let sessionTemp = root.appendingPathComponent("Incoming")
        let shareTemp = root.appendingPathComponent("Share").appendingPathComponent(UUID().uuidString)
        let session = FileInbox(destination: destination, temporary: sessionTemp)
        let share = FileInbox(destination: destination, temporary: shareTemp)
        let sessionID = UUID(), shareID = UUID()
        session.start(session: sessionID)
        let bytes = Data(repeating: 7, count: 1000)
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()

        // A session transfer is half done...
        let sOffer = UUID()
        let sOfferData = try JSONEncoder().encode(FileOffer(id: sOffer, name: "photo.jpg", size: 1000))
        precondition(session.receive(type: 21, data: sOfferData, session: sessionID)?.state == "ready")
        precondition(session.receive(type: 22, data: bytes.prefix(500), session: sessionID)?.state == "chunk")

        // ...while a share starts, saves a file with the same name, then is aborted.
        share.start(session: shareID)
        let hOffer = UUID()
        let hOfferData = try JSONEncoder().encode(FileOffer(id: hOffer, name: "photo.jpg", size: 1000))
        precondition(share.receive(type: 21, data: hOfferData, session: shareID)?.state == "ready")
        precondition(share.receive(type: 22, data: bytes, session: shareID)?.state == "chunk")
        let hFinish = try JSONEncoder().encode(FileFinish(id: hOffer, sha256: digest))
        let done = share.receive(type: 23, data: hFinish, session: shareID)
        precondition(done?.state == "complete" && done?.message == "photo.jpg")
        share.abort()

        // The session transfer still finishes and does not overwrite the shared file.
        precondition(session.receive(type: 22, data: bytes.suffix(500), session: sessionID)?.state == "chunk")
        let sFinish = try JSONEncoder().encode(FileFinish(id: sOffer, sha256: digest))
        let finished = session.receive(type: 23, data: sFinish, session: sessionID)
        precondition(finished?.state == "complete" && finished?.message == "photo (2).jpg")
        print("Share inbox checks passed")
    }
}
