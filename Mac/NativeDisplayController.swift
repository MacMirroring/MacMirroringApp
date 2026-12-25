import Foundation
import CoreGraphics
import ColorSync
import Darwin

/// Parent side of the Mac Mirroring Display. It launches the display helper
/// (this same executable with `DisplayHelper.argument`), drives creation and
/// mode acceptance, can make the display main, and tears everything down with
/// its own check that the display left the online list.
///
/// One instance lives for the whole app. An unconfirmed removal leaves the
/// lifecycle in `.blocked`. The next create checks again, and unblocks only if
/// the display it lost track of has left the online list; otherwise native
/// mode stays off until the host is relaunched.
@MainActor final class NativeDisplayController {
    enum Failure: LocalizedError {
        case unsupported, busy, blocked, mirrorSetup(String), helper(String), timeout(String), modeUnavailable, mirrored, mainNotSet, lost

        var errorDescription: String? {
            switch self {
            case .mirrorSetup(let message): return message
            case .unsupported:
                return "This Mac can't create the Mac Mirroring Display."
            case .busy:
                return "The Mac Mirroring Display is already being set up or removed."
            case .blocked:
                return "The last Mac Mirroring Display is still online, so a new one can't be created yet. Try again in a moment, or relaunch the host."
            case .helper(let message):
                return "The display helper failed: \(message)"
            case .timeout(let step):
                return "Timed out \(step)."
            case .modeUnavailable:
                return "The Mac Mirroring Display did not accept the requested Retina orientation."
            case .mirrored:
                return "Another app is mirroring the Mac Mirroring Display. Disconnect it and try again."
            case .mainNotSet:
                return "macOS did not make the Mac Mirroring Display the main display."
            case .lost:
                return NativeDisplayController.lostMessage
            }
        }
    }

    nonisolated static let lostMessage = "The Mac Mirroring Display stopped unexpectedly."

    /// Called after an unexpected loss while ready (helper exit or `terminated`),
    /// once teardown has finished. Never called for an explicit `remove()`.
    var onLost: ((String) -> Void)?
    /// Called once, when an unconfirmed removal blocks native mode until relaunch.
    var onBlocked: (() -> Void)?
    /// Called when a later check confirms the unconfirmed display is gone.
    var onUnblocked: (() -> Void)?
    /// The display an unconfirmed teardown lost track of, rechecked before the next create.
    private var unconfirmedDisplay: (id: CGDirectDisplayID?, serial: UInt32?)?
    private(set) var displayID: CGDirectDisplayID?
    var isBlocked: Bool { lifecycle.phase == .blocked }

    private var lifecycle = NativeDisplayLifecycle()
    private var helper: HelperSession?
    private var teardownTask: Task<Bool, Never>?
    private var portrait = false
    private var createInFlight = false
    private var previousMain: CGDirectDisplayID?
    private struct ScreenState {
        let id: CGDirectDisplayID
        let uuid: String
        let mode: CGDisplayMode
        let origin: CGPoint
        let mirrorSource: CGDirectDisplayID
    }
    private struct MirrorSnapshot {
        let target: ScreenState
        let displays: [ScreenState]
        let shouldMirror: Bool
    }
    private var mirrorSnapshot: MirrorSnapshot?
    private var keyboardMirrorMode: CGDisplayMode?
    /// Session reality, not the persisted preference. Nil for a standalone virtual display.
    var activeMirrorTargetUUID: String? {
        guard case .ready(let source) = lifecycle.phase, let snapshot = mirrorSnapshot, snapshot.shouldMirror,
              let target = Self.id(for: snapshot.target.uuid), CGDisplayMirrorsDisplay(target) == source else { return nil }
        return snapshot.target.uuid
    }

    private static let serialKey = "nativeDisplaySerial"
    private static let pollInterval: Duration = .milliseconds(50)
    private static let mainVerifyTimeout: Duration = .seconds(2)
    private static let removalPollTimeout: Duration = .seconds(6)

    // MARK: Identity

    /// The display serial for this Mac, created once and kept in the host's defaults
    /// so macOS remembers the arrangement. Only identity is saved, never "display active".
    static func savedSerial() -> UInt32 {
        let defaults = UserDefaults.standard
        let stored = defaults.integer(forKey: serialKey)
        if stored > 0, stored <= Int(UInt32.max) {
            return UInt32(stored)
        }
        let serial = UInt32.random(in: 1...UInt32.max)
        defaults.set(Int(serial), forKey: serialKey)
        return serial
    }

    // MARK: Create

