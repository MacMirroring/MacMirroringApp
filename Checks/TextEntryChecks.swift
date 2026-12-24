import Foundation
@main struct TextEntryChecks {
    static func main() throws {
        precondition(TextFieldPolicy.supports(role: "AXTextField", subrole: "", enabled: true))
        precondition(!TextFieldPolicy.supports(role: "AXTextField", subrole: "AXSecureTextField", enabled: true))
        precondition(!TextFieldPolicy.supports(role: "AXTextField", subrole: "", enabled: false))
        precondition(!TextFieldPolicy.supports(role: "AXStaticText", subrole: "", enabled: true))
        let id = UUID().uuidString, target = UUID().uuidString
        let input = RemoteTextInsertion(request: id, target: target, text: "Hello from Scribble 👋")
        precondition(input.valid)
        // A Return asked for by one send must never fire for a later one.
        var pending = PendingReturn()
        pending.sent("first", pressReturn: true)
        pending.sent("second", pressReturn: false) // the first was cancelled, timed out or disconnected
        precondition(!pending.take(RemoteTextResult(request: "second", success: true, message: "")))
        pending.sent("third", pressReturn: true)
        precondition(!pending.take(RemoteTextResult(request: "second", success: true, message: "")))
        precondition(pending.take(RemoteTextResult(request: "third", success: true, message: "")))
        precondition(!pending.take(RemoteTextResult(request: "third", success: true, message: "")))
        pending.sent("fourth", pressReturn: true)
        precondition(!pending.take(RemoteTextResult(request: "fourth", success: false, message: "")))
        precondition(!RemoteTextInsertion(request: "invalid", target: target, text: "hello").valid)
        precondition(!RemoteTextInsertion(request: id, target: target, text: "").valid)
        precondition(!RemoteTextInsertion(request: id, target: target, text: "hello\0world").valid)
        precondition(!RemoteTextInsertion(request: id, target: target, text: String(repeating: "é", count: 4097)).valid)
        let decoded = try JSONDecoder().decode(RemoteTextInsertion.self, from: JSONEncoder().encode(input))
        precondition(decoded.text == input.text && decoded.target == target)
        let text = String(repeating: "English words 👨‍👩‍👧‍👦 é\n", count: 100)
        let chunks = UnicodeTextChunks.make(text)
        precondition(chunks.allSatisfy { !$0.isEmpty && $0.count <= 16 })
        precondition(chunks.allSatisfy { String(decoding: $0, as: UTF16.self).utf16.count == $0.count })
        precondition(String(decoding: chunks.flatMap { $0 }, as: UTF16.self) == text)
        precondition(TextDraftAcknowledgement.remaining(current: "Hello new words", sent: "Hello ") == "new words")
        precondition(TextDraftAcknowledgement.remaining(current: "👋 café next", sent: "👋 café ") == "next")
        precondition(TextDraftAcknowledgement.remaining(current: "sent", sent: "sent") == "")
        precondition(TextDraftAcknowledgement.remaining(current: "corrected text", sent: "original text") == nil)
        precondition(TextDraftAcknowledgement.remaining(current: "short", sent: "shorter") == nil)
        print("PASS: confirmed-prefix removal preserves new Unicode text and rejects in-flight corrections/deletions")
        print("PASS: field/request tokens, UTF-8 size bounds, malformed input rejection, transport round-trip and Unicode-safe event chunks")
    }
}
