import Foundation

/// Single entry point for the host executable. The same binary runs either the
/// normal app or, when launched by the host itself, the short-lived display helper.
@main enum HostEntry {
    @MainActor static func main() {
        if CommandLine.arguments.contains(KeepRunning.argument) { KeepRunning.supervise() }
        if CommandLine.arguments.contains(HelperRelaunchWorker.argument) { HelperRelaunchWorker.run() }
        if CommandLine.arguments.contains(GammaRecoveryHelper.argument) { GammaRecoveryHelper.run() }
        if CommandLine.arguments.contains(DisplayHelper.argument) {
            DisplayHelper.run()
        }
        HostApp.main()
    }
}