    /// Starts the helper, creates the display and accepts the Retina mode, then
    /// checks the requested mirror or extended arrangement. Does not make it main. Any failure tears down.
    func create(mirrorTargetUUID: String? = nil, extendTargetUUID: String? = nil, portrait: Bool = false, viewport: RemoteDesktopViewport? = nil) async throws -> CGDirectDisplayID {
        guard MMVirtualDisplay.isSupported() else {
            log("create refused, unsupported on this Mac")
            throw Failure.unsupported
        }
        if lifecycle.phase == .blocked {
            guard let lost = unconfirmedDisplay, Self.isGone(lost.id, serial: lost.serial),
                  lifecycle.lateRemovalConfirmed() else {
                log("create refused, previous display still online")
                throw Failure.blocked
            }
            unconfirmedDisplay = nil
            log("previous display has since left the online list, late removal confirmed; unblocked")
            onUnblocked?()
        }
        guard lifecycle.beginCreate() else {
            log("create refused, busy")
            throw Failure.busy
        }
        self.portrait = portrait; customViewport = viewport
        createInFlight = true
        defer { createInFlight = false }
        // Record the main display before ours exists: macOS remembers our serial's
        // arrangement and can make the new display main the moment it appears.
        let mainBefore = CGMainDisplayID()
        previousMain = mainBefore
        log("main display before creation \(mainBefore)")
        let deadline = ContinuousClock.now + NativeDisplayTiming.creation
        do {
            mirrorSnapshot = nil
            keyboardMirrorMode = nil
            if let uuid = mirrorTargetUUID ?? extendTargetUUID {
                let displays = Self.snapshotScreens()
                if let target = displays.first(where: { $0.uuid == uuid }) {
                    guard CGDisplayVendorNumber(target.id) != DisplaySpec.iPadRetina(serial: 1).vendorID else {
                        throw Failure.mirrorSetup("Choose a separate display to mirror, not a Mac Mirroring virtual display.")
                    }
                    guard target.mirrorSource == kCGNullDirectDisplay else {
                        throw Failure.mirrorSetup("The selected display already mirrors another display. Leave that mirror group before connecting.")
                    }
                    mirrorSnapshot = MirrorSnapshot(target: target, displays: displays, shouldMirror: mirrorTargetUUID != nil)
                    log("saved pre-session mirror target mode and display arrangement")
                } else {
                    // Keep the saved preference for when that monitor returns. Do not
                    // substitute another app's virtual display or change its mirror group.
                    log("selected external display absent; using standalone virtual display for this session")
                }
            }
            var spec = DisplaySpec.iPadRetina(serial: Self.savedSerial(), portrait: portrait)
            if let viewport {
                spec.logicalWidth = UInt32(viewport.width)
                spec.logicalHeight = UInt32(viewport.height)
            }
            let session = try spawnHelper(spec: spec)
            startPings(session)
            send(.create(spec), to: session)
            log("create sent")

            let reported = try await waitForCreated(session, deadline: deadline)
            guard lifecycle.created(reported) else {
                log("display \(reported) arrived after removal began")
                await remove()
                throw Failure.helper("Display creation was cancelled.")
            }
            displayID = reported
            log("helper created display \(reported)")

            try await waitUntilOnline(reported, session: session, deadline: deadline)
            log("display \(reported) is online")
            if let snapshot = mirrorSnapshot { try await configureMirror(reported, snapshot: snapshot, session: session, deadline: deadline) }
            try await acceptMode(reported, session: session, deadline: deadline)
            if let snapshot = mirrorSnapshot, snapshot.shouldMirror {
                guard let target = Self.id(for: snapshot.target.uuid), CGDisplayMirrorsDisplay(target) == reported,
                      CGDisplayMirrorsDisplay(reported) == kCGNullDirectDisplay else {
                    throw Failure.mirrorSetup("macOS did not keep the requested mirror arrangement.")
                }
                log("mirror verified: selected display mirrors Mac Mirroring Display")
            } else { try checkNotMirrored(reported) }
            // No suspension between this check and the return, so a later exit
            // reaches the lost path instead of being missed.
            try checkAlive(session)
            log("display \(reported) ready")
            return reported
        } catch {
            let failure: Failure
            if let known = error as? Failure {
                failure = known
            } else if error is CancellationError {
                failure = .helper("Display creation was cancelled.")
            } else {
                failure = .helper(error.localizedDescription)
            }
            log("create failed: \(failure.errorDescription ?? "unknown")")
            if case .modeUnavailable = failure, let id = displayID {
                logModes(of: id)
            }
            await remove()
            throw failure
        }
    }

    private func waitForCreated(_ session: HelperSession, deadline: ContinuousClock.Instant) async throws -> UInt32 {
        while true {
            if let id = session.reportedID { return id }
            if let message = session.failure { throw Failure.helper(message) }
            if session.exited || session.terminated { throw Failure.lost }
            if lifecycle.phase != .creating { throw Failure.helper("Display creation was cancelled.") }
            if ContinuousClock.now >= deadline { throw Failure.timeout("waiting for the display helper") }
            try await Task.sleep(for: Self.pollInterval)
        }
    }

    private func waitUntilOnline(_ id: CGDirectDisplayID, session: HelperSession, deadline: ContinuousClock.Instant) async throws {
        while true {
            try checkAlive(session)
            if Self.onlineDisplays()?.contains(id) == true { return }
            if ContinuousClock.now >= deadline { throw Failure.timeout("waiting for the display to come online") }
            try await Task.sleep(for: Self.pollInterval)
        }
    }

