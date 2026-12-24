import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
import CryptoKit

/// Only URLs explicitly selected in the system picker. No Photo Library APIs or permission requests.
struct SelectedDropMedia: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .image) { try copy($0.file) }
        FileRepresentation(importedContentType: .movie) { try copy($0.file) }
    }

    private static func copy(_ file: URL) throws -> Self {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("DropMedia-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(file.lastPathComponent)
        do { try FileManager.default.copyItem(at: file, to: target) }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
        return Self(url: target)
    }
}

@MainActor final class MacFileUpload: ObservableObject {
    @Published var busy = false
    @Published var preparing = false
    @Published var progress = 0.0
    @Published var message = "Choose files, photos, or videos to send to your Mac."
    private var link: RemoteLink?
    private var task: Task<Void, Never>?
    private var preparation: Task<Void, Never>?
    private var waiter: CheckedContinuation<FileReply, Error>?
    private var timeout: Task<Void, Never>?
    private var expected = ""
    private var id: UUID?
    private var generation = UUID()
    func bind(_ link: RemoteLink) { stop(); self.link = link; message = "Choose files, photos, or videos to send to your Mac." }
    func stop() { cancel(); link = nil }
    func cancel() {
        generation = UUID(); preparation?.cancel(); preparation = nil; preparing = false
        task?.cancel(); task = nil; timeout?.cancel(); timeout = nil
        let pending = waiter; waiter = nil; pending?.resume(throwing: CancellationError())
        if let link, id != nil { RemoteLink.queue.async { link.send(25, Data()) } }
        id = nil; busy = false; progress = 0; message = "Transfer cancelled."
    }
    /// The session owns media export and upload, independently of the panel's lifetime.
    func sendPhotos(_ items: [PhotosPickerItem], paste: Bool = false) {
        guard link != nil, !busy, !preparing, !items.isEmpty else { return }
        preparing = true; message = "Preparing selected media…"
        let token = generation
        preparation = Task { [weak self] in
            guard let self else { return }
            var owned: URL?
            defer {
                if let owned { try? FileManager.default.removeItem(at: owned.deletingLastPathComponent()) }
                if generation == token { preparing = false; preparation = nil }
            }
            do {
                for item in items {
                    try Task.checkCancellation()
                    guard generation == token else { throw CancellationError() }
                    message = "Preparing selected item…"
                    guard let file = try await item.loadTransferable(type: SelectedDropMedia.self) else {
                        throw FileInbox.Failure.invalid("This photo or video could not be exported.")
                    }
                    owned = file.url
                    try Task.checkCancellation()
                    guard generation == token, sendFiles([file.url], paste: paste) else { throw CancellationError() }
                    while busy { try await Task.sleep(for: .milliseconds(100)) }
                    try Task.checkCancellation()
                    guard generation == token else { throw CancellationError() }
                    if progress != 1 { throw FileInbox.Failure.invalid(message) }
                    try? FileManager.default.removeItem(at: file.url.deletingLastPathComponent())
                    owned = nil
                }
            } catch {
                if generation == token, !(error is CancellationError) { message = error.localizedDescription }
            }
        }
    }
    func reply(_ reply: FileReply) {
        let finished = expected == "complete" && ["pasteSent", "savedWithoutPaste"].contains(reply.state)
        guard reply.id == id, reply.state == expected || reply.state == "error" || finished, let pending = waiter else { return }
        waiter = nil; timeout?.cancel(); timeout = nil
        if reply.state == "error" { pending.resume(throwing: FileInbox.Failure.invalid(reply.message)) }
        else { pending.resume(returning: reply) }
    }
    private func send(_ type: UInt8, _ data: Data, expecting: String) async throws -> FileReply {
        try Task.checkCancellation()
        guard let link else { throw CancellationError() }
        return try await withCheckedThrowingContinuation { pending in
            waiter = pending; expected = expecting
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, let pending = self.waiter else { return }
                self.waiter = nil; pending.resume(throwing: FileInbox.Failure.invalid("Transfer timed out. Reconnect and retry."))
            }
            RemoteLink.queue.async { link.send(type, data) }
        }
    }
    @discardableResult func sendFiles(_ urls: [URL], paste: Bool = false, removing directory: URL? = nil) -> Bool {
        guard link != nil, !busy, !urls.isEmpty else {
            if let directory { try? FileManager.default.removeItem(at: directory) }
            return false
        }
        busy = true; progress = 0; let token = generation
        task = Task { [weak self] in
            defer { if let directory { try? FileManager.default.removeItem(at: directory) } }
            guard let self else { return }
            do {
                for url in urls {
                    try Task.checkCancellation()
                    let access = url.startAccessingSecurityScopedResource()
                    defer { if access { url.stopAccessingSecurityScopedResource() } }
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    guard values.isRegularFile == true, values.isSymbolicLink != true, let bytes = values.fileSize,
                          bytes >= 0, Int64(bytes) <= FileInbox.maximumSize else {
                        throw FileInbox.Failure.invalid("Choose regular files up to 2 GB. Zip folders before sending.")
                    }
                    let transfer = UUID(); id = transfer; progress = 0; message = "Sending \(url.lastPathComponent)…"
                    _ = try await send(21, JSONEncoder().encode(FileOffer(id: transfer, name: url.lastPathComponent, size: Int64(bytes))), expecting: "ready")
                    let file = try FileHandle(forReadingFrom: url); defer { try? file.close() }
                    var hash = SHA256(); var sent: Int64 = 0
                    while let chunk = try file.read(upToCount: FileInbox.chunkSize), !chunk.isEmpty {
                        try Task.checkCancellation(); hash.update(data: chunk); sent += Int64(chunk.count)
                        _ = try await send(22, chunk, expecting: "chunk")
                        progress = bytes == 0 ? 1 : Double(sent) / Double(bytes)
                    }
                    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                    let result = try await send(23, JSONEncoder().encode(FileFinish(id: transfer, sha256: digest, pasteOnMac: paste ? true : nil)), expecting: "complete")
                    progress = 1
                    switch result.state {
                    case "pasteSent": message = "Sent Paste to the focused Mac app."
                    case "savedWithoutPaste": message = "Saved \(result.message) to Downloads → Mac Mirroring. Paste was unavailable."
                    default: message = "Saved \(result.message) to Downloads → Mac Mirroring on your Mac."
                    }
                }
            } catch {
                guard generation == token else { return }
                if let link { RemoteLink.queue.async { link.send(25, Data()) } }
                message = error is CancellationError ? "Transfer cancelled." : error.localizedDescription
            }
            guard generation == token else { return }
            busy = false; id = nil; task = nil
        }
        return true
    }
}

