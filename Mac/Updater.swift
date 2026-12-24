import AppKit
import Combine
import Sparkle

/// Updates from the GitHub release through Sparkle. No scheduled check or
/// relaunch happens while a device is connected.
@MainActor final class HostUpdater: NSObject, ObservableObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    static let shared = HostUpdater()

    /// An update is downloaded and waiting for the device to disconnect.
    @Published private(set) var waitingForDisconnect = false
    private var install: (() -> Void)?
    private var connection: AnyCancellable?
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)

    var automaticChecks: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { objectWillChange.send(); controller.updater.automaticallyChecksForUpdates = newValue }
    }

    func start() {
        _ = controller
        connection = HostModel.shared.$connected.removeDuplicates().sink { [weak self] connected in
            guard !connected else { return }
            // @Published fires before the new value lands, and teardown is still running.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self?.installIfIdle() }
        }
    }

    func check() {
        NSApp.activate(ignoringOtherApps: true)
        controller.checkForUpdates(nil)
    }

    private func installIfIdle() {
        guard !HostModel.shared.connected, let install else { return }
        self.install = nil
        waitingForDisconnect = false
        install()
    }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard updateCheck == .updatesInBackground, HostModel.shared.connected else { return }
        throw NSError(domain: "HostUpdater", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "A device is connected."])
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard HostModel.shared.connected else { return false }
        install = installHandler
        waitingForDisconnect = true
        HostLog.write("Update \(item.versionString) waits for the device to disconnect")
        return true
    }

    func updater(_ updater: SPUUpdater, willInstallUpdate item: SUAppcastItem) {
        // Keep Running would otherwise reopen the old app while it is being replaced.
        KeepRunning.disarmForCurrentSession()
        HostLog.write("Installing update \(item.versionString)")
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        try? KeepRunning.armForCurrentSession()
        HostLog.write("Update check ended: \(error.localizedDescription)")
    }

    // A menu bar app has no window in front, so bring the update window forward.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        NSApp.activate(ignoringOtherApps: true)
    }
}
