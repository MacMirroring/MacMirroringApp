import AVFoundation
import SwiftUI

struct DesktopQRScanner: View {
    var onPair: (MacPairingQR) -> Void
    @StateObject private var scanner = DesktopQRCamera()
    var body: some View {
        VStack {
            CameraPreview(session: scanner.session).frame(width: 380, height: 250)
                .background(.black, in: RoundedRectangle(cornerRadius: 8))
            Text(scanner.status).foregroundStyle(.secondary)
        }
        .onAppear { scanner.start(onPair: onPair) }
        .onDisappear { scanner.stop() }
    }
}

private struct CameraPreview: NSViewRepresentable {
    var session: AVCaptureSession
    func makeNSView(context: Context) -> Preview { Preview(session: session) }
    func updateNSView(_ view: Preview, context: Context) {}
    final class Preview: NSView {
        private let preview: AVCaptureVideoPreviewLayer
        init(session: AVCaptureSession) {
            preview = AVCaptureVideoPreviewLayer(session: session)
            super.init(frame: .zero)
            wantsLayer = true
            preview.videoGravity = .resizeAspectFill
            layer?.masksToBounds = true
            layer?.addSublayer(preview)
        }
        required init?(coder: NSCoder) { nil }
        override func layout() { super.layout(); preview.frame = bounds }
    }
}

private final class DesktopQRCamera: NSObject, ObservableObject, AVCaptureMetadataOutputObjectsDelegate {
    let session = AVCaptureSession()
    @Published private(set) var status = "Point your camera at the Mac’s pairing QR code."
    private let queue = DispatchQueue(label: "com.macmirroring.viewer.camera")
    private var generation = UUID()
    private var found: ((MacPairingQR) -> Void)?

    func start(onPair: @escaping (MacPairingQR) -> Void) {
        let token = UUID()
        generation = token; found = onPair
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                guard granted else { self.status = "Allow Camera access in System Settings, or choose a QR image."; return }
                self.queue.async { self.configure(token: token) }
            }
        }
    }

    private func configure(token: UUID) {
        if !session.inputs.isEmpty { session.startRunning(); return }
        guard let camera = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: camera) else {
            fail(token, "No camera is available. Choose a QR image instead."); return
        }
        let output = AVCaptureMetadataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else {
            fail(token, "Could not start QR scanning. Choose a QR image instead."); return
        }
        session.beginConfiguration()
        session.addInput(input); session.addOutput(output)
        if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
        output.setMetadataObjectsDelegate(self, queue: .main)
        session.commitConfiguration()
        session.startRunning()
    }

    private func fail(_ token: UUID, _ message: String) {
        DispatchQueue.main.async { [weak self] in
            if self?.generation == token { self?.status = message }
        }
    }

    func stop() {
        generation = UUID(); found = nil
        let session = self.session
        queue.async { session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        let pairs = metadataObjects.compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
            .compactMap { MacPairingQR(scanned: $0) }
        guard pairs.count == 1, let pair = pairs.first, let callback = found else { return }
        stop()
        callback(pair)
    }
}
