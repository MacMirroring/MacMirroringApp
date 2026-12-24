import Foundation
import Network
import CryptoKit
import UniformTypeIdentifiers

/// A file ready to send, already copied into this extension's own temp folder.
struct ShareItem: Identifiable { let id = UUID(); let url: URL; var name: String { url.lastPathComponent } }

enum ShareError: LocalizedError {
    case unreachable, oldHost, rejected(String), nothingToShare, timedOut
    var errorDescription: String? {
        switch self {
        case .unreachable: "Couldn't reach the Mac. Check Tailscale and that Mac Mirroring is running."
        case .oldHost: "Update Mac Mirroring on the Mac to receive shared files."
        case .rejected(let text): text
        case .nothingToShare: "Nothing here can be sent as a file."
        case .timedOut: "The Mac stopped responding. Try again."
        }
    }
}

/// Turns the share sheet's items into plain files. Runs in the extension, so it only copies
/// and never loads a whole file into memory.
enum ShareItems {
    static func prepare(_ providers: [NSItemProvider], into folder: URL) async throws -> [ShareItem] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var items: [ShareItem] = []
        for provider in providers {
            if let item = try await prepare(provider, into: folder) { items.append(item) }
        }
        guard !items.isEmpty else { throw ShareError.nothingToShare }
        return items
    }
    static func safeName(_ raw: String, fallback: String) -> String {
        var name = (raw as NSString).lastPathComponent
        name = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && $0 != "/" && $0 != "\\" })
        name = name.trimmingCharacters(in: .whitespaces)
        if name.isEmpty || name == "." || name == ".." { name = fallback }
        while name.utf8.count > 200 { name.removeLast() }
        return name
    }
    private static func uniqueURL(_ name: String, in folder: URL) -> URL {
        var target = folder.appendingPathComponent(name); var number = 2
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(base) \(number)" + (ext.isEmpty ? "" : ".\(ext)")); number += 1
        }
        return target
    }
    private static func prepare(_ provider: NSItemProvider, into folder: URL) async throws -> ShareItem? {
        if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) || !provider.hasItemConformingToTypeIdentifier(UTType.url.identifier),
           let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true && UTType($0)?.conforms(to: .directory) != true }) {
            return try await copyFile(provider, type: type, into: folder)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let value = try await provider.loadItem(forTypeIdentifier: UTType.url.identifier)
            guard let url = value as? URL else { return nil }
            let title = safeName(provider.suggestedName ?? url.host ?? "Link", fallback: "Link")
            let plist = try PropertyListSerialization.data(fromPropertyList: ["URL": url.absoluteString], format: .xml, options: 0)
            let target = uniqueURL(title + ".webloc", in: folder)
            try plist.write(to: target); return ShareItem(url: target)
        }
        if provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let value = try await provider.loadItem(forTypeIdentifier: UTType.plainText.identifier)
            guard let text = value as? String else { return nil }
            let target = uniqueURL(safeName(provider.suggestedName ?? "Shared text", fallback: "Shared text") + ".txt", in: folder)
            try Data(text.utf8).write(to: target); return ShareItem(url: target)
        }
        return nil
    }
    private static func copyFile(_ provider: NSItemProvider, type: String, into folder: URL) async throws -> ShareItem {
        try await withCheckedThrowingContinuation { continuation in
            _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else { continuation.resume(throwing: error ?? ShareError.nothingToShare); return }
                do {
                    var name = safeName(url.lastPathComponent, fallback: "Shared file")
                    if (name as NSString).pathExtension.isEmpty, let ext = UTType(type)?.preferredFilenameExtension { name += "." + ext }
                    let target = uniqueURL(name, in: folder)
                    // The provider's copy disappears when this closure returns.
                    try FileManager.default.copyItem(at: url, to: target)
                    continuation.resume(returning: ShareItem(url: target))
                } catch { continuation.resume(throwing: error) }
            }
        }
    }
}

/// One short-lived, PSK-authenticated "share-v1" connection to a Mac. No session, no display.
@MainActor final class ShareUploader: ObservableObject {
    enum Phase: Equatable { case idle, connecting, sending(String), done(Int), failed(String) }
    @Published var phase: Phase = .idle
    @Published var progress = 0.0
    private var link: RemoteLink?
    private var waiter: CheckedContinuation<Data, Error>?
    private var expectedType: UInt8 = 0
    private var acksLeft = 0
    private var waits = 0
    private var cancelled = false
    var replyTimeout = 30.0
    private static let batch = 4
    private static let chunk = FileInbox.chunkSize / 2

