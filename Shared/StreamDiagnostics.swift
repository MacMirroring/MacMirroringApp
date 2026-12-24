import Foundation
import Darwin
import Metal

struct DeviceDiagnostics: Codable {
    var appVersion: String
    var model: String
    var processor: String
    var gpu: String
    var os: String
    var cores: Int
    var physicalMemory: UInt64
    static func current() -> Self {
        func string(_ key: String) -> String {
            var count = 0
            guard sysctlbyname(key, nil, &count, nil, 0) == 0, count > 0 else { return "Not exposed" }
            var bytes = [CChar](repeating: 0, count: count)
            guard sysctlbyname(key, &bytes, &count, nil, 0) == 0 else { return "Not exposed" }
            let value = String(cString: bytes)
            return value.isEmpty ? "Not exposed" : value
        }
        return Self(appVersion: "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Development") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""))", model: string("hw.model"), processor: string("machdep.cpu.brand_string"),
                    gpu: MTLCreateSystemDefaultDevice()?.name ?? "Not exposed", os: ProcessInfo.processInfo.operatingSystemVersionString,
                    cores: ProcessInfo.processInfo.activeProcessorCount, physicalMemory: ProcessInfo.processInfo.physicalMemory)
    }
}
struct StreamConfigurationDiagnostics: Codable {
    var device: DeviceDiagnostics
    var width: Int
    var height: Int
    var logicalWidth: Int
    var logicalHeight: Int
    var targetFPS: Int
    var targetBitrate: Int
    var encoderID: String
    var hardwareEncoder: String
    var mode: String? = nil
}
struct ProcessDiagnostics: Codable {
    var cpuPercent: Double?
    var residentBytes: UInt64
    var thermal: String
    var lowPower: Bool
}
struct HostPerformanceDiagnostics: Codable {
    var process: ProcessDiagnostics
    var encodedFrames: Int
    var skippedFrames: Int
    var encodeMilliseconds: Double
    var currentBitrate: Int? = nil
    var frameRateTier: Int? = nil
    var forcedKeyframes: Int? = nil
    var deliveryPressure: Double? = nil
    var unacknowledgedVideoBytes: Int? = nil
    var videoDeliveryBaseline: Double? = nil
}
struct ProcessDiagnosticsSampler {
    private var previousWall = ProcessInfo.processInfo.systemUptime
    private var previousCPU: Double?
    mutating func sample() -> ProcessDiagnostics {
        var usage = rusage(); getrusage(RUSAGE_SELF, &usage)
        let cpu = Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
        let wall = ProcessInfo.processInfo.systemUptime
        let percent = previousCPU.map { max(0, (cpu - $0) / max(0.001, wall - previousWall) * 100) }
        previousCPU = cpu; previousWall = wall
        var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) }
        }
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "Nominal"
        case .fair: thermal = "Fair"
        case .serious: thermal = "Serious"
        case .critical: thermal = "Critical"
        @unknown default: thermal = "Unknown"
        }
        return ProcessDiagnostics(cpuPercent: percent, residentBytes: result == KERN_SUCCESS ? UInt64(info.resident_size) : 0,
                                  thermal: thermal, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
}

struct RemoteBatteryStatus: Codable, Equatable {
    enum State: String, Codable { case unknown, unplugged, charging, full }
    var percent: Int?
    var state: State
    var valid: Bool { percent.map { (0...100).contains($0) } ?? true }
    var charging: Bool { state == .charging || state == .full }
}

/// Bounded logical Retina desktop geometry; fits the existing owned descriptor.
struct RemoteDesktopViewport: Codable, Equatable {
    var width: Int
    var height: Int
    var valid: Bool { (320...1376).contains(width) && (320...1376).contains(height) && width % 2 == 0 && height % 2 == 0 }
    static func fitting(width: Double, height: Double, scale: Double) -> Self? {
        guard width.isFinite, height.isFinite, scale.isFinite, width > 0, height > 0, scale > 0 else { return nil }
        let factor = min(scale / 2, 1376 / max(width, height))
        let result = Self(width: Int(width * factor) / 2 * 2, height: Int(height * factor) / 2 * 2)
        return result.valid ? result : nil
    }
}

/// Optional control hello extension. Older hosts ignore it and use their default display.
struct MacViewerGeometry: Codable, Equatable {
    let macViewer: RemoteDesktopViewport

    var valid: Bool {
        (320...2560).contains(macViewer.width) && (320...2560).contains(macViewer.height) &&
        macViewer.width % 2 == 0 && macViewer.height % 2 == 0 &&
        macViewer.width * macViewer.height <= 4_000_000
    }

    static func fitting(width: Double, height: Double) -> Self? {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return nil }
        let factor = min(1, 2560 / max(width, height), sqrt(4_000_000 / width / height))
        let result = Self(macViewer: RemoteDesktopViewport(width: Int(width * factor) / 2 * 2,
                                                        height: Int(height * factor) / 2 * 2))
        return result.valid ? result : nil
    }

    static func decodeHello(_ hello: Data) -> Self? {
        guard (6...133).contains(hello.count),
              let result = try? JSONDecoder().decode(Self.self, from: Data(hello.dropFirst(5))),
              result.valid else { return nil }
        return result
    }
}

/// Bounded correction of stale host geometry, never a continuous resize loop.
struct ViewportRepairPolicy {
    private var target: RemoteDesktopViewport?
    private var attempts = 0
    private var last = -Double.infinity
    mutating func observe(expected: RemoteDesktopViewport, sourceWidth: Int, sourceHeight: Int, now: Double) -> Bool {
        guard expected.valid, sourceWidth > 0, sourceHeight > 0, now.isFinite else { return false }
        if target != expected { target = expected; attempts = 0; last = now; return false }
        if sourceWidth == expected.width && sourceHeight == expected.height { attempts = 0; return false }
        guard attempts < 2, now - last >= 2 else { return false }
        attempts += 1; last = now; return true
    }
}
