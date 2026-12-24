import Foundation

enum H264AccessUnit {
    // AVCC uses four-byte big-endian NAL lengths. Resume only at an IDR access unit.
    static func containsIDR(_ data: Data) -> Bool {
        var offset = data.startIndex
        while offset + 4 < data.endIndex {
            let count = data[offset..<offset + 4].reduce(0) { ($0 << 8) | Int($1) }; offset += 4
            guard count > 0, count <= data.endIndex - offset else { return false }
            if data[offset] & 0x1f == 5 { return true }
            offset += count
        }
        return false
    }
}
