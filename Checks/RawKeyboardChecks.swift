import AppKit
@main struct RawKeyboardChecks {
    static func main() throws {
        precondition(RemoteKeyboardEdit.delta(from:"hel",to:"hello") == .init(backspaces:0,text:"lo"))
        precondition(RemoteKeyboardEdit.delta(from:"hello",to:"hel") == .init(backspaces:2,text:""))
        precondition(RemoteKeyboardEdit.delta(from:"🙂",to:"") == .init(backspaces:1,text:""))
        precondition(RemoteKeyboardEdit.delta(from:"same",to:"same") == nil)
        precondition(!RemoteKeyboardEdit(backspaces:129,text:"").valid)
        precondition(!RemoteKeyboardEdit(backspaces:0,text:"\0").valid)
        precondition(!RemoteKeyboardEdit(backspaces:0,text:String(repeating:"x",count:4097)).valid)
        precondition(MacInput.keyMap[255] == 63) // Full Keyboard Fn.
        var events = [CGEvent]()
        let sink = MacInput(postEvent:{events.append($0)},trusted:{true})
        // No focus token, selected field, or Accessibility element supplied.
        precondition(sink.receiveKeyboard(.init(backspaces:2,text:"A🙂\n\t")))
        precondition(events.count == 12)
        precondition(events.map{$0.getIntegerValueField(.keyboardEventKeycode)} == [51,51,51,51,0,0,0,0,36,36,48,48])
        for i in stride(from:0,to:events.count,by:2) {
            precondition(events[i].type == .keyDown && events[i+1].type == .keyUp)
        }
        var length = 0
        events[4].keyboardGetUnicodeString(maxStringLength:0,actualStringLength:&length,unicodeString:nil)
        precondition(length == 1) // A, emitted as an individual physical key.
        var units = [UniChar](repeating:0,count:length)
        events[4].keyboardGetUnicodeString(maxStringLength:length,actualStringLength:&length,unicodeString:&units)
        precondition(String(utf16CodeUnits:units,count:length) == "A")
        let previousCount = events.count
        precondition(sink.receiveKeyboard(.init(backspaces:0,text:"w ")))
        precondition(events[previousCount].getIntegerValueField(.keyboardEventKeycode) == 13)
        precondition(events[previousCount+2].getIntegerValueField(.keyboardEventKeycode) == 49)
        var chord = FullKeyboardState()
        let start = events.count
        let strokes = chord.begin(227) + chord.end(227) + chord.begin(26) + chord.end(26)
        for stroke in strokes { sink.receive(RemoteInput(kind:"key",code:stroke.code,down:stroke.down,modifiers:stroke.modifiers).withMacArrowFlags) }
        let emitted = Array(events.dropFirst(start))
        precondition(emitted.map{$0.getIntegerValueField(.keyboardEventKeycode)} == [55,13,13,55])
        precondition(emitted[1].flags.contains(.maskCommand) && !emitted[3].flags.contains(.maskCommand))
        let fnStart = events.count
        let navigation = chord.begin(255) + chord.end(255) + chord.begin(80) + chord.end(80)
        for stroke in navigation { sink.receive(RemoteInput(kind:"key",code:stroke.code,down:stroke.down,modifiers:stroke.modifiers).withMacArrowFlags) }
        precondition(events.dropFirst(fnStart).map{$0.getIntegerValueField(.keyboardEventKeycode)} == [63,115,115,63])
        let denied = MacInput(postEvent:{_ in fatalError("Unauthorized event")},trusted:{false})
        precondition(!denied.receiveKeyboard(.init(backspaces:0,text:"x")))
        precondition(!sink.receiveKeyboard(.init(backspaces:0,text:"")))
        print("PASS raw keyboard: no field dependency; HID key-down/up, backspace, Return, Tab, Unicode, composition delta, bounds and denied permission; no real events posted")
    }
}
