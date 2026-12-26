import AppKit
import SwiftUI
import CryptoKit

@MainActor final class DropBoxController: ObservableObject {
    @Published var message = "Drag files here to copy them to your connected device"
    @Published var progress: Double = 0
    @Published var transferring = false
    private var panel: NSPanel?
    private weak var link: RemoteLink?
    private var task: Task<Void, Never>?
    private var waiter: CheckedContinuation<Void, Error>?
    private var expected = ""
    private var remainingAcknowledgments = 0
    // File packets share the desktop connection. Keep each packet small and
    // bound each batch to 512 KiB of unacknowledged data.
    private static let batchChunkCount = 4
    private static let batchChunkSize = FileInbox.chunkSize / 2
    private var transferID: UUID?
    private var timeout: Task<Void, Never>?
    private var generation = UUID()
    func show(link: RemoteLink, displayID: CGDirectDisplayID) {
        self.link = link
        if panel == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 360, height: 230),
                                styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.title = "Drop Box → Device"; panel.level = .floating
            panel.isReleasedWhenClosed = false; panel.hidesOnDeactivate = false
            panel.isMovableByWindowBackground = true
            panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
            panel.contentView = NSHostingView(rootView: DropBoxView(controller: self))
            if let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID }) {
                let rect = screen.visibleFrame
                panel.setFrameOrigin(NSPoint(x: rect.midX - 180, y: rect.midY - 115))
            } else { panel.center() }
            self.panel = panel
        }
        panel?.orderFrontRegardless()
    }
    /// Binds the session link without opening the Drop Box window (device-initiated sends).
    func attach(link: RemoteLink) { self.link = link }
    func cancelTransfer() {
        generation = UUID(); task?.cancel(); task = nil
        if let link { RemoteLink.queue.async { link.send(25, Data()) } }
        timeout?.cancel(); timeout = nil
        let waiter = self.waiter; self.waiter = nil
        waiter?.resume(throwing: CancellationError())
        transferID = nil; transferring = false; progress = 0; message = "Transfer cancelled"
    }
    func stop() {
        cancelTransfer()
        timeout?.cancel(); timeout = nil
        let waiter = self.waiter; self.waiter = nil
        waiter?.resume(throwing: CancellationError())
        transferID = nil; link = nil; panel?.orderOut(nil); panel = nil
        transferring = false; progress = 0; message = "Drag files here to copy them to your connected device"
    }
    func reply(_ reply: FileReply) {
        guard reply.id == transferID, let waiter else { return }
        guard reply.state == expected || reply.state == "error" else { return }
        if reply.state != "error" {
            remainingAcknowledgments -= 1
            guard remainingAcknowledgments == 0 else { return }
        }
        self.waiter = nil; timeout?.cancel(); timeout = nil
        if reply.state == "error" { waiter.resume(throwing: FileInbox.Failure.invalid(reply.message)) }
        else { waiter.resume() }
    }
    private func send(_ type: UInt8, _ data: Data, expecting state: String) async throws {
        try await sendBatch(type, [data], expecting: state)
    }

    private func sendBatch(_ type: UInt8, _ payloads: [Data], expecting state: String) async throws {
        try Task.checkCancellation()
        guard let link else { throw CancellationError() }
        try await withCheckedThrowingContinuation { continuation in
            waiter = continuation
            expected = state
            remainingAcknowledgments = payloads.count
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, let waiter = self.waiter else { return }
                self.waiter = nil; waiter.resume(throwing: FileInbox.Failure.invalid("Transfer timed out. Reconnect and retry."))
            }
            // Submit separately so pending audio and video work can interleave.
            for payload in payloads {
                RemoteLink.queue.async { link.send(type, payload) }
            }
        }
    }
    func drop(_ urls: [URL], finished: ((String?) -> Void)? = nil) -> Bool {
        guard link != nil, !transferring, !urls.isEmpty else { return false }
        transferring = true; let token = generation
        task = Task {
            do {
                for url in urls {
                    try Task.checkCancellation()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true else {
                        throw FileInbox.Failure.invalid("Drop regular files. Zip folders before sending.")
                    }
                    let size = Int64(values.fileSize ?? 0)
                    guard size <= FileInbox.maximumSize else { throw FileInbox.Failure.invalid("Files must be 2 GB or smaller.") }
                    let id = UUID(); transferID = id
                    message = "Sending \(url.lastPathComponent)…"; progress = 0
                    try await send(21, JSONEncoder().encode(FileOffer(id: id, name: url.lastPathComponent, size: size)), expecting: "ready")
                    let file = try FileHandle(forReadingFrom: url)
                    defer { try? file.close() }
                    var hash = SHA256(); var sent: Int64 = 0
                    while true {
                        try Task.checkCancellation()
                        var batch: [Data] = []
                        for _ in 0..<Self.batchChunkCount {
                            guard let bytes = try file.read(upToCount: Self.batchChunkSize),
                                  !bytes.isEmpty else { break }
                            hash.update(data: bytes)
                            sent += Int64(bytes.count)
                            batch.append(bytes)
                        }
                        guard !batch.isEmpty else { break }
                        try await sendBatch(22, batch, expecting: "chunk")
                        progress = size == 0 ? 1 : Double(sent) / Double(size)
                    }
                    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                    try await send(23, JSONEncoder().encode(FileFinish(id: id, sha256: digest)), expecting: "complete")
                    message = "Saved \(url.lastPathComponent) on the connected device"; progress = 1
                }
                finished?(nil)
            } catch {
                finished?(error.localizedDescription)
                guard generation == token else { return }
                if let link { RemoteLink.queue.async { link.send(25, Data()) } }
                message = error is CancellationError ? "Transfer cancelled" : error.localizedDescription
            }
            guard generation == token else { return }
            transferring = false; transferID = nil; task = nil
        }
        return true
    }
}

