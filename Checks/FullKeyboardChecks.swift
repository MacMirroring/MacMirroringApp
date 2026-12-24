import Foundation
@main struct FullKeyboardChecks {
    static func main() {
        let keys = FullKeyboardLayout.keys
        precondition(Set(keys.map(\.code)).count == keys.count)
        for key in keys {
            precondition(key.frame.minX >= 0 && key.frame.maxX <= 14.5 && key.frame.minY >= 0 && key.frame.maxY <= 6)
            for other in keys where other.code != key.code {
                precondition(key.frame.intersection(other.frame).isEmpty || key.frame.intersection(other.frame).isNull)
            }
        }
        for code in 4...29 { precondition(keys.contains{$0.code == code}) }
        for code in 58...69 { precondition(keys.first{$0.code == code}?.frame.minY == 0) }
        let up = keys.first{$0.code == 82}!.frame, down = keys.first{$0.code == 81}!.frame
        precondition(up.minX == down.minX && up.maxY == down.minY)
        precondition(keys.first{$0.code == 80}!.frame.minY == down.minY)
        precondition(keys.first{$0.code == 79}!.frame.minY == down.minY)
        let phoneLetters = FullKeyboardLayout.phoneKeys(functionPage: false)
        let phoneFunctions = FullKeyboardLayout.phoneKeys(functionPage: true)
        for (page, rows) in [(phoneLetters, 4.0), (phoneFunctions, 6.0)] {
            precondition(page.allSatisfy { $0.frame.minY >= 0 && $0.frame.maxY <= rows && $0.frame.maxX <= 14.50001 })
            precondition(page.contains { $0.code == 42 } && page.contains { $0.code == 227 })
            let up = page.first { $0.code == 82 }!.frame
            let down = page.first { $0.code == 81 }!.frame
            let left = page.first { $0.code == 80 }!.frame
            let right = page.first { $0.code == 79 }!.frame
            let shift = page.first { $0.code == 229 }!.frame
            precondition(up.minX == down.minX && up.maxY == down.minY)
            precondition(down.minY == rows - 1 && down.height == 1)
            precondition(left == down.offsetBy(dx: -down.width, dy: 0))
            precondition(right == down.offsetBy(dx: down.width, dy: 0) && right.maxX == 14.5)
            precondition(shift.maxX == up.minX && shift.minY == up.minY)
            for key in page {
                precondition(page.filter { $0.frame.intersects(key.frame) }.count == 1)
            }
        }
        precondition(!phoneLetters.contains { (30...39).contains($0.code) || (58...69).contains($0.code) })
        precondition((58...69).allSatisfy { code in phoneFunctions.contains { $0.code == code } })
        precondition((4...29).allSatisfy { code in phoneFunctions.contains { $0.code == code } })
        precondition((30...39).allSatisfy { code in phoneFunctions.contains { $0.code == code } })
        precondition(phoneLetters.contains { $0.code == 56 && $0.label == "/" })
        var state = FullKeyboardState()
        precondition(state.begin(227) == [.init(code:227,down:true,modifiers:1<<20)])
        precondition(state.end(227).isEmpty && state.selected(227))
        precondition(state.begin(26) == [.init(code:26,down:true,modifiers:1<<20)])
        precondition(state.end(26) == [.init(code:26,down:false,modifiers:1<<20),.init(code:227,down:false,modifiers:0)])
        precondition(state.modifiers == 0)
        for secondShift in [225, 229] {
            _ = state.begin(225)
            precondition(state.end(225).isEmpty)
            precondition(state.begin(secondShift) == [.init(code:225,down:false,modifiers:0)])
            precondition(state.end(secondShift).isEmpty && state.modifiers == 0)
        }
        _ = state.begin(225); _ = state.begin(4)
        precondition(state.end(4).count == 1 && state.modifiers == 1<<17)
        precondition(state.end(225) == [.init(code:225,down:false,modifiers:0)])
        _ = state.begin(226); _ = state.end(226)
        precondition(state.begin(226) == [.init(code:226,down:false,modifiers:0)])
        precondition(state.end(226).isEmpty)
        _ = state.begin(255); _ = state.end(255)
        precondition(state.begin(80).first?.code == 74)
        precondition(state.end(80).map(\.code) == [74,255])
        _ = state.begin(255); _ = state.begin(79); _ = state.end(255)
        precondition(state.end(79).first?.code == 77) // key-up matches transformed key-down.
        _ = state.begin(224); _ = state.begin(227); _ = state.begin(4)
        let releases = state.cancel()
        precondition(releases.map(\.code) == [4,224,227] && releases.allSatisfy{!$0.down})
        precondition(state.modifiers == 0 && state.held.isEmpty && state.latched.isEmpty)
        _ = state.begin(225)
        precondition(state.end(225,cancelled:true).count == 1 && !state.selected(225))
        // A lost release must not swallow the next tap of the same key.
        _ = state.begin(4)
        precondition(state.begin(4).map(\.down) == [false,true])
        _ = state.end(4)
        _ = state.begin(225)
        precondition(state.begin(225).map(\.down) == [false,true])
        _ = state.cancel()
        precondition(state.held.isEmpty && state.latched.isEmpty)
        print("PASS compact Mac keyboard geometry, F-row, inverted-T, modifier latch/chord/unlatch, Fn navigation and cancellation releases")
    }
}