    /// Finds the exact Retina mode and applies it once, session-scoped, unless it's
    /// already current. Then re-reads the current mode until it matches or time runs out.
    private func matchesInitialMode(_ mode: CGDisplayMode) -> Bool {
        guard let viewport = customViewport else { return Self.isRetinaMode(mode, portrait: portrait) }
        return mode.width == viewport.width && mode.height == viewport.height &&
            mode.pixelWidth == viewport.width * 2 && mode.pixelHeight == viewport.height * 2
    }

    private func acceptMode(_ id: CGDirectDisplayID, session: HelperSession, deadline: ContinuousClock.Instant) async throws {
        if let current = CGDisplayCopyDisplayMode(id), matchesInitialMode(current) {
            log("display \(id) already in \(Self.describe(current))")
            return
        }
        // The default list leaves out Retina modes, so ask for the full one.
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        var target: CGDisplayMode?
        while target == nil {
            try checkAlive(session)
            target = (CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode])?.first(where: matchesInitialMode)
            if target != nil { break }
            if ContinuousClock.now >= deadline {
                log("no requested Retina mode on display \(id), portrait=\(portrait)")
                throw Failure.modeUnavailable
            }
            try await Task.sleep(for: Self.pollInterval)
        }
        guard let target else { throw Failure.modeUnavailable }

        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            log("could not begin mode configuration")
            throw Failure.modeUnavailable
        }
        let configured = CGConfigureDisplayWithDisplayMode(config, id, target, nil)
        guard configured == .success else {
            CGCancelDisplayConfiguration(config)
            log("mode configuration rejected, error \(configured.rawValue)")
            throw Failure.modeUnavailable
        }
        let completed = CGCompleteDisplayConfiguration(config, .forSession)
        guard completed == .success else {
            log("mode configuration failed, error \(completed.rawValue)")
            throw Failure.modeUnavailable
        }
        log("applied \(Self.describe(target)) for session")

        while true {
            try checkAlive(session)
            if let current = CGDisplayCopyDisplayMode(id), matchesInitialMode(current) {
                log("display \(id) accepted \(Self.describe(current))")
                return
            }
            if ContinuousClock.now >= deadline {
                log("display \(id) did not switch to the Retina mode")
                throw Failure.modeUnavailable
            }
            try await Task.sleep(for: Self.pollInterval)
        }
    }

    /// Logs every mode our display offers, so one rejected run shows which
    /// fallback mode to use.
    /// Change only our currently owned display; never touch an unrelated display.
    private var customViewport: RemoteDesktopViewport?
    func setPortrait(_ requested: Bool) async throws { try await setGeometry(portrait: requested, viewport: nil) }
    func setGeometry(portrait requested: Bool, viewport: RemoteDesktopViewport?,
                     validate: ((CGDirectDisplayID) async throws -> Void)? = nil) async throws {
        guard viewport == nil || viewport!.valid else { throw Failure.modeUnavailable }
        guard case .ready(let id) = lifecycle.phase, let helper,
              Self.hasOurIdentity(id, serial: Self.savedSerial()) else { throw Failure.lost }
        let previous = portrait, previousViewport = customViewport
        let target = activeMirrorTargetUUID.flatMap(Self.id(for:))
        let previousTargetMode = target.flatMap(CGDisplayCopyDisplayMode)
        let previousKeyboardMode = keyboardMirrorMode
        do {
            try await applyHelperGeometry(requested, viewport: viewport, display: id, session: helper)
            try await validate?(id)
            portrait = requested; customViewport = viewport
        } catch {
            if !Task.isCancelled {
                try? await applyHelperGeometry(previous, viewport: previousViewport, display: id, session: helper)
                if let target, let previousTargetMode {
                    if (try? setSessionMirrorMode(previousTargetMode, target: target, source: id)) != nil {
                        keyboardMirrorMode = previousKeyboardMode
                    }
                }
            }
            throw error
        }
    }
    /// The virtual source can already have the new size while WindowServer
    /// keeps the mirror at its old logical height. Change only the owned
    /// mirror target, using a mode it actually advertises.
    func fitKeyboardMirror(source: CGDirectDisplayID, target: CGDirectDisplayID) throws {
        guard let current = CGDisplayCopyDisplayMode(target),
              let modes = CGDisplayCopyAllDisplayModes(target, nil) as? [CGDisplayMode] else {
            throw Failure.modeUnavailable
        }
        let bounds = CGDisplayBounds(source)
        let candidates = modes.filter {
            $0.isUsableForDesktopGUI() && CGFloat($0.width) <= bounds.width &&
                CGFloat($0.height) <= bounds.height && $0.width >= 800 && $0.height >= 450
        }
        guard let mode = candidates.max(by: {
            let leftArea = $0.width * $0.height, rightArea = $1.width * $1.height
            if leftArea != rightArea { return leftArea < rightArea }
            return abs($0.refreshRate - current.refreshRate) > abs($1.refreshRate - current.refreshRate)
        }) else { throw Failure.modeUnavailable }
        try setSessionMirrorMode(mode, target: target, source: source)
        if keyboardMirrorMode == nil { keyboardMirrorMode = current }
        guard CGDisplayBounds(source).size == bounds.size else { throw Failure.modeUnavailable }
        log("keyboard mirror mode requested: \(Self.describe(mode))")
    }

    func restoreKeyboardMirror(source: CGDirectDisplayID, target: CGDirectDisplayID) throws {
        guard let previous = keyboardMirrorMode else { return }
        try setSessionMirrorMode(previous, target: target, source: source)
        keyboardMirrorMode = nil
    }

    private func setSessionMirrorMode(_ mode: CGDisplayMode, target: CGDirectDisplayID, source: CGDirectDisplayID) throws {
        guard target != source, CGDisplayMirrorsDisplay(target) == source,
              activeMirrorTargetUUID.flatMap(Self.id(for:)) == target else { throw Failure.lost }
        if CGDisplayCopyDisplayMode(target).map({ CFEqual($0, mode) }) == true { return }
        var transaction: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&transaction) == .success, let transaction else {
            throw Failure.mirrorSetup("Could not begin the keyboard mirror resize.")
        }
        guard CGConfigureDisplayWithDisplayMode(transaction, target, mode, nil) == .success else {
            CGCancelDisplayConfiguration(transaction)
            throw Failure.mirrorSetup("macOS rejected the keyboard mirror mode.")
        }
        guard CGCompleteDisplayConfiguration(transaction, .forSession) == .success,
              CGDisplayMirrorsDisplay(target) == source else {
            throw Failure.mirrorSetup("macOS did not apply the keyboard mirror mode.")
        }
    }

    private func applyHelperGeometry(_ requested: Bool, viewport: RemoteDesktopViewport?, display id: UInt32, session: HelperSession) async throws {
        let request = UUID(), deadline = ContinuousClock.now + .seconds(4)
        session.orientationReply = nil
        if let viewport {
            send(.resize(width: UInt32(viewport.width), height: UInt32(viewport.height), request: request), to: session)
        } else { send(.orient(portrait: requested, request: request), to: session) }
        while ContinuousClock.now < deadline {
            try Task.checkCancellation(); try checkAlive(session)
            if let reply = session.orientationReply, reply.request == request {
                guard reply.accepted else { throw Failure.modeUnavailable }
                if let mode = CGDisplayCopyDisplayMode(id) {
                    let matches = viewport.map { mode.width == $0.width && mode.height == $0.height && mode.pixelWidth == $0.width * 2 && mode.pixelHeight == $0.height * 2 } ?? Self.isRetinaMode(mode, portrait: requested)
                    if matches {
                        log("live geometry verified on owned display \(id): \(Self.describe(mode))")
                        return
                    }
                }
            }
            try await Task.sleep(for: Self.pollInterval)
        }
        throw Failure.timeout("applying display geometry")
    }

    private func logModes(of id: CGDirectDisplayID) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else {
            log("could not list the modes of display \(id)")
            return
        }
        let current = CGDisplayCopyDisplayMode(id).map(Self.describe) ?? "unknown"
        log("display \(id) offers \(modes.count) modes, current \(current)")
        for (index, mode) in modes.enumerated() {
            log("mode \(index): \(Self.describe(mode)), usable for desktop: \(mode.isUsableForDesktopGUI())")
        }
    }

    private func checkNotMirrored(_ id: CGDirectDisplayID) throws {
        if CGDisplayIsInMirrorSet(id) != 0 {
            log("mirror check failed, display \(id) is in a mirror set")
            throw Failure.mirrored
        }
        log("mirror check passed")
    }

    /// Throws when the helper is gone or a removal started while we were waiting.
    private func checkAlive(_ session: HelperSession) throws {
        if session.exited || session.terminated { throw Failure.lost }
        if teardownTask != nil || helper !== session { throw Failure.helper("Display creation was cancelled.") }
    }

    // MARK: Make main

    /// Moves ours to the origin in one session-scoped transaction and verifies
    /// `CGMainDisplayID()`. The display to restore was recorded in `create()`.
    func makeMain() async throws {
        guard case .ready(let id) = lifecycle.phase, teardownTask == nil, let session = helper else {
            throw lifecycle.phase == .blocked ? Failure.blocked : Failure.lost
        }
        let current = CGMainDisplayID()
        if previousMain == nil || previousMain == id { previousMain = current == id ? nil : current }
        log("main now \(current), will restore \(previousMain.map(String.init) ?? "none") on removal")
        if current != id {
            let result = Self.moveToOrigin(id)
            guard result == .success else {
                log("make main transaction failed, error \(result.rawValue)")
                throw Failure.mainNotSet
            }
        }
        let deadline = ContinuousClock.now + Self.mainVerifyTimeout
        while CGMainDisplayID() != id {
            try checkAlive(session)
            if ContinuousClock.now >= deadline {
                log("display \(id) is not main after 2 s, main is \(CGMainDisplayID())")
                throw Failure.mainNotSet
            }
            try await Task.sleep(for: Self.pollInterval)
        }
        try checkAlive(session)
        log("display \(id) is main")
    }

    // MARK: Session-scoped mirroring

    static func displayUUID(_ id: CGDirectDisplayID) -> String? {
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id) else { return nil }
        return CFUUIDCreateString(nil, uuid.takeRetainedValue()) as String
    }
    static func id(for uuid: String) -> CGDirectDisplayID? {
        onlineDisplays()?.first { displayUUID($0) == uuid }
    }
    private static func snapshotScreens() -> [ScreenState] {
        (onlineDisplays() ?? []).compactMap { id in
            guard let uuid = displayUUID(id), let mode = CGDisplayCopyDisplayMode(id) else { return nil }
            return ScreenState(id: id, uuid: uuid, mode: mode, origin: CGDisplayBounds(id).origin,
                               mirrorSource: CGDisplayMirrorsDisplay(id))
        }
    }
    private func configureMirror(_ ours: CGDirectDisplayID, snapshot: MirrorSnapshot,
                                 session: HelperSession, deadline: ContinuousClock.Instant) async throws {
        guard let target = Self.id(for: snapshot.target.uuid),
              SessionMirrorPolicy.allows(ours: ours, target: target, originalTargetSource: snapshot.target.mirrorSource,
                                         currentTargetSource: CGDisplayMirrorsDisplay(target), currentOurSource: CGDisplayMirrorsDisplay(ours)) else {
            throw Failure.mirrorSetup("The display arrangement changed or another mirror session is active. Disconnect it and try again.")
        }
        let expectedSource = snapshot.shouldMirror ? ours : kCGNullDirectDisplay
        if CGDisplayMirrorsDisplay(target) != expectedSource || CGDisplayMirrorsDisplay(ours) == target {
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let config else {
                throw Failure.mirrorSetup("Could not begin mirror configuration.")
            }
            var result = CGError.success
            if CGDisplayMirrorsDisplay(ours) == target {
                result = CGConfigureDisplayMirrorOfDisplay(config, ours, kCGNullDirectDisplay)
            }
            if result == .success { result = CGConfigureDisplayMirrorOfDisplay(config, target, expectedSource) }
            guard result == .success else {
                CGCancelDisplayConfiguration(config)
                throw Failure.mirrorSetup("The selected display cannot mirror the remote display (error \(result.rawValue)). Choose Extend Desktop to connect without mirroring.")
            }
            let applied = CGCompleteDisplayConfiguration(config, .forSession)
            guard applied == .success else { throw Failure.mirrorSetup("macOS rejected the mirror arrangement (error \(applied.rawValue)).") }
        }
        while CGDisplayMirrorsDisplay(target) != expectedSource || CGDisplayMirrorsDisplay(ours) != kCGNullDirectDisplay {
            try checkAlive(session)
            guard ContinuousClock.now < deadline else { throw Failure.timeout("verifying the mirror arrangement") }
            try await Task.sleep(for: Self.pollInterval)
        }
    }
    private func restoreMirrorSnapshot(_ snapshot: MirrorSnapshot) {
        guard let target = Self.id(for: snapshot.target.uuid) else {
            log("mirror restore: selected display disconnected; no display changed")
            return
        }
        // Removal of our source normally dissolves its mirror set. Never break a
        // different set the user or another app established during the session.
        guard CGDisplayMirrorsDisplay(target) == kCGNullDirectDisplay else {
            log("mirror restore skipped: target now belongs to another mirror set")
            return
        }
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            log("mirror restore could not begin")
            return
        }
        var result = CGError.success
        if let current = CGDisplayCopyDisplayMode(target), current.ioDisplayModeID != snapshot.target.mode.ioDisplayModeID {
            result = CGConfigureDisplayWithDisplayMode(config, target, snapshot.target.mode, nil)
        }
        // makeMain shifts active displays; put back their saved origins only.
        for saved in snapshot.displays where saved.mirrorSource == 0 && result == .success {
            guard let id = Self.id(for: saved.uuid), CGDisplayMirrorsDisplay(id) == 0 else { continue }
            let current = CGDisplayBounds(id).origin
            if current != saved.origin {
                result = CGConfigureDisplayOrigin(config, id, Int32(saved.origin.x.rounded()), Int32(saved.origin.y.rounded()))
            }
        }
        guard result == .success else {
            CGCancelDisplayConfiguration(config); log("mirror restore configuration failed: \(result.rawValue)")
            return
        }
        let applied = CGCompleteDisplayConfiguration(config, .forSession)
        let mode = CGDisplayCopyDisplayMode(target)
        log("mirror restore: result=\(applied.rawValue), target mode=\(mode.map(Self.describe) ?? "unavailable"), main=\(CGMainDisplayID())")
    }

    // MARK: Remove

    /// Full teardown with verified removal. Returns whether removal was confirmed.
    /// Safe to call at any time and from several callers at once.
    @discardableResult func remove() async -> Bool {
        if lifecycle.phase == .idle { return true }
        if let teardownTask { return await teardownTask.value }
        guard lifecycle.beginTeardown() else {
            // Only `.blocked` gets here: removal was never confirmed.
            return false
        }
        return await startTeardown().value
    }

    private func startTeardown() -> Task<Bool, Never> {
        // Created and stored synchronously on the main actor, so the task can't
        // start (and clear `teardownTask`) before it's stored.
        let task = Task { await self.performTeardown() }
        teardownTask = task
        return task
    }

    private func performTeardown() async -> Bool {
        let session = helper
        log("teardown started")

        if let session {
            if !session.exited {
                send(.stop, to: session)
                log("stop sent to helper \(session.pid)")
            }
            if await waitForExit(session, timeout: NativeDisplayTiming.stop) {
                log("helper exited")
            } else if session.signal(SIGTERM) {
                log("helper still running after 5 s, sent SIGTERM to \(session.pid)")
                if await waitForExit(session, timeout: NativeDisplayTiming.killGrace) {
                    log("helper exited after SIGTERM")
                } else if session.signal(SIGKILL) {
                    log("helper still running after 2 s, sent SIGKILL to \(session.pid)")
                    if await waitForExit(session, timeout: NativeDisplayTiming.killGrace) {
                        log("helper exited after SIGKILL")
                    } else {
                        log("helper did not exit after SIGKILL")
                    }
                }
            }
            if let confirmed = session.removedConfirmed {
                log("helper reported removal confirmed: \(confirmed)")
            }
            session.close()
            log("pipes closed, pings stopped")
            if helper === session { helper = nil }
        }

        let id = session?.reportedID ?? displayID
        let confirmed: Bool
        if session == nil && id == nil {
            // No helper ran in this cycle (for example it failed to launch), so there is no display of ours.
            log("no helper was running")
            confirmed = true
        } else {
            confirmed = await confirmRemoval(id, serial: session?.serial)
        }
        log(confirmed ? "removal confirmed" : "removal NOT confirmed, new displays blocked until it is gone")
        unconfirmedDisplay = confirmed ? nil : (id, session?.serial)

        if confirmed, let snapshot = mirrorSnapshot {
            restoreMirrorSnapshot(snapshot)
        } else if confirmed, let previous = previousMain, previous != id {
            restoreMain(previous)
        }
        mirrorSnapshot = nil
        previousMain = nil
        displayID = nil
        lifecycle.teardownFinished(removalConfirmed: confirmed)
        teardownTask = nil
        log("teardown finished")
        if lifecycle.phase == .blocked { onBlocked?() }
        return confirmed
    }

    /// Our display counts as removed only when a successful online-list read shows
    /// neither our ID nor any display with our vendor/product/serial identity.
    /// The identity check covers a display the helper made but never reported.
    private func confirmRemoval(_ id: CGDirectDisplayID?, serial: UInt32?) async -> Bool {
        let deadline = ContinuousClock.now + Self.removalPollTimeout
        while true {
            if Self.isGone(id, serial: serial) { return true }
            if ContinuousClock.now >= deadline { return false }
            await pause(Self.pollInterval)
        }
    }

    /// True only when the online list could be read and holds neither this
    /// display ID nor any display with our vendor, product and serial.
    nonisolated private static func isGone(_ id: CGDirectDisplayID?, serial: UInt32?) -> Bool {
        guard let online = onlineDisplays() else { return false }
        return !online.contains { candidate in
            candidate == id || (serial.map { hasOurIdentity(candidate, serial: $0) } ?? false)
        }
    }

    /// For Test Display, which must not change the main display: if macOS made
    /// ours main when it appeared, put the recorded main display back now.
    func keepPreviousMain() {
        guard case .ready(let id) = lifecycle.phase, CGMainDisplayID() == id, let previous = previousMain, previous != id else { return }
        log("macOS made display \(id) main on creation")
        restoreMain(previous)
    }

    private func restoreMain(_ previous: CGDirectDisplayID) {
        guard Self.onlineDisplays()?.contains(previous) == true else {
            log("previous main display \(previous) is offline, leaving main to macOS")
            return
        }
        guard CGMainDisplayID() != previous else {
            log("previous main display \(previous) is already main")
            return
        }
        let result = Self.moveToOrigin(previous)
        log("restored previous main display \(previous), error \(result.rawValue), main now \(CGMainDisplayID())")
    }

    private func waitForExit(_ session: HelperSession, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !session.exited {
            if ContinuousClock.now >= deadline { return false }
            await pause(Self.pollInterval)
        }
        return true
    }

    /// Sleep that never turns into a busy loop. Teardown isn't cancelled by us,
    /// but if it ever were, `Task.sleep` would return at once on every call.
    private func pause(_ duration: Duration) async {
        if (try? await Task.sleep(for: duration)) == nil {
            let (seconds, attoseconds) = duration.components
            usleep(UInt32(seconds * 1_000_000 + attoseconds / 1_000_000_000_000))
        }
    }

    // MARK: Helper process

    private func spawnHelper(spec: DisplaySpec) throws -> HelperSession {
        guard let executable = Bundle.main.executableURL else {
            throw Failure.helper("The host executable could not be found.")
        }
        let process = Process()
        process.executableURL = executable
        process.arguments = [DisplayHelper.argument]
        let input = Pipe(), output = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = errors

        let session = HelperSession(process: process, input: HelperInput(input.fileHandleForWriting), serial: spec.serial)

        // Strong captures: the controller lives for the whole app, and these closures
        // end when the helper exits (handler fires once, reader hits EOF).
        process.terminationHandler = { [self, session] finished in
            let status = finished.terminationStatus
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.helperExited(session, status: status) }
            }
        }
        // Held until the session closes, so App Nap can't throttle the host
        // (and with it the pings) while a helper is running.
        session.activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiated,
            reason: "Mac Mirroring Display helper is running"
        )
        do {
            try process.run()
        } catch {
            session.close()
            throw Failure.helper("The display helper could not start: \(error.localizedDescription)")
        }
        session.pid = process.processIdentifier
        helper = session
        log("helper started, pid \(session.pid)")

        Self.readLines(from: output.fileHandleForReading, name: "display-helper-stdout") { [self, session] line in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.handleLine(line, from: session) }
            }
        }
        Self.readLines(from: errors.fileHandleForReading, name: "display-helper-stderr") { line in
            HostLog.write("Native display: \(line)")
        }
        return session
    }

    /// Pings come from a background timer, not the main actor, so a busy main
    /// thread can't starve the helper's heartbeat. The timer only touches the
    /// thread-safe `HelperInput`, which refuses writes once it is closed.
    private func startPings(_ session: HelperSession) {
        let line = HelperLine.encode(HelperCommand.ping)
        guard !line.isEmpty else {
            log("could not encode helper ping")
            return
        }
        let input = session.input
        let interval = NativeDisplayTiming.heartbeatInterval
        let (seconds, attoseconds) = interval.components
        let milliseconds = Int(seconds) * 1000 + Int(attoseconds / 1_000_000_000_000_000)
        let timer = DispatchSource.makeTimerSource(queue: Self.pingQueue)
        timer.schedule(deadline: .now() + .milliseconds(milliseconds), repeating: .milliseconds(milliseconds))
        timer.setEventHandler { input.write(line + "\n") }
        session.pingTimer = timer
        timer.resume()
    }

    nonisolated private static let pingQueue = DispatchQueue(label: "com.macmirroring.display-helper-ping", qos: .userInitiated)

    private func send(_ command: HelperCommand, to session: HelperSession) {
        let line = HelperLine.encode(command)
        guard !line.isEmpty else {
            log("could not encode helper command")
            return
        }
        session.write(line + "\n")
    }

    private func handleLine(_ line: String, from session: HelperSession) {
        guard let event = HelperLine.event(line) else {
            log("ignored unreadable helper line (\(line.utf8.count) bytes)")
            return
        }
        switch event {
        case .oriented(let request, let accepted):
            session.orientationReply = (request, accepted)
        case .created(let id):
            session.reportedID = id
            log("helper reported created \(id)")
        case .failed(let message):
            session.failure = message
            log("helper reported failure: \(message)")
        case .terminated:
            session.terminated = true
            log("helper reported the display was terminated by the system")
            handleUnexpectedLoss(of: session)
        case .removed(let confirmed):
            session.removedConfirmed = confirmed
            log("helper reported removed, confirmed: \(confirmed)")
        }
    }

    private func helperExited(_ session: HelperSession, status: Int32) {
        session.exited = true
        log("helper \(session.pid) exited with status \(status)")
        handleUnexpectedLoss(of: session)
    }

    /// Lost path: only for the live helper of a display that finished creation,
    /// with no removal under way. A loss during `create()` fails that call instead.
    private func handleUnexpectedLoss(of session: HelperSession) {
        guard helper === session, !createInFlight, teardownTask == nil,
              case .ready = lifecycle.phase else { return }
        guard lifecycle.lost() else { return }
        log("display lost unexpectedly, tearing down")
        let task = startTeardown()
        Task { [weak self] in
            _ = await task.value
            self?.onLost?(Self.lostMessage)
        }
    }

    /// Reads newline-separated text on its own thread until EOF. The thread owns
    /// the read end and closes it at EOF, so no other thread can close it under
    /// a blocked read.
    nonisolated private static func readLines(from handle: FileHandle, name: String, onLine: @escaping @Sendable (String) -> Void) {
        let fd = handle.fileDescriptor
        let thread = Thread {
            var pending: [UInt8] = []
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count < 0 && errno == EINTR { continue }
                if count <= 0 { break }
                pending.append(contentsOf: buffer[0..<count])
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[..<newline], as: UTF8.self)
                    pending.removeSubrange(...newline)
                    if !line.isEmpty { onLine(line) }
                }
            }
            if !pending.isEmpty { onLine(String(decoding: pending, as: UTF8.self)) }
            try? handle.close()
        }
        thread.name = name
        thread.start()
    }

    // MARK: CoreGraphics

    /// nil when `CGGetOnlineDisplayList` fails, which never counts as "removed".
    nonisolated private static func onlineDisplays() -> [CGDirectDisplayID]? {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count) + 4)
        guard CGGetOnlineDisplayList(UInt32(ids.count), &ids, &count) == .success else { return nil }
        return Array(ids.prefix(Int(count)))
    }

    nonisolated private static func hasOurIdentity(_ id: CGDirectDisplayID, serial: UInt32) -> Bool {
        let spec = DisplaySpec.iPadRetina(serial: serial)
        return CGDisplayVendorNumber(id) == spec.vendorID
            && CGDisplayModelNumber(id) == spec.productID
            && CGDisplaySerialNumber(id) == serial
    }

    nonisolated private static func isRetinaMode(_ mode: CGDisplayMode, portrait: Bool = false) -> Bool {
        var spec = DisplaySpec.iPadRetina(serial: 1)
        if portrait { swap(&spec.logicalWidth, &spec.logicalHeight) }
        let refresh = mode.refreshRate == 0 ? 60 : mode.refreshRate
        return mode.width == Int(spec.logicalWidth)
            && mode.height == Int(spec.logicalHeight)
            && mode.pixelWidth == Int(spec.logicalWidth) * 2
            && mode.pixelHeight == Int(spec.logicalHeight) * 2
            && abs(refresh - spec.refreshRate) < 0.5
    }

    nonisolated private static func retinaMode(of id: CGDirectDisplayID, portrait: Bool = false) -> CGDisplayMode? {
        let options = [kCGDisplayShowDuplicateLowResolutionModes as String: true] as CFDictionary
        guard let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] else { return nil }
        return modes.first { isRetinaMode($0, portrait: portrait) }
    }

    nonisolated private static func describe(_ mode: CGDisplayMode) -> String {
        "\(mode.width)x\(mode.height) (\(mode.pixelWidth)x\(mode.pixelHeight) px) @ \(mode.refreshRate) Hz"
    }

    /// One `.forSession` transaction: `target` goes to (0,0) and every other active
    /// display shifts by the same amount, keeping the arrangement. Displays that
    /// mirror another follow their source and aren't touched.
    nonisolated private static func moveToOrigin(_ target: CGDirectDisplayID) -> CGError {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success else { return .failure }
        var active = [CGDirectDisplayID](repeating: 0, count: Int(count) + 4)
        guard CGGetActiveDisplayList(UInt32(active.count), &active, &count) == .success else { return .failure }
        active = Array(active.prefix(Int(count)))

        let origin = CGDisplayBounds(target).origin
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else { return .failure }
        var result = CGConfigureDisplayOrigin(config, target, 0, 0)
        for other in active where other != target && result == .success {
            guard CGDisplayMirrorsDisplay(other) == kCGNullDirectDisplay else { continue }
            let bounds = CGDisplayBounds(other).origin
            result = CGConfigureDisplayOrigin(
                config, other,
                Int32((bounds.x - origin.x).rounded()),
                Int32((bounds.y - origin.y).rounded())
            )
        }
        guard result == .success else {
            CGCancelDisplayConfiguration(config)
            return result
        }
        return CGCompleteDisplayConfiguration(config, .forSession)
    }

    private func log(_ message: String) {
        HostLog.write("Native display: \(message)")
    }
}

