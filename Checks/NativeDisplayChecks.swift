// Run: xcrun swiftc -parse-as-library -module-cache-path /tmp/mirroring-module-cache "Mac/NativeDisplayModel.swift" "Checks/NativeDisplayChecks.swift" -o /tmp/native-display-checks && /tmp/native-display-checks
import Foundation

@main struct NativeDisplayChecks {
    static func main() {
        precondition(SessionMirrorPolicy.allows(ours: 10, target: 2, originalTargetSource: 0, currentTargetSource: 0, currentOurSource: 0))
        precondition(SessionMirrorPolicy.allows(ours: 10, target: 2, originalTargetSource: 0, currentTargetSource: 10, currentOurSource: 0))
        precondition(SessionMirrorPolicy.allows(ours: 10, target: 2, originalTargetSource: 0, currentTargetSource: 0, currentOurSource: 2))
        precondition(!SessionMirrorPolicy.allows(ours: 10, target: 2, originalTargetSource: 7, currentTargetSource: 10, currentOurSource: 0), "Never take a pre-existing mirror group")
        precondition(!SessionMirrorPolicy.allows(ours: 10, target: 2, originalTargetSource: 0, currentTargetSource: 7, currentOurSource: 0), "Do not overwrite a new third-party mirror group")
        precondition(!SessionMirrorPolicy.allows(ours: 10, target: 2, originalTargetSource: 0, currentTargetSource: 0, currentOurSource: 7))
        precondition(!SessionMirrorPolicy.allows(ours: 2, target: 2, originalTargetSource: 0, currentTargetSource: 0, currentOurSource: 0))
        print("PASS: selected mirror ownership, already-correct/reversed pair, and third-party/self-mirror rejection")
        // protocolRoundTrip
        let spec = DisplaySpec.iPadRetina(serial: 42)
        precondition(spec.logicalWidth == 1376 && spec.logicalHeight == 1032 && spec.refreshRate == 60)
        precondition(spec.vendorID == 0x4D4D && spec.productID == 0x0001 && spec.name == "Mac Mirroring Display")
        let upright = DisplaySpec.iPadRetina(serial:42, portrait:true)
        precondition(upright.logicalWidth == 1032 && upright.logicalHeight == 1376)
        precondition(upright.widthMillimeters == spec.heightMillimeters && upright.heightMillimeters == spec.widthMillimeters)
        precondition(upright.vendorID == spec.vendorID && upright.productID == spec.productID && upright.serial == spec.serial)
        precondition(HelperLine.command(HelperLine.encode(HelperCommand.create(upright))) == .create(upright))
        for c in [HelperCommand.create(spec), .orient(portrait:true, request:UUID()), .resize(width:1032, height:800, request:UUID()), .ping, .stop] {
            let line = HelperLine.encode(c)
            precondition(!line.contains("\n"))
            precondition(HelperLine.command(line) == c)
        }
        for e in [HelperEvent.oriented(request:UUID(), accepted:true), HelperEvent.created(displayID: 7), .failed("x"), .terminated, .removed(confirmed: false)] {
            precondition(HelperLine.event(HelperLine.encode(e)) == e)
        }
        precondition(HelperLine.command("garbage") == nil && HelperLine.event("") == nil)

        // noDoubleCreate
        var l = NativeDisplayLifecycle()
        precondition(l.beginCreate())
        precondition(!l.beginCreate(), "second create while creating")
        precondition(l.created(5))
        precondition(l.phase == .ready(5))
        precondition(!l.beginCreate())

        // doubleStopIdempotent
        precondition(l.beginTeardown())
        precondition(!l.beginTeardown())
        l.teardownFinished(removalConfirmed: true)
        precondition(l.phase == .idle)

        // lateCreationIsReleased
        precondition(l.beginCreate())
        precondition(l.beginTeardown())
        precondition(!l.created(9), "created after stop must be released")
        l.teardownFinished(removalConfirmed: true)

        // failureThenFreshCreateAllowed
        precondition(l.beginCreate())
        precondition(l.beginTeardown())
        l.teardownFinished(removalConfirmed: true)
        precondition(l.beginCreate(), "a new connection may try again after an ordinary failure")

        // helperLossEndsWithoutRecreate
        precondition(l.created(3))
        precondition(l.lost())
        precondition(l.phase == .tearingDown)
        precondition(!l.beginCreate())

        // unconfirmedRemovalBlocks
        l.teardownFinished(removalConfirmed: false)
        precondition(l.phase == .blocked)
        precondition(!l.beginCreate() && !l.beginTeardown() && !l.lost())

        // lateRemovalUnblocks: only from .blocked, and only once
        precondition(l.lateRemovalConfirmed())
        precondition(l.phase == .idle)
        precondition(!l.lateRemovalConfirmed())
        precondition(l.beginCreate())
        precondition(!l.lateRemovalConfirmed(), "never unblocks a live cycle")

        // heartbeat
        var h = HeartbeatWatch(timeout: 3)
        h.received(at: 10)
        precondition(!h.expired(at: 12.9))
        precondition(h.expired(at: 13.1))

        print("NativeDisplayChecks passed")
    }
}
