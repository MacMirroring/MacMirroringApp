import SwiftUI
import UIKit

struct TechnicalDetailsView: View {
    @ObservedObject var client: ClientModel
    private func value(_ number: Double?, suffix: String, digits: Int = 1) -> String {
        guard let number, number.isFinite else { return "Measuring…" }
        return String(format: "%.*f %@", digits, number, suffix)
    }
    private func bytes(_ count: UInt64) -> String { ByteCountFormatter.string(fromByteCount: Int64(min(count, UInt64(Int64.max))), countStyle: .memory) }
    var body: some View {
        NavigationStack {
            Form {
                Section("Connection · measured") {
                    if let started = client.connectionStarted { LabeledContent("Session duration") { Text(started, style: .timer).monospacedDigit() } }
                    LabeledContent("Control round-trip", value: value(client.roundTripMilliseconds, suffix: "ms"))
                    LabeledContent("Audio round-trip", value: value(client.audioRoundTripMilliseconds, suffix: "ms"))
                    LabeledContent("Receiving", value: value(client.trafficInMbps, suffix: "Mb/s", digits: 2))
                    LabeledContent("Sending", value: value(client.trafficOutMbps, suffix: "Mb/s", digits: 2))
                    LabeledContent("Received this session", value: bytes(client.totalReceivedBytes))
                    LabeledContent("Sent this session", value: bytes(client.totalSentBytes))
                    LabeledContent("iPad network path", value: client.connectionPath)
                    LabeledContent("Mac address", value: client.address)
                    LabeledContent("Encryption", value: "TLS 1.2 · PSK · AES-128-GCM")
                    Text("Round-trip is an app-level echo, smoothed over recent samples; it is not one-way or input-to-screen latency. Traffic counts include app framing, excluding TLS/TCP/VPN overhead. These are traffic rates, not a speed test. Tailscale direct-versus-relay routing is not exposed by Network.framework.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Video · measured") {
                    LabeledContent("Frames received", value: value(client.receivedFPS, suffix: "fps"))
                    LabeledContent("Frames submitted to display", value: value(client.submittedFPS, suffix: "fps"))
                    LabeledContent("Mac encoded frame rate", value: value(client.encodedFPS, suffix: "fps"))
                    if let performance = client.hostPerformance {
                        LabeledContent("Last encode + packet preparation", value: value(performance.encodeMilliseconds, suffix: "ms"))
                        LabeledContent("Frames skipped before encoding", value: String(performance.skippedFrames))
                        if let bitrate = performance.currentBitrate { LabeledContent("Current video bitrate", value: value(Double(bitrate) / 1_000_000, suffix: "Mb/s")) }
                        if let tier = performance.frameRateTier { LabeledContent("Capture frame-rate tier", value: "\(tier) fps") }
                        if let pressure = performance.deliveryPressure { LabeledContent("Delivery pressure", value: value(pressure, suffix: "ms")) }
                        if let baseline = performance.videoDeliveryBaseline { LabeledContent("Best app-delivery round trip", value: value(baseline, suffix: "ms")) }
                        if let bytes = performance.unacknowledgedVideoBytes { LabeledContent("Unacknowledged video", value: "\(bytes / 1024) KB") }
                        if let keyframes = performance.forcedKeyframes { LabeledContent("Keyframes requested", value: String(keyframes)) }
                        LabeledContent("Frames dropped on the iPad to catch up", value: String(client.video?.catchUpSkips ?? 0))
                    }
                    Text("Submitted frames are not a measured panel refresh rate. Still desktops may deliver fewer frames; no synthetic FPS or picture-quality score is shown.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Video · configuration") {
                    if let config = client.hostConfiguration {
                        LabeledContent("Stream pixels", value: "\(config.width) × \(config.height)")
                        LabeledContent("Mac logical display", value: "\(config.logicalWidth) × \(config.logicalHeight)")
                        LabeledContent("Target frame rate", value: "\(config.targetFPS) fps")
                        LabeledContent("Target video bitrate", value: value(Double(config.targetBitrate) / 1_000_000, suffix: "Mb/s"))
                        if let mode = config.mode { LabeledContent("Video mode", value: mode) }
                        LabeledContent("Encoder", value: config.hardwareEncoder)
                        LabeledContent("Encoder identifier", value: config.encoderID)
                    } else { Text("Waiting for updated Mac stream configuration") }
                    LabeledContent("Image codec", value: "H.264 · Main profile · 8-bit 4:2:0")
                    LabeledContent("Frame reordering", value: "Disabled")
                    LabeledContent("Capture engine", value: "ScreenCaptureKit")
                    LabeledContent("Encoding engine", value: "VideoToolbox")
                    LabeledContent("Presentation / decoding", value: "AVFoundation sample-buffer display")
                    Text("H.264 is lossy. Target bitrate is an encoder setting, not achieved throughput. The display layer's decoder hardware backend and a visual fidelity score are not exposed here.").font(.caption).foregroundStyle(.secondary)
                }
                Section("Audio · measured and configured") {
                    Text(client.audioLaneStatus)
                    Text(client.audioCaptureStatus).font(.caption)
                    Text(client.audioPlaybackStatus).font(.caption)
                    if let audio = client.audioPlaybackReport {
                        LabeledContent("Current startup reserve", value: value(audio.targetMilliseconds, suffix: "ms"))
                        LabeledContent("Received format", value: audio.codec)
                        LabeledContent("Scheduled audio", value: value(audio.queuedMilliseconds, suffix: "ms"))
                        LabeledContent("Reported output latency", value: value(audio.outputMilliseconds, suffix: "ms"))
                        LabeledContent("Actual I/O buffer", value: value(audio.ioMilliseconds, suffix: "ms"))
                        LabeledContent("Buffer empty events", value: String(audio.underruns))
                        LabeledContent("Backlog resets", value: String(audio.resets))
                    }
                    LabeledContent("Sample rate / channels", value: "48 kHz · Stereo")
                    LabeledContent("Dedicated audio format", value: "PCM signed 16-bit little-endian")
                    LabeledContent("Audio payload rate", value: "1.536 Mb/s (16-bit); 3.072 Mb/s Float32 fallback")
                    LabeledContent("Audio playback engine", value: "AVAudioEngine / AVAudioPlayerNode")
                    LabeledContent("Buffer targets", value: "60–150 ms adaptive startup · 200 ms dedicated sender budget · 300–350 ms playback safety limit")
                    Text("No compression codec lookahead. A 10 ms I/O buffer is requested; actual hardware may differ. One native callback may exceed a buffer budget. Buffer depth and reported hardware latency are separate from network/end-to-end delay. Bluetooth can add latency. Buffer-empty events include stream endings, not only audible glitches.").font(.caption).foregroundStyle(.secondary)
                }
                deviceSection("iPad hardware", device: client.localDeviceDiagnostics, process: client.localPerformance)
                if let host = client.hostConfiguration { deviceSection("Mac hardware", device: host.device, process: client.hostPerformance?.process) }
                Section("Input & display state") {
                    LabeledContent("Hardware keyboard", value: client.keyboardConnected ? "Detected" : "Not observed")
                    LabeledContent("Pointer lock", value: client.lockGranted ? "Granted" : client.lockRequested ? "Requested" : "Off")
                    LabeledContent("Pencil mode", value: client.pencilMode ? "On" : "Off")
                    LabeledContent("Picture in Picture", value: client.pipStatus)
                    if let screen = client.video?.window?.windowScene?.screen {
                        LabeledContent("iPad panel maximum", value: "\(screen.maximumFramesPerSecond) Hz")
                    }
                }
            }.navigationTitle("Connection Details")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Copy") { UIPasteboard.general.string = copyText } }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { client.technicalDetailsVisible = false } }
            }
        }.presentationDetents([.large])
    }
    private func deviceSection(_ title: String, device: DeviceDiagnostics, process: ProcessDiagnostics?) -> some View {
        Section(title) {
            LabeledContent("App version", value: device.appVersion)
            LabeledContent("Hardware identifier", value: device.model)
            LabeledContent("Processor", value: device.processor)
            LabeledContent("Available Metal GPU", value: device.gpu)
            LabeledContent("Active CPU cores", value: String(device.cores))
            LabeledContent("Physical RAM", value: bytes(device.physicalMemory))
            LabeledContent("Operating system", value: device.os)
            if let process {
                LabeledContent("App CPU", value: value(process.cpuPercent, suffix: "% of one core"))
                LabeledContent("App resident RAM", value: process.residentBytes > 0 ? bytes(process.residentBytes) : "Unavailable")
                LabeledContent("Thermal state", value: process.thermal)
                LabeledContent("Low power mode", value: process.lowPower ? "On" : "Off")
            }
            Text("CPU/RAM describe the app process, not whole-device utilization. CPU may exceed 100% across cores. The listed GPU is available hardware, not proof of the decoder's selected backend.").font(.caption).foregroundStyle(.secondary)
        }
    }
    private var copyText: String {
        var lines = ["Mac Mirroring connection diagnostics", "Control RTT: \(value(client.roundTripMilliseconds, suffix: "ms"))", "Audio RTT: \(value(client.audioRoundTripMilliseconds, suffix: "ms"))",
            "Traffic in/out: \(value(client.trafficInMbps, suffix: "Mb/s")) / \(value(client.trafficOutMbps, suffix: "Mb/s"))",
            "Received/sent: \(bytes(client.totalReceivedBytes)) / \(bytes(client.totalSentBytes))", "Path: \(client.connectionPath)",
            "Video received/submitted: \(value(client.receivedFPS, suffix: "fps")) / \(value(client.submittedFPS, suffix: "fps"))",
            "Video codec: H.264 Main, 8-bit 4:2:0; hardware VideoToolbox encoding required", client.audioLaneStatus, client.audioCaptureStatus, client.audioPlaybackStatus]
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(client.localDeviceDiagnostics), let text = String(data: data, encoding: .utf8) { lines += ["iPad hardware:", text] }
        if let config = client.hostConfiguration, let data = try? encoder.encode(config), let text = String(data: data, encoding: .utf8) { lines += ["Mac stream:", text] }
        if let audio = client.audioPlaybackReport, let data = try? encoder.encode(audio), let text = String(data: data, encoding: .utf8) { lines += ["Audio:", text] }
        if let performance = client.localPerformance, let data = try? encoder.encode(performance), let text = String(data: data, encoding: .utf8) { lines += ["iPad process:", text] }
        if let performance = client.hostPerformance, let data = try? encoder.encode(performance), let text = String(data: data, encoding: .utf8) { lines += ["Mac process and encoder:", text] }
        lines += ["Rates exclude TLS/TCP/VPN overhead. RTT is not one-way latency. Decoder backend and visual quality scores are not measured. No clipboard contents or pairing code included."]
        return lines.joined(separator: "\n")
    }
}
