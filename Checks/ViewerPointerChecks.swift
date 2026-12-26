// Run: xcrun swiftc -parse-as-library Shared/Wire.swift Shared/AudioPacket.swift Shared/LowBandwidthAudio.swift Viewer/ViewerPointer.swift Checks/ViewerPointerChecks.swift -o /tmp/viewer-pointer-checks && /tmp/viewer-pointer-checks
import AppKit

@main struct ViewerPointerChecks {
    static func main() {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 48, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let png = bitmap.representation(using: .png, properties: [:])!
        func packet(width: Double = 24, height: Double = 24, hotX: Double = 12, png data: Data) -> Data {
            try! JSONEncoder().encode(NativeCursor(png: data, width: width, height: height, hotX: hotX, hotY: 11))
        }

        let cursor = remoteCursor(from: packet(png: png))
        precondition(cursor?.image.size == NSSize(width: 24, height: 24))
        precondition(cursor?.hotSpot == NSPoint(x: 12, y: 11))
        precondition(remoteCursor(from: packet(width: 0, png: png)) == nil)
        precondition(remoteCursor(from: packet(width: 500, png: png)) == nil)
        precondition(remoteCursor(from: packet(png: Data([1, 2, 3]))) == nil)
        precondition(remoteCursor(from: Data("junk".utf8)) == nil)

        let video = CGRect(x: 100, y: 50, width: 800, height: 400)
        precondition(normalizedDropPoint(CGPoint(x: 500, y: 250), in: video) == CGPoint(x: 0.5, y: 0.5))
        precondition(normalizedDropPoint(CGPoint(x: 99, y: 250), in: video) == nil)
        precondition(normalizedDropPoint(CGPoint(x: 500, y: 451), in: video) == nil)
        precondition(normalizedDropPoint(.zero, in: .zero) == nil)
        // A dragged file leaves through the window's video edge; full screen only through the sides,
        // so the remote menu bar and Dock stay reachable.
        let screen = CGRect(x: 0, y: 0, width: 1000, height: 600)
        let windowed = CGRect(x: 0, y: 20, width: 1000, height: 560)
        precondition(!dragLeavesViewer(CGPoint(x: 500, y: 300), video: windowed, bounds: screen, fullScreen: false))
        precondition(dragLeavesViewer(CGPoint(x: -40, y: 300), video: windowed, bounds: screen, fullScreen: false))
        precondition(dragLeavesViewer(CGPoint(x: 500, y: 700), video: windowed, bounds: screen, fullScreen: false))
        precondition(dragLeavesViewer(CGPoint(x: 999, y: 300), video: windowed, bounds: screen, fullScreen: false))
        precondition(dragLeavesViewer(CGPoint(x: 999, y: 300), video: windowed, bounds: screen, fullScreen: true))
        precondition(dragLeavesViewer(CGPoint(x: 0.5, y: 300), video: windowed, bounds: screen, fullScreen: true))
        precondition(!dragLeavesViewer(CGPoint(x: 500, y: 0), video: windowed, bounds: screen, fullScreen: true))
        precondition(!dragLeavesViewer(CGPoint(x: 500, y: 599), video: windowed, bounds: screen, fullScreen: true))

        print("Viewer pointer checks passed")
    }
}
