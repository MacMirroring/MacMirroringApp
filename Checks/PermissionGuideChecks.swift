import Foundation

/// macOS 27.3 moved control of the Mac to a list that takes no drops, so the card must not ask for one.
@main @MainActor struct PermissionGuideChecks {
    static func main() {
        let old = OperatingSystemVersion(majorVersion: 27, minorVersion: 2, patchVersion: 9)
        let new = OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0)
        let later = OperatingSystemVersion(majorVersion: 28, minorVersion: 0, patchVersion: 0)
        typealias Kind = PermissionGuide.Kind
        precondition(Kind.accessibility.offersDrag(on: old))
        precondition(!Kind.accessibility.offersDrag(on: new))
        precondition(!Kind.accessibility.offersDrag(on: later))
        precondition(Kind.accessibility.detail(on: new).contains("Click +"))
        precondition(Kind.accessibility.detail(on: new).contains("Override System Protections, not Choose Apps"))
        precondition(Kind.accessibility.detail(on: new).contains("OK"))
        // Only claims the code backs up: the app does see the screen, so never say it has no access.
        precondition(PermissionGuide.privacyPromise.contains("collects nothing"))
        precondition(!PermissionGuide.privacyPromise.contains("no access"))
        precondition(!Kind.accessibility.detail(on: old).contains("Click +"))
        // Screen Recording: on 27.3 only adding with + saved a grant; an old entry's switch can look right.
        precondition(Kind.screenRecording.offersDrag(on: old))
        precondition(!Kind.screenRecording.offersDrag(on: new))
        precondition(Kind.screenRecording.detail(on: new).contains("click +"))
        precondition(Kind.screenRecording.detail(on: new).contains("remove it with −"))
        precondition(Kind.screenRecording.switchedOnDetail(on: new).contains("remove it with −"), "no restart-only dead end")
        precondition(!Kind.screenRecording.switchedOnDetail(on: old).contains("−"))
        print("Permission guide checks passed")
    }
}