/// One spawned helper process and the parent's end of its stdin. Main actor only,
/// except that the process and reader threads hand events back via the main queue.
@MainActor private final class HelperSession {
    let process: Process
    let serial: UInt32
    let input: HelperInput
    var pid: pid_t = 0
    var pingTimer: DispatchSourceTimer?
    var activity: NSObjectProtocol?
    var orientationReply: (request: UUID, accepted: Bool)?
    var reportedID: UInt32?
    var failure: String?
    var terminated = false
    var removedConfirmed: Bool?
    var exited = false

    init(process: Process, input: HelperInput, serial: UInt32) {
        self.process = process
        self.input = input
        self.serial = serial
    }

    func write(_ text: String) {
        input.write(text)
    }

    /// Signals only this session's own child, and only while Foundation still
    /// reports it running (i.e. not yet reaped, so the PID can't have been reused).
    func signal(_ signal: Int32) -> Bool {
        guard pid > 0, !exited, process.isRunning else { return false }
        return kill(pid, signal) == 0
    }

    /// Stops pings, closes our end of stdin (the helper then sees EOF) and ends
    /// the App Nap activity. stdout/stderr read ends are closed by their reader
    /// threads at EOF. Idempotent.
    func close() {
        pingTimer?.cancel()
        pingTimer = nil
        input.close()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }
}

/// The parent's end of a helper's stdin, shared by the main actor and the ping
/// timer's queue. Every write and the close run under one lock, so no write can
/// reach the fd after it is closed (or after its number is reused).
private final class HelperInput: @unchecked Sendable {
    private let handle: FileHandle
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    init(_ handle: FileHandle) {
        self.handle = handle
        self.fd = handle.fileDescriptor
        // A dead helper must never kill the host: no SIGPIPE on this fd, and writes
        // never block. Every message is far below PIPE_BUF, so each write is
        // all-or-nothing.
        _ = fcntl(fd, F_SETNOSIGPIPE, 1)
        let flags = fcntl(fd, F_GETFL)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }
    }

    /// Plain write(2). Errors (EPIPE once the helper is gone, EAGAIN if its pipe is
    /// full) are ignored; `FileHandle.write(_: Data)` would raise instead.
    func write(_ text: String) {
        let bytes = Array(text.utf8)
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            if written > 0 { offset += written; continue }
            if written < 0 && errno == EINTR { continue }
            return
        }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        try? handle.close()
    }
}
