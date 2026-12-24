import UIKit
import SwiftUI
import Intents

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        let macs = SharedPairings.load()
        let tapped = ShareSuggestions.target(in: extensionContext?.intent, among: macs)
        let model = ShareModel(providers: providers, autoSend: tapped) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        } cancel: { [weak self] in
            self?.extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
        }
        let host = UIHostingController(rootView: ShareView(model: model))
        addChild(host); host.view.frame = view.bounds; host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view); host.didMove(toParent: self)
    }
}

@MainActor final class ShareModel: ObservableObject {
    let macs = SharedPairings.load()
    @Published var preparing = true
    @Published var prepareError: String?
    let uploader = ShareUploader()
    private var items: [ShareItem] = []
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-" + UUID().uuidString, isDirectory: true)
    let finished: () -> Void, cancelled: () -> Void
    init(providers: [NSItemProvider], autoSend: SharedMac? = nil, finished: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.finished = finished; self.cancelled = cancel
        Task {
            do { items = try await ShareItems.prepare(providers, into: folder) }
            catch { prepareError = error.localizedDescription }
            preparing = false
            // A Mac tile was tapped in the share sheet: send straight away, no second step.
            if prepareError == nil, let autoSend { send(to: autoSend) }
        }
    }
    var summary: String { items.count == 1 ? (items.first?.name ?? "") : "\(items.count) items" }
    func send(to mac: SharedMac) {
        Task {
            await uploader.send(items, to: mac)
            ShareSuggestions.donate([mac])
            if case .done = uploader.phase {
                try? await Task.sleep(for: .seconds(1.2)); cleanUp(); finished()
            }
        }
    }
    func cancel() { uploader.cancel(); cleanUp(); cancelled() }
    private func cleanUp() { try? FileManager.default.removeItem(at: folder) }
}

struct ShareView: View {
    @ObservedObject var model: ShareModel
    @ObservedObject var uploader: ShareUploader
    init(model: ShareModel) { self.model = model; self.uploader = model.uploader }
    var body: some View {
        NavigationStack {
            content.navigationTitle("Send to Mac").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { model.cancel() } } }
        }
    }
    @ViewBuilder private var content: some View {
        if model.preparing {
            ProgressView("Preparing…").frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = model.prepareError {
            message("exclamationmark.triangle", error)
        } else {
            switch uploader.phase {
            case .idle: list
            case .connecting: ProgressView("Connecting…").frame(maxWidth: .infinity, maxHeight: .infinity)
            case .sending(let name):
                VStack(spacing: 14) {
                    Text(name).font(.headline).lineLimit(2).multilineTextAlignment(.center)
                    ProgressView(value: uploader.progress)
                }.padding(28).frame(maxHeight: .infinity)
            case .done: message("checkmark.circle.fill", "Saved to Downloads → Mac Mirroring")
            case .failed(let text):
                VStack(spacing: 16) {
                    message("exclamationmark.triangle", text)
                    Button("Choose a Mac") { uploader.phase = .idle }.buttonStyle(.borderedProminent)
                }
            }
        }
    }
    private var list: some View {
        Group {
            if model.macs.isEmpty {
                message("macbook.slash", "No paired Macs. Open Mac Mirroring and pair a Mac first.")
            } else {
                List {
                    Section(model.summary) {
                        ForEach(model.macs) { mac in
                            Button { model.send(to: mac) } label: {
                                Label(mac.name.isEmpty ? mac.address : mac.name, systemImage: "desktopcomputer")
                            }
                        }
                    }
                }
            }
        }
    }
    private func message(_ symbol: String, _ text: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 44)).foregroundStyle(.tint)
            Text(text).multilineTextAlignment(.center).foregroundStyle(.secondary)
        }.padding(28).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
