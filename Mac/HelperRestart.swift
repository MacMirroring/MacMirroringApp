import Foundation
import AppKit
import Network
import CoreGraphics
import Darwin

/// Owns only pre-session/authenticated management sockets, on transport queue.
/// Main-thread UI hangs don't prevent TLS pairing or restart classification.
final class HostConnectionIngress: @unchecked Sendable {
    private var pending: [ObjectIdentifier: RemoteLink] = [:]
    private var active = true
    private var restarting = false
    private var sessionActive = false
    private let instance = UUID().uuidString
    private let session: (RemoteLink, UInt8, Data) -> Void
    private var blockedAddresses: Set<String>

    init(blockedAddresses: Set<String> = [], session: @escaping (RemoteLink, UInt8, Data) -> Void) {
        self.blockedAddresses = blockedAddresses
        self.session = session
    }

    static func peerAddress(_ endpoint: NWEndpoint) -> String? {
        guard case let .hostPort(address, _) = endpoint else { return nil }
        return String(describing: address)
    }

    func updateBlockedAddresses(_ addresses: Set<String>) {
        blockedAddresses = addresses
        let blocked = pending.values.filter { isBlocked($0.connection.endpoint) }
        for link in blocked { link.close("This Tailscale address is blocked on the Mac.") }
    }

    private func isBlocked(_ endpoint: NWEndpoint) -> Bool {
        Self.peerAddress(endpoint).map { blockedAddresses.contains($0) } ?? false
    }
    func accept(_ connection: NWConnection) {
        guard active, pending.count < 4, !isBlocked(connection.endpoint) else { connection.cancel(); return }
        let link = RemoteLink(connection), id = ObjectIdentifier(connection)
        pending[id] = link
        link.onClose = { [weak self] _ in self?.pending[id] = nil }
        link.onFirstPacket = { [weak self, weak link] type, data in
            guard let self, let link, self.active else { return }
            guard !self.isBlocked(link.connection.endpoint) else {
                link.close("This Tailscale address is blocked on the Mac.")
                return
            }
            if type == 105 && data == Data("restart-v1".utf8) {
                guard !self.restarting else { self.reply(link, state: "busy"); return }
                guard HelperRelaunchWorker.schedule() else { self.reply(link, state: "failed"); return }
                self.restarting = true
                HostLog.write("Paired device requested helper restart")
                self.reply(link, state: "accepted")
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                    KeepRunning.disarmForCurrentSession()
                    NSApp.terminate(nil)
                }
            } else if type == 107 && data == Data("status-v1".utf8) {
                self.reply(link, state: "online")
            } else if type == ShareReceiver.roleType && data == ShareReceiver.role {
                self.pending[id] = nil
                if !ShareReceiver.attach(link) { link.reject("Too many shares are in progress. Try again in a moment.") }
            } else {
                self.session(link, type, data)
            }
        }
        RemoteLink.queue.asyncAfter(deadline: .now() + 6) { [weak self, weak link] in
            guard let self, let link, self.pending.removeValue(forKey: id) != nil else { return }
            link.close("Connection role timed out")
        }
        link.start()
    }
    /// Called on transport queue after the main actor adopts an ordinary session.
    func handedOff(_ link: RemoteLink) {
        if let id = pending.first(where: { $0.value === link })?.key { pending[id] = nil }
    }
    // Called on the transport queue, like status replies.
    func setSessionActive(_ active: Bool) { sessionActive = active }

    private func reply(_ link: RemoteLink, state: String) {
        if let data = try? JSONEncoder().encode(HelperManagementResponse(state: state, instance: instance,
                                                                      sessionActive: sessionActive, restarting: restarting)) {
            link.send(106, data)
        }
        RemoteLink.queue.asyncAfter(deadline: .now() + 0.5) { link.close("Management request complete") }
    }
    func stop() {
        active = false
        let links = Array(pending.values); pending.removeAll()
        for link in links { link.close() }
    }
}

/// Bounded, one-shot recovery worker; no listener, persistence or auto-resume.
enum HelperRelaunchWorker {
    static let argument = "--relaunch-after-parent"
    static func schedule() -> Bool {
        guard let executable = Bundle.main.executableURL else { return false }
        let child = Process()
        child.executableURL = executable; child.arguments = [argument, String(getpid())]
        child.standardInput = FileHandle.nullDevice; child.standardOutput = FileHandle.nullDevice; child.standardError = FileHandle.nullDevice
        do { try child.run(); return true } catch { HostLog.write("Could not schedule helper restart"); return false }
    }
    static func run() -> Never {
        guard let raw = CommandLine.arguments.last, let parent = Int32(raw), parent > 1,
              let ours = Bundle.main.executableURL else { exit(2) }
        var bytes = [CChar](repeating: 0, count: 4096)
        if kill(parent, 0) == 0 {
            guard getppid() == parent, proc_pidpath(parent, &bytes, UInt32(bytes.count)) > 0,
                  URL(fileURLWithPath: String(cString: bytes)).resolvingSymlinksInPath() == ours.resolvingSymlinksInPath() else { exit(2) }
        } else {
            // Parent may have completed normal quit before this worker first
            // ran. In that case relaunch is allowed, but no PID is signalled.
            guard getppid() == 1 else { exit(2) }
        }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .latencyCritical], reason: "Requested helper restart")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        func parentAlive() -> Bool { getppid() == parent && kill(parent, 0) == 0 }
        let graceful = Date().addingTimeInterval(8)
        while parentAlive() && Date() < graceful { Thread.sleep(forTimeInterval: 0.1) }
        if parentAlive() {
            // The exact parent executable was verified. Never kill by name or
            // touch WindowServer/other apps. No SIGKILL escalation.
            HostLog.write("Restart recovery: normal quit stalled, terminating parent")
            kill(parent, SIGTERM)
        }
        let terminated = Date().addingTimeInterval(3)
        while parentAlive() && Date() < terminated { Thread.sleep(forTimeInterval: 0.1) }
        guard !parentAlive() else { exit(3) }
        // Old display/gamma owners have EOF/heartbeat recovery. Allow that to
        // complete and refuse relaunch if the owned display is still online.
        Thread.sleep(forTimeInterval: 3.5)
        let serial = UInt32(clamping: UserDefaults.standard.integer(forKey: "nativeDisplaySerial"))
        let cleanup = Date().addingTimeInterval(6)
        func ownedDisplayRemains() -> Bool {
            var count: UInt32 = 0
            guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return true }
            var ids = [CGDirectDisplayID](repeating: 0, count: Int(count) + 8)
            guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return true }
            return ids.prefix(Int(count)).contains { CGDisplayVendorNumber($0) == 0x4D4D && CGDisplayModelNumber($0) == 1 && CGDisplaySerialNumber($0) == serial }
        }
        while ownedDisplayRemains() && Date() < cleanup { Thread.sleep(forTimeInterval: 0.1) }
        guard !ownedDisplayRemains() else { HostLog.write("Restart aborted: display removal unconfirmed"); exit(4) }
        let opener = Process(); opener.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        opener.arguments = [Bundle.main.bundleURL.path]
        do { try opener.run(); opener.waitUntilExit(); exit(opener.terminationStatus) } catch { exit(5) }
    }
}
