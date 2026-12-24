import Foundation

/// File-only connection opened by the iOS share sheet ("share-v1").
/// It is already PSK-authenticated by the time it gets here. It never starts a session,
/// capture or display, and each connection has its own temp folder so it cannot touch
/// the partial file of a transfer that belongs to a running session.
enum ShareReceiver {
    static let role = Data("share-v1".utf8)
    static let roleType: UInt8 = 108
    static let destination = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Mac Mirroring", isDirectory: true)
    private static let tempRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacMirroringShare", isDirectory: true)
    static let maxConnections = 3
    static let idleLimit: TimeInterval = 60
    // Transport-queue confined.
    private static var open = 0

    /// Call on the transport queue. Returns false when too many shares are already open.
    static func attach(_ link: RemoteLink, destination: URL = ShareReceiver.destination, tempRoot: URL = ShareReceiver.tempRoot) -> Bool {
        guard open < maxConnections else { return false }
        open += 1
        let session = UUID()
        let temporary = tempRoot.appendingPathComponent(session.uuidString, isDirectory: true)
        let inbox = FileInbox(destination: destination, temporary: temporary)
        inbox.start(session: session)
        var lastActivity = Date()
        var finished = false
        link.onPacket = { [weak link] type, data in
            lastActivity = Date()
            guard [21, 22, 23, 25].contains(type),
                  let reply = inbox.receive(type: type, data: data, session: session) else { return }
            if let payload = try? JSONEncoder().encode(reply) { link?.send(24, payload) }
            if reply.state == "complete" { HostLog.write("Received a shared file from a paired device") }
        }
        link.onClose = { _ in
            guard !finished else { return }
            finished = true; open -= 1
            inbox.abort(); try? FileManager.default.removeItem(at: temporary)
        }
        func watch() {
            RemoteLink.queue.asyncAfter(deadline: .now() + 15) { [weak link] in
                guard !finished, let link else { return }
                if Date().timeIntervalSince(lastActivity) > idleLimit { link.close("Share connection idle"); return }
                watch()
            }
        }
        watch()
        link.send(109, role)
        link.resumeAfterClassification()
        return true
    }
}
