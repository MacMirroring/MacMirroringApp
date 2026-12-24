import AppKit
import CoreGraphics

@main struct ArrowFlagsChecks {
    static func main() throws {
        var events: [CGEvent] = []
        let host = MacInput(postEvent: { events.append($0) }, trusted: { true })
        let identities: UInt = (1 << 21) | (1 << 23)
        let control: UInt = 1 << 18
        for code in 79...82 {
            for down in [true, false] {
                // Exercise the same encoding, decoding and host event generation
                // as the deployed client, without posting anything to the OS.
                let packet = RemoteInput(kind: "key", code: code, down: down, modifiers: control).withMacArrowFlags
                let decoded = try JSONDecoder().decode(RemoteInput.self, from: JSONEncoder().encode(packet))
                host.receive(decoded)
                let event = events.last!
                precondition(event.flags.rawValue == UInt64(control | identities))
                precondition(event.type == (down ? .keyDown : .keyUp))
                precondition(event.getIntegerValueField(.keyboardEventKeycode) == Int64(MacInput.keyMap[code]!))
            }
        }
        for code in [4, 26, 68, 224] {
            let input = RemoteInput(kind: "key", code: code, down: true, modifiers: control).withMacArrowFlags
            precondition(input.modifiers == control, "Non-arrow keys must preserve flags")
        }
        precondition(RemoteInput(kind: "button", code: 79).withMacArrowFlags.modifiers == 0)
        print("PASS: all four arrows, down/up, native flags, control preserved, wire round trip and actual host event output; other keys/buttons unchanged")
    }
}
