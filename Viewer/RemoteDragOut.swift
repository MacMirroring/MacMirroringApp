import AppKit
import UniformTypeIdentifiers

/// The files of one drag on the remote Mac, copied here one at a time so they can be dropped anywhere.
@MainActor final class RemoteDragOut: NSObject, NSFilePromiseProviderDelegate {
    let drag: RemoteDrag
    private let request: (RemoteDragOut, Int) -> Void
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ViewerDragOut-" + UUID().uuidString, isDirectory: true)
    private var ready: [Int: URL] = [:]
    private var waiting: [Int: [(Result<URL, Error>) -> Void]] = [:]
    private var queue: [Int] = []
    private var current: Int?

    init(_ drag: RemoteDrag, request: @escaping (RemoteDragOut, Int) -> Void) {
        self.drag = drag; self.request = request
    }

    /// Small plain files are copied as soon as the drag starts, so apps that take only real files accept them.
    func prefetch() {
        guard !drag.items.contains(where: \.folder), drag.items.reduce(0, { $0 + $1.size }) <= 50 * 1024 * 1024 else { return }
        drag.items.indices.forEach { enqueue($0) }
    }

    /// What goes on this Mac's drag: the copied files if they are all here, otherwise promises of them.
    func draggingItems(at point: CGPoint) -> [NSDraggingItem] {
        drag.items.enumerated().map { index, item in
            let type = item.folder ? UTType.folder : UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data
            let writer: NSPasteboardWriting
            if ready.count == drag.items.count, let url = ready[index] { writer = url as NSURL }
            else {
                let promise = NSFilePromiseProvider(fileType: type.identifier, delegate: self)
                // The delegate is weak; this is what keeps the drag alive until the drop.
                promise.userInfo = Promised(owner: self, index: index)
                writer = promise
            }
            let dragged = NSDraggingItem(pasteboardWriter: writer)
            let offset = CGFloat(min(index, 4)) * 6
            dragged.setDraggingFrame(CGRect(x: point.x - 32 + offset, y: point.y - 32 + offset, width: 64, height: 64),
                                     contents: NSWorkspace.shared.icon(for: type))
            return dragged
        }
    }

    private final class Promised: NSObject {
        let owner: RemoteDragOut, index: Int
        init(owner: RemoteDragOut, index: Int) { self.owner = owner; self.index = index }
    }

    private func name(_ index: Int) -> String {
        let name = (drag.items[index].name as NSString).lastPathComponent
        return ["", ".", "..", "/"].contains(name) ? "File" : name
    }

    private func enqueue(_ index: Int) {
        guard ready[index] == nil, current != index, !queue.contains(index) else { return }
        queue.append(index); next()
    }
    private func next() {
        guard current == nil, !queue.isEmpty else { return }
        let index = queue.removeFirst()
        current = index
        request(self, index)
    }

    /// The transfer of the requested item landed at `file`.
    func received(_ file: URL) {
        guard let index = current else { return }
        let folder = drag.items[index].folder
        let target = directory.appendingPathComponent("\(index)", isDirectory: true)
        let result = target.appendingPathComponent(name(index))
        Task {
            let stored = await Task.detached(priority: .userInitiated) { () -> Bool in
                let files = FileManager.default
                guard (try? files.createDirectory(at: target, withIntermediateDirectories: true)) != nil else { return false }
                if !folder { return (try? files.moveItem(at: file, to: result)) != nil }
                let tool = Process()
                tool.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                tool.arguments = ["-x", "-k", file.path, target.path]
                do { try tool.run(); tool.waitUntilExit() } catch { return false }
                try? files.removeItem(at: file)
                return tool.terminationStatus == 0 && files.fileExists(atPath: result.path)
            }.value
            finish(index, stored ? .success(result) : .failure(CocoaError(.fileWriteUnknown)))
        }
    }
    func failed(_ message: String) {
        guard let index = current else { return }
        finish(index, .failure(NSError(domain: "com.macmirroring.viewer", code: 2, userInfo: [NSLocalizedDescriptionKey: message])))
    }
    private func finish(_ index: Int, _ result: Result<URL, Error>) {
        if case .success(let url) = result { ready[index] = url }
        current = nil
        waiting.removeValue(forKey: index)?.forEach { $0(result) }
        next()
    }

    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        MainActor.assumeIsolated { (provider.userInfo as? Promised).map { name($0.index) } ?? "File" }
    }
    nonisolated func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { .main }
    nonisolated func filePromiseProvider(_ provider: NSFilePromiseProvider, writePromiseTo url: URL,
                                         completionHandler: @escaping (Error?) -> Void) {
        MainActor.assumeIsolated {
            guard let index = (provider.userInfo as? Promised)?.index else { completionHandler(CocoaError(.fileNoSuchFile)); return }
            let deliver: (Result<URL, Error>) -> Void = { result in
                do { try FileManager.default.copyItem(at: result.get(), to: url); completionHandler(nil) }
                catch { completionHandler(error) }
            }
            if let file = ready[index] { deliver(.success(file)); return }
            waiting[index, default: []].append(deliver)
            enqueue(index)
        }
    }
}