#if !os(macOS)
struct DropBoxPanel: View {
    @ObservedObject var client: ClientModel
    @ObservedObject var upload: MacFileUpload
    @State private var showFiles = false
    @State private var paste = false
    private var pasteSelected: Bool { paste && client.dropPasteAvailable }
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    private var occupied: Bool { upload.busy || upload.preparing }
    var body: some View {
        ScrollView {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Drop Box").font(.title2.bold())
                    Text("Send to your Mac").font(.subheadline).foregroundStyle(.secondary)
                }
                Spacer()
                Button { client.dropBoxPanelVisible = false } label: {
                    Image(systemName: "xmark").font(.body.weight(.semibold)).frame(width: 36, height: 36)
                }.buttonStyle(.plain).background(.quaternary, in: Circle()).accessibilityLabel("Close Drop Box")
            }
            if client.dropPasteAvailable {
                Toggle("Paste in Mac App", isOn: $paste)
                    .disabled(occupied)
                if pasteSelected {
                    Text("Select the destination on the Mac before choosing an item.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            VStack(spacing: 12) {
                Button { showFiles = true } label: { Label("Choose Files", systemImage: "folder").frame(maxWidth: .infinity).padding(.vertical, 7) }
                    .buttonStyle(.borderedProminent).disabled(occupied || !client.uploadsAvailable)
                Button { client.dropPasteSelected = pasteSelected; client.dropPhotosPickerVisible = true } label: {
                    Label("Choose Photos", systemImage: "photo.on.rectangle").frame(maxWidth: .infinity).padding(.vertical, 7)
                }.buttonStyle(.bordered).disabled(occupied || !client.uploadsAvailable)
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    Button {
                        client.dropPasteSelected = pasteSelected
                        client.dropCameraVisible = true
                    } label: {
                        Label("Camera", systemImage: "camera").frame(maxWidth: .infinity).padding(.vertical, 7)
                    }.buttonStyle(.bordered).disabled(occupied || !client.uploadsAvailable)
                }
            }.controlSize(.large)
            Label("Only the photos and videos you select are shared.", systemImage: "lock.shield")
                .font(.footnote).foregroundStyle(.secondary)
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                if occupied { ProgressView(value: upload.preparing && !upload.busy ? nil : upload.progress) }
                Text(client.uploadsAvailable ? upload.message : "Update your Mac helper to send files to it.")
                    .font(.subheadline).textSelection(.enabled)
                if occupied {
                    Button("Cancel", role: .cancel) { upload.cancel() }
                }
            }
            Divider()
            if client.finderSendAvailable {
                Button { client.sendMacSelectionToDevice() } label: {
                    Label(UIDevice.current.userInterfaceIdiom == .phone ? "Send to iPhone" : "Send to iPad", systemImage: "arrow.down.circle")
                        .frame(maxWidth: .infinity).padding(.vertical, 7)
                }.buttonStyle(.borderedProminent)
                Text("Sends the files selected in Finder on your Mac straight to Files.")
                    .font(.footnote).foregroundStyle(.secondary)
                if !client.fileStatus.isEmpty { Text(client.fileStatus).font(.subheadline) }
            }
            Button { client.showMacDropBox() } label: { Label("Receive from Mac…", systemImage: "tray.and.arrow.down") }
                .disabled(!client.filesAvailable)
            Text("Sent items are saved in Downloads → Mac Mirroring. You can close this panel while sending. Existing files aren’t replaced.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(24)
        }
        .frame(width: 350)
        .background { panelBackground }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: !pasteSelected) { result in
            switch result {
            case .success(let urls): _ = upload.sendFiles(urls, paste: pasteSelected)
            case .failure(let error): upload.message = error.localizedDescription
            }
        }

    }
    @ViewBuilder private var panelBackground: some View {
        if reduceTransparency { RoundedRectangle(cornerRadius: 28).fill(Color(uiColor: .secondarySystemBackground)) }
        else if #available(iOS 26, *) { RoundedRectangle(cornerRadius: 28).fill(.clear).glassEffect(.regular, in: RoundedRectangle(cornerRadius: 28)) }
        else { RoundedRectangle(cornerRadius: 28).fill(.regularMaterial) }
    }
}