    func cancel() {
        cancelled = true
        finish(with: .failure(CancellationError()))
        link?.close("Share cancelled"); link = nil
    }
    func send(_ items: [ShareItem], to mac: SharedMac) async {
        phase = .connecting; progress = 0; cancelled = false
        do {
            try await connect(mac)
            SharedPairings.lastUsed = mac.address
            for (index, item) in items.enumerated() {
                try await upload(item, number: index, of: items.count)
            }
            phase = .done(items.count)
        } catch is CancellationError {
            phase = .idle
        } catch {
            phase = .failed(error.localizedDescription)
        }
        link?.close("Share finished"); link = nil
    }
    private func finish(with result: Result<Data, Error>) {
        guard let waiter else { return }
        self.waiter = nil
        switch result { case .success(let data): waiter.resume(returning: data); case .failure(let error): waiter.resume(throwing: error) }
    }
    private func wait(for type: UInt8, acks: Int = 1, timeout: Double? = nil, sending: () -> Void) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            waiter = continuation; expectedType = type; acksLeft = acks
            waits += 1; let this = waits
            sending()
            RemoteLink.queue.asyncAfter(deadline: .now() + (timeout ?? replyTimeout)) { [weak self] in
                Task { @MainActor in
                    guard let self, self.waits == this else { return } // a later wait has its own timer
                    self.finish(with: .failure(ShareError.timedOut))
                }
            }
        }
    }
    private func connect(_ mac: SharedMac) async throws {
        guard let port = NWEndpoint.Port(rawValue: mac.port) else { throw ShareError.unreachable }
        let link = RemoteLink(NWConnection(host: NWEndpoint.Host(mac.address), port: port, using: try RemoteLink.parameters(code: mac.secret)))
        self.link = link
        link.onPacket = { [weak self] type, data in
            Task { @MainActor in self?.received(type, data) }
        }
        link.onClose = { [weak self] _ in Task { @MainActor in
            guard let self, !self.cancelled else { return }
            self.finish(with: .failure(self.phase == .connecting ? ShareError.oldHost : ShareError.unreachable))
        } }
        link.onReady = { [weak link] in link?.send(108, Data("share-v1".utf8)) }
        _ = try await wait(for: 109, timeout: 10) { link.start() }
    }
    private func received(_ type: UInt8, _ data: Data) {
        guard waiter != nil, type == expectedType else { return }
        if type == 24 {
            if let reply = try? JSONDecoder().decode(FileReply.self, from: data), reply.state == "error" {
                finish(with: .failure(ShareError.rejected(reply.message))); return
            }
            acksLeft -= 1
            guard acksLeft == 0 else { return }
        }
        finish(with: .success(data))
    }
    private func upload(_ item: ShareItem, number: Int, of count: Int) async throws {
        guard let link else { throw ShareError.unreachable }
        let size = Int64(try item.url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        guard size <= FileInbox.maximumSize else { throw ShareError.rejected("Files must be 2 GB or smaller.") }
        phase = .sending(count > 1 ? "\(item.name) (\(number + 1) of \(count))" : item.name); progress = 0
        let id = UUID()
        let offer = try JSONEncoder().encode(FileOffer(id: id, name: item.name, size: size))
        _ = try await wait(for: 24) { RemoteLink.queue.async { link.send(21, offer) } }
        let file = try FileHandle(forReadingFrom: item.url); defer { try? file.close() }
        var hash = SHA256(); var sent: Int64 = 0
        while true {
            try Task.checkCancellation()
            var group: [Data] = []
            for _ in 0..<Self.batch {
                guard let bytes = try file.read(upToCount: Self.chunk), !bytes.isEmpty else { break }
                hash.update(data: bytes); sent += Int64(bytes.count); group.append(bytes)
            }
            guard !group.isEmpty else { break }
            _ = try await wait(for: 24, acks: group.count) { for bytes in group { RemoteLink.queue.async { link.send(22, bytes) } } }
            progress = size == 0 ? 1 : Double(sent) / Double(size)
        }
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let finish = try JSONEncoder().encode(FileFinish(id: id, sha256: digest))
        _ = try await wait(for: 24) { RemoteLink.queue.async { link.send(23, finish) } }
        progress = 1
    }
}
