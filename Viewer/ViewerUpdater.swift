import AppKit
import Sparkle

/// Updates through Sparkle, from the viewer's own feed. Scheduled checks wait while a session is open.
@MainActor final class ViewerUpdater: NSObject, SPUUpdaterDelegate {
    var inSession = false
    private lazy var controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
    func start() { controller.startUpdater() }
    func check() { controller.checkForUpdates(nil) }
    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        if inSession && updateCheck == .updatesInBackground {
            throw NSError(domain: "com.macmirroring.viewer", code: 1, userInfo: [NSLocalizedDescriptionKey: "A session is open."])
        }
    }
}