/// One native form sheet, like the document importer. Inline Photos content avoids
/// stacking a second system picker presentation over our own glass animation.
struct DropPhotoPickerSheet: View {
    @ObservedObject var upload: MacFileUpload
    var paste = false
    @State private var selection: [PhotosPickerItem] = []
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            PhotosPicker(selection: $selection, maxSelectionCount: paste ? 1 : 10, selectionBehavior: .continuousAndOrdered, matching: .any(of: [.images, .videos]),
                         preferredItemEncoding: .current) { EmptyView() }
                .photosPickerStyle(.inline)
                .photosPickerAccessoryVisibility(.hidden, edges: .bottom)
                .navigationTitle("Photos")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(selection.isEmpty ? "Send" : "Send (\(selection.count))") {
                            upload.sendPhotos(selection, paste: paste)
                            dismiss()
                        }.disabled(selection.isEmpty || upload.busy || upload.preparing)
                    }
                }
        }
        .frame(idealWidth: 640, idealHeight: 720)
    }
}

struct DropCamera: UIViewControllerRepresentable {
    let finish: (UIImage?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }
    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.cameraCaptureMode = .photo
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}
    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let finish: (UIImage?) -> Void
        init(finish: @escaping (UIImage?) -> Void) { self.finish = finish }
        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { finish(nil) }
        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            finish(info[.originalImage] as? UIImage)
        }
    }
}
#endif
