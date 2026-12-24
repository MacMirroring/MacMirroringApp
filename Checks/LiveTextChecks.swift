import Foundation

@main enum LiveTextChecks {
    static func main() throws {
        let target = UUID().uuidString
        func check(_ old: String, _ new: String, _ removed: String, _ inserted: String) {
            let edit = RemoteLiveTextEdit.delta(from: old, to: new, target: target)!
            precondition(edit.valid && edit.remove == removed && edit.insert == inserted)
            precondition(String(old.dropLast(edit.remove.count)) + edit.insert == new)
        }
        check("", "Hello", "", "Hello")
        check("teh", "the", "eh", "he")
        check("Hello", "Hell", "o", "")
        check("Hi 👨‍👩‍👧‍👦", "Hi ", "👨‍👩‍👧‍👦", "")
        check("café", "café!", "", "!")
        check("line", "line\n", "", "\n")
        check("hello world", "Hello world", "hello world", "Hello world")
        precondition(RemoteLiveTextEdit.delta(from: "same", to: "same", target: target) == nil)
        precondition(RemoteLiveTextEdit.delta(from: "", to: String(repeating: "x", count: 8193), target: target) == nil)
        precondition(RemoteLiveTextEdit.delta(from: "", to: "hello\0", target: target) == nil)
        let backspace = RemoteLiveTextEdit(request: UUID().uuidString, target: target, remove: "", insert: "", backspace: true)
        precondition(backspace.valid)
        precondition(!RemoteLiveTextEdit(request: UUID().uuidString, target: target, remove: "a", insert: "", backspace: true).valid)
        let edit = RemoteLiveTextEdit.delta(from: "a", to: "abc", target: target)!
        let decoded = try JSONDecoder().decode(RemoteLiveTextEdit.self, from: JSONEncoder().encode(edit))
        precondition(decoded.request == edit.request && decoded.insert == "bc")
        let field = RemoteTextRect(x: 0.25, y: 0.1, width: 0.5, height: 0.2)
        precondition(field.frame(in: CGRect(x: 10, y: 20, width: 1000, height: 500)) == CGRect(x: 260, y: 70, width: 500, height: 100))
        precondition(!RemoteTextRect(x: .nan, y: 0, width: 1, height: 1).valid)
        precondition(!RemoteTextRect(x: 0.9, y: 0, width: 0.2, height: 1).valid)
        let oldFocus = try JSONDecoder().decode(RemoteTextFocus.self, from: Data("{\"token\":null,\"editable\":false}".utf8))
        precondition(oldFocus.rect == nil)
        let focus = RemoteTextFocus(token: target, editable: true, rect: field)
        let roundTripFocus = try JSONDecoder().decode(RemoteTextFocus.self, from: JSONEncoder().encode(focus))
        precondition(roundTripFocus == focus)
        print("PASS field geometry, invalid bounds and backward-compatible focus decoding")
        print("PASS live text append, autocorrect suffix, grapheme deletion, newline, no-op, bounds and wire round trip")
    }
}
