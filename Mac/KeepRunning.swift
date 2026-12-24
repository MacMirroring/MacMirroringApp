import AppKit
import CoreGraphics
import ServiceManagement
import Security

/// launchd manages only this lightweight supervisor. The normal host keeps its
/// bundle identity and permissions, and still owns all session resources.
enum KeepRunning {
    static let argument = "--keep-running-supervisor"
    private static let identifier = Bundle.main.bundleIdentifier ?? "com.macmirroring.host"
    static var service: SMAppService { .agent(plistName: "KeepRunning.plist") }
    private static var marker: URL {
        URL.applicationSupportDirectory.appending(path: identifier, directoryHint: .isDirectory)
            .appending(path: "keep-running")
    }
    static var requested: Bool { FileManager.default.fileExists(atPath: marker.path) }

    private static var sessionMarker: URL {
        marker.deletingLastPathComponent().appending(path: "keep-running-session")
    }

    private static let currentSession: String? = {
        var session: SecuritySessionId = 0
        var attributes: SessionAttributeBits = []
        guard SessionGetInfo(SecuritySessionId.max, &session, &attributes) == errSecSuccess,
              session != 0, session != SecuritySessionId.max else { return nil }
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1, size <= 128 else { return nil }
        var uuid = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &uuid, &size, nil, 0) == 0,
              let boot = UUID(uuidString: String(cString: uuid)) else { return nil }
        return "\(boot.uuidString):\(session)"
    }()

    static var armedForCurrentSession: Bool {
        guard let currentSession,
              let saved = try? String(contentsOf: sessionMarker, encoding: .utf8) else { return false }
        return saved == currentSession
    }

    static func armForCurrentSession() throws {
        guard requested else { return }
        guard let currentSession else { throw RecoveryError.loginSessionUnavailable }
        try Data(currentSession.utf8).write(to: sessionMarker, options: .atomic)
    }

    static func prepareForLaunch() throws {
        guard requested else { return }
        try armForCurrentSession()
        let registrationKey = "keepRunningRegisteredBuild"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        guard UserDefaults.standard.string(forKey: registrationKey) != build else { return }
        // After an update the registered helper is still the old binary.
        let agent = service
        if agent.status == .enabled || agent.status == .requiresApproval {
            try agent.unregister()
        }
        do {
            try agent.register()
        } catch {
            guard agent.status == .requiresApproval else { throw error }
        }
        UserDefaults.standard.set(build, forKey: registrationKey)
    }

    static func disarmForCurrentSession() {
        guard armedForCurrentSession else { return }
        do { try FileManager.default.removeItem(at: sessionMarker) }
        catch { HostLog.write("Keep Running: could not disarm this login session: \(error.localizedDescription)") }
    }

    private enum RecoveryError: LocalizedError {
        case loginSessionUnavailable
        var errorDescription: String? { "Could not verify the current macOS login session." }
    }

    static func enable() throws {
        try FileManager.default.createDirectory(at: marker.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: marker, options: .atomic)
        do {
            try armForCurrentSession()
            if service.status != .enabled && service.status != .requiresApproval { try service.register() }
        } catch {
            if service.status != .requiresApproval { try? disable(); throw error }
        }
    }

    static func disable() throws {
        // Remove the opt-in before unregistering so a concurrent supervisor tick
        // sees it even if Service Management rejects the unregistration.
        if requested { try FileManager.default.removeItem(at: marker) }
        disarmForCurrentSession()
        if service.status == .enabled || service.status == .requiresApproval { try service.unregister() }
    }

    @MainActor static func supervise() -> Never {
        Task { @MainActor in await monitor() }
        dispatchMain()
    }

    @MainActor private static func monitor() async -> Never {
        let bundle = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let clock = ContinuousClock()
        let shutdownObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main
        ) { _ in disarmForCurrentSession() }
        defer { NSWorkspace.shared.notificationCenter.removeObserver(shutdownObserver) }
        var missingSince: ContinuousClock.Instant?
        var retryAfter: ContinuousClock.Instant?
        var failures = 0
        var healthySince: ContinuousClock.Instant?
        while requested {
            guard armedForCurrentSession else {
                healthySince = nil
                failures = 0
                missingSince = nil
                retryAfter = nil
                try? await Task.sleep(for: .seconds(1))
                continue
            }
            let hostRunning = NSRunningApplication.runningApplications(withBundleIdentifier: identifier).contains {
                $0.processIdentifier != ProcessInfo.processInfo.processIdentifier &&
                !$0.isTerminated && $0.bundleURL?.resolvingSymlinksInPath() == bundle
            }
            if hostRunning {
                if healthySince == nil { healthySince = clock.now }
                if let healthySince, clock.now - healthySince >= .seconds(60) {
                    failures = 0
                    retryAfter = nil
                }
                missingSince = nil
            } else {
                healthySince = nil
                let now = clock.now
                if missingSince == nil { missingSince = now }
                if let missingSince, now - missingSince >= .seconds(5),
                   retryAfter.map({ now >= $0 }) ?? true, displayCleanupConfirmed(),
                   requested, armedForCurrentSession {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = false
                    config.createsNewApplicationInstance = false
                    do {
                        _ = try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
                        HostLog.write("Keep Running: host relaunched")
                    } catch {
                        HostLog.write("Keep Running: relaunch failed: \(error.localizedDescription)")
                    }
                    failures = min(5, failures + 1)
                    retryAfter = clock.now + .seconds(min(120, 5 << failures))
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        exit(0)
    }

    /// Display and gamma owners already recover on EOF. Wait for the exact
    /// host-owned virtual display to disappear before restarting its listener.
    private static func displayCleanupConfirmed() -> Bool {
        let serial = UInt32(clamping: UserDefaults.standard.integer(forKey: "nativeDisplaySerial"))
        guard serial != 0 else { return true }
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count) + 8)
        guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return false }
        return !displays.prefix(Int(count)).contains {
            CGDisplayVendorNumber($0) == 0x4D4D && CGDisplayModelNumber($0) == 1 &&
            CGDisplaySerialNumber($0) == serial
        }
    }
}
