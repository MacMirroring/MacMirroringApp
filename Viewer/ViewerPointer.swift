import AppKit

/// The remote Mac's pointer, from the artwork it sends.
func remoteCursor(from data: Data) -> NSCursor? {
    guard data.count <= 262_144, let native = try? JSONDecoder().decode(NativeCursor.self, from: data),
          native.width.isFinite, native.height.isFinite, native.hotX.isFinite, native.hotY.isFinite,
          native.width > 0, native.width <= 128, native.height > 0, native.height <= 128,
          let image = NSImage(data: native.png) else { return nil }
    image.size = NSSize(width: native.width, height: native.height)
    return NSCursor(image: image, hotSpot: NSPoint(x: native.hotX, y: native.hotY))
}

/// Where a drop lands on the remote display, or nil when it misses the video.
func normalizedDropPoint(_ point: CGPoint, in video: CGRect) -> CGPoint? {
    guard video.width > 0, video.height > 0, video.contains(point) else { return nil }
    return CGPoint(x: (point.x - video.minX) / video.width, y: (point.y - video.minY) / video.height)
}

/// Whether a drag of remote files at `point` should become a real drag on this Mac.
func dragLeavesViewer(_ point: CGPoint, video: CGRect, bounds: CGRect, fullScreen: Bool) -> Bool {
    // Full screen clamps the pointer to the screen, so only the side edges count there.
    if fullScreen { return point.x <= bounds.minX + 2 || point.x >= bounds.maxX - 2 }
    return !video.insetBy(dx: 2, dy: 2).contains(point)
}