private struct DropBoxView: View {
    @ObservedObject var controller: DropBoxController
    @State private var targeted = false
    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "tray.and.arrow.down.fill").font(.system(size: 38)).foregroundStyle(.tint)
            Text(controller.transferring ? "Copying to Device" : "Drop files to Device").font(.title3.bold())
            Text(controller.message).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).lineLimit(3)
            if controller.transferring {
                ProgressView(value: controller.progress)
                Button("Cancel Transfer") { controller.cancelTransfer() }
            }
        }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(targeted ? Color.accentColor.opacity(0.14) : Color(nsColor: .windowBackgroundColor))
        .dropDestination(for: URL.self) { urls, _ in controller.drop(urls) } isTargeted: { targeted = $0 }
    }
}

/// Notices files being dragged on this Mac with the remote pointer, so the viewer can carry them out.
/// Only items from the latest drag can be asked for.
@MainActor final class DragOutWatcher {
    private let board = NSPasteboard(name: .drag)
    private var task: Task<Void, Never>?
    private var id = UUID()
    private var urls: [URL] = []

    func buttonDown(report: @escaping (RemoteDrag) -> Void) {
        task?.cancel()
        let before = board.changeCount
        task = Task { [weak self] in
            // A drag starts within moments of the press moving; give up after two minutes.
            for _ in 0..<2400 {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
                guard let self else { return }
                guard self.board.changeCount != before else { continue }
                let found = self.board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
                guard !found.isEmpty, found.count <= 100 else { continue }
                self.id = UUID(); self.urls = found
                report(RemoteDrag(id: self.id, items: found.map(Self.item)))
                return
            }
        }
    }
    func buttonUp() { task?.cancel(); task = nil }
    func reset() { buttonUp(); urls = [] }

    private static func item(_ url: URL) -> RemoteDrag.Item {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        return RemoteDrag.Item(name: url.lastPathComponent, folder: values?.isDirectory == true,
                               size: Int64(values?.fileSize ?? 0))
    }

    /// The file to send for an item. Folders are zipped into a temporary directory the caller removes.
    func file(for fetch: RemoteDragFetch) async -> (url: URL, temporary: URL?)? {
        guard fetch.id == id, urls.indices.contains(fetch.index) else { return nil }
        let source = urls[fetch.index]
        guard Self.item(source).folder else { return (source, nil) }
        return await Task.detached(priority: .userInitiated) {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DragOut-" + UUID().uuidString, isDirectory: true)
            guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil else { return nil }
            let zip = directory.appendingPathComponent(source.lastPathComponent + ".zip")
            let tool = Process()
            tool.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            tool.arguments = ["-c", "-k", "--sequesterRsrc", "--keepParent", source.path, zip.path]
            do { try tool.run(); tool.waitUntilExit() } catch { try? FileManager.default.removeItem(at: directory); return nil }
            guard tool.terminationStatus == 0 else { try? FileManager.default.removeItem(at: directory); return nil }
            return (zip, directory)
        }.value
    }
}
