// Run: xcrun swiftc -parse-as-library Shared/Wire.swift Shared/AudioPacket.swift Shared/LowBandwidthAudio.swift Viewer/RemoteDragOut.swift Checks/ViewerDragOutChecks.swift -o /tmp/viewer-drag-out-checks && /tmp/viewer-drag-out-checks
import AppKit

@main struct ViewerDragOutChecks {
    @MainActor static func main() {
        // The session lets go of a drag once its files have arrived, often before the drop.
        // The promise must keep whatever writes the file alive until then.
        var items: [NSDraggingItem] = []
        autoreleasepool {
            let drag = RemoteDragOut(RemoteDrag(id: UUID(), items: [.init(name: "a.txt", folder: false, size: 3)])) { _, _ in }
            items = drag.draggingItems(at: .zero)
        }
        let promise = items[0].item as? NSFilePromiseProvider
        precondition(promise != nil, "an item not yet copied is a promise")
        precondition(promise?.delegate != nil, "the promise lost its writer before the drop")
        print("Viewer drag-out checks passed")
    }
}
