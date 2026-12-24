import Foundation
import CoreGraphics

struct RemoteTextFocus: Codable, Equatable {
    var token: String?
    var editable: Bool
    var rect: RemoteTextRect? = nil
    /// A password field has focus. Only its position is shared so the iPad keyboard
    /// can slide the picture up; it is never editable here and has no token.
    var secure: Bool? = nil
}
struct RemoteTextInsertion: Codable {
    var request: String
    var target: String
    var text: String
    var valid: Bool { UUID(uuidString: request) != nil && UUID(uuidString: target) != nil && !text.isEmpty && text.utf8.count <= 8192 && !text.contains("\0") }
}
struct RemoteTextResult: Codable {
    var request: String
    var success: Bool
    var message: String
}

/// The Return to press once an insertion is confirmed. It belongs to that one request.
struct PendingReturn {
    private var request: String?
    mutating func sent(_ request: String, pressReturn: Bool) { self.request = pressReturn ? request : nil }
    mutating func take(_ result: RemoteTextResult) -> Bool {
        guard request == result.request else { return false }
        request = nil
        return result.success
    }
}

/// Keep Unicode keyboard events small without breaking surrogate pairs.
enum UnicodeTextChunks {
    static func make(_ text: String) -> [[UInt16]] {
        var result = [[UInt16]](), current = [UInt16]()
        for scalar in text.unicodeScalars {
            let units = Array(String(scalar).utf16)
            if current.count + units.count > 16 { result.append(current); current.removeAll(keepingCapacity: true) }
            current.append(contentsOf: units)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }
}

enum TextFieldPolicy {
    static func supports(role: String, subrole: String, enabled: Bool) -> Bool {
        ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) && enabled && !subrole.localizedCaseInsensitiveContains("secure")
    }
}

/// Only remove the acknowledged prefix. An in-flight correction is not a
/// replacement operation on the Mac and must stop automatic delivery.
enum TextDraftAcknowledgement {
    static func remaining(current: String, sent: String) -> String? {
        guard current.hasPrefix(sent) else { return nil }
        return String(current.dropFirst(sent.count))
    }
}

/// A suffix edit to text entered by this keyboard, never a whole-field overwrite.
struct RemoteLiveTextEdit: Codable {
    var request: String
    var target: String
    var remove: String
    var insert: String
    var backspace: Bool? = nil
    var valid: Bool {
        UUID(uuidString: request) != nil && UUID(uuidString: target) != nil &&
        remove.utf8.count <= 8192 && insert.utf8.count <= 8192 &&
        (!remove.isEmpty || !insert.isEmpty || backspace == true) &&
        (backspace != true || (remove.isEmpty && insert.isEmpty)) && !(remove + insert).contains("\0")
    }
    static func delta(from old: String, to new: String, target: String) -> Self? {
        let previous = Array(old), next = Array(new)
        var prefix = 0
        while prefix < min(previous.count, next.count), previous[prefix] == next[prefix] { prefix += 1 }
        let edit = Self(request: UUID().uuidString, target: target,
                        remove: String(previous.dropFirst(prefix)), insert: String(next.dropFirst(prefix)))
        return edit.valid ? edit : nil
    }
}

/// Field bounds normalized to the captured display, top-left origin.
struct RemoteTextRect: Codable, Equatable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    func frame(in content: CGRect) -> CGRect? {
        guard valid, !content.isEmpty, !content.isNull else { return nil }
        return CGRect(x: content.minX + x * content.width, y: content.minY + y * content.height,
                      width: width * content.width, height: height * content.height)
    }
    var valid: Bool {
        [x, y, width, height].allSatisfy(\.isFinite) && x >= 0 && y >= 0 && width > 0 && height > 0 &&
        x + width <= 1.001 && y + height <= 1.001
    }
}

/// Ordinary keyboard delivery, independent of Accessibility field discovery.
struct RemoteKeyboardEdit: Codable, Equatable {
    var backspaces: Int
    var text: String
    var valid: Bool { (0...128).contains(backspaces) && text.utf8.count <= 4096 && !text.contains("\0") && (backspaces > 0 || !text.isEmpty) }
    static func delta(from old: String, to new: String) -> Self? {
        let a = Array(old), b = Array(new)
        var prefix = 0
        while prefix < min(a.count,b.count), a[prefix] == b[prefix] { prefix += 1 }
        let edit = Self(backspaces:a.count-prefix, text:String(b.dropFirst(prefix)))
        return edit.valid ? edit : nil
    }
}

struct FullKeyboardStroke: Equatable {
    var code: Int
    var down: Bool
    var modifiers: UInt
}
/// Touch modifier taps latch for one chord; holding supports real multi-touch chords.
struct FullKeyboardState {
    private(set) var held = Set<Int>()
    private(set) var latched = Set<Int>()
    private var used = Set<Int>()
    private var unlatching = Set<Int>()
    private var sent = [Int:Int]()
    private(set) var caps = false
    static let modifierBits: [Int:UInt] = [224:1<<18,225:1<<17,226:1<<19,227:1<<20,229:1<<17,230:1<<19,231:1<<20,255:1<<23]
    var modifiers: UInt { held.union(latched).reduce(caps ? UInt(1<<16) : 0) { $0 | (Self.modifierBits[$1] ?? 0) } }
    func selected(_ code: Int) -> Bool { code == 57 ? caps : held.contains(code) || latched.contains(code) }
    mutating func begin(_ code: Int) -> [FullKeyboardStroke] {
        if Self.modifierBits[code] != nil {
            let alternateShift = code == 225 ? 229 : code == 229 ? 225 : nil
            let latchedCode = alternateShift.flatMap { latched.contains($0) ? $0 : nil } ?? code
            if latched.remove(latchedCode) != nil {
                unlatching.insert(code)
                return [.init(code:latchedCode,down:false,modifiers:modifiers)]
            }
            // A key still held here lost its release (touch cancelled by UIKit). Release it and
            // start a fresh press instead of swallowing this tap.
            var events = [FullKeyboardStroke]()
            if held.remove(code) != nil {
                used.remove(code)
                events.append(.init(code:code,down:false,modifiers:modifiers))
            }
            held.insert(code)
            used.remove(code)
            return events + [.init(code:code,down:true,modifiers:modifiers)]
        }
        if code == 57 {
            caps.toggle()
            return [.init(code:code,down:true,modifiers:modifiers),.init(code:code,down:false,modifiers:modifiers)]
        }
        var events = [FullKeyboardStroke]()
        if held.remove(code) != nil {
            events.append(.init(code:sent.removeValue(forKey:code) ?? code,down:false,modifiers:modifiers))
        }
        held.insert(code)
        used.formUnion(held.filter { Self.modifierBits[$0] != nil })
        let navigation = [42:76,80:74,79:77,82:75,81:78]
        let actual = modifiers & (1<<23) != 0 ? navigation[code] ?? code : code
        sent[code] = actual
        return events + [.init(code:actual,down:true,modifiers:modifiers)]
    }
    mutating func end(_ code: Int, cancelled: Bool = false) -> [FullKeyboardStroke] {
        if unlatching.remove(code) != nil { return [] }
        guard held.remove(code) != nil else { return [] }
        if Self.modifierBits[code] != nil {
            if !cancelled && !used.contains(code) { latched.insert(code); return [] }
            used.remove(code)
            return [.init(code:code,down:false,modifiers:modifiers)]
        }
        var events = [FullKeyboardStroke(code:sent.removeValue(forKey:code) ?? code,down:false,modifiers:modifiers)]
        for modifier in latched.sorted() {
            latched.remove(modifier)
            events.append(.init(code:modifier,down:false,modifiers:modifiers))
        }
        return events
    }
    mutating func cancel() -> [FullKeyboardStroke] {
        var events = [FullKeyboardStroke]()
        for code in held.sorted() where Self.modifierBits[code] == nil {
            held.remove(code)
            events.append(.init(code:sent.removeValue(forKey:code) ?? code,down:false,modifiers:modifiers))
        }
        for code in held.union(latched).sorted() {
            held.remove(code); latched.remove(code)
            events.append(.init(code:code,down:false,modifiers:modifiers))
        }
        used.removeAll(); unlatching.removeAll(); sent.removeAll()
        return events
    }
}

struct FullKeyboardKey {
    let code: Int
    let label: String
    let frame: CGRect // A 14.5-unit grid, independent of pixels and theme.
    var shifted = false
}
enum FullKeyboardLayout {
    static let screenshotCode = 257 // Local UI action; sends Shift-Command-3 instead of a HID key of its own.
    static func phoneKeys(functionPage: Bool) -> [FullKeyboardKey] {
        let bottomRow = functionPage ? 5.0 : 3.0
        let modifiers = keys.filter { $0.frame.minY == 5 && $0.frame.height == 1 }.map { key in
            var frame = key.frame.offsetBy(dx: 0, dy: bottomRow - 5)
            if key.code == 230 { frame.size.width += 0.75 }
            return FullKeyboardKey(code: key.code, label: key.label, frame: frame)
        }
        let arrows = [(80, "←", 12.25, bottomRow), (81, "↓", 13.0, bottomRow),
                      (79, "→", 13.75, bottomRow), (82, "↑", 13.0, bottomRow - 1)].map { code, label, x, y in
            FullKeyboardKey(code: code, label: label,
                            frame: CGRect(x: x, y: y, width: 0.75, height: 1))
        }
        let rowOffset = functionPage ? 0.0 : -2.0
        let typingRows = keys.filter { $0.frame.minY < 5 && (functionPage || $0.frame.minY >= 2) }.map { key in
            var frame = key.frame.offsetBy(dx: 0, dy: rowOffset)
            if key.code == 229 { frame.size.width = 0.75 }
            if !functionPage && key.code == 49 {
                return FullKeyboardKey(code: 42, label: "DEL", frame: frame)
            }
            return FullKeyboardKey(code: key.code, label: key.label, frame: frame)
        }
        let screenshot = FullKeyboardKey(code: screenshotCode, label: "Screenshot",
                                        frame: CGRect(x: 13.75, y: bottomRow - 1, width: 0.75, height: 1))
        return typingRows + modifiers + arrows + [screenshot]
    }

    static let keys: [FullKeyboardKey] = {
        var keys = [FullKeyboardKey]()
        func row(_ index: Int, _ items: [(Int,String,Double)]) {
            var x = 0.0
            for (code,label,width) in items {
                keys.append(.init(code:code,label:label,frame:CGRect(x:x,y:Double(index),width:width,height:1)))
                x += width
            }
        }
        row(0,[(41,"esc",1.5)] + (0..<12).map { (58+$0,"F\($0+1)",1.0) } + [(256,"Lock Mac",1)])
        row(1,[(53,"`",1),(30,"1",1),(31,"2",1),(32,"3",1),(33,"4",1),(34,"5",1),(35,"6",1),(36,"7",1),(37,"8",1),(38,"9",1),(39,"0",1),(45,"−",1),(46,"=",1),(42,"DEL",1.5)])
        row(2,[(43,"⇥",1.5)] + zip([20,26,8,21,23,28,24,12,18,19],Array("QWERTYUIOP").map(String.init)).map {($0.0,$0.1,1.0)} + [(47,"[",1),(48,"]",1),(49,"\\",1)])
        row(3,[(57,"⇪",1.75)] + zip([4,22,7,9,10,11,13,14,15],Array("ASDFGHJKL").map(String.init)).map {($0.0,$0.1,1.0)} + [(51,";",1),(52,"'",1),(40,"return",1.75)])
        row(4,[(225,"⇧",2.25)] + zip([29,27,6,25,5,17,16],Array("ZXCVBNM").map(String.init)).map {($0.0,$0.1,1.0)} + [(54,",",1),(55,".",1),(56,"/",1),(229,"⇧",2.25)])
        row(5,[(255,"fn",1),(224,"⌃",1),(226,"⌥",1),(227,"⌘",1.25),(44,"",5),(231,"⌘",1.25),(230,"⌥",1)])
        for (code,label,x,y) in [(80,"←",11.5,5.5),(81,"↓",12.5,5.5),(79,"→",13.5,5.5),(82,"↑",12.5,5.0)] {
            keys.append(.init(code:code,label:label,frame:CGRect(x:x,y:y,width:1,height:0.5)))
        }
        return keys
    }()
}


/// Explicit scanned pairing data, never a URL to open in a browser.
/// `address` is the Mac's Tailscale address. `local` (a `.local` name) and `lan` (a private IPv4) are optional
/// and only present when the Mac listens on the local network too.
struct MacPairingQR: Equatable {
    let address: String
    let code: String
    let local: String?
    let lan: String?
    var encoded: String {
        var parts = URLComponents(); parts.scheme = "macmirroring"; parts.host = "pair"
        var items = [URLQueryItem(name:"v",value:"1"),URLQueryItem(name:"address",value:address),URLQueryItem(name:"code",value:code)]
        if let local { items.append(URLQueryItem(name:"local",value:local)) }
        if let lan { items.append(URLQueryItem(name:"lan",value:lan)) }
        parts.queryItems = items
        return parts.string ?? ""
    }
    private static func isIPv4(_ text: String) -> [Int]? {
        let octets = text.split(separator:".",omittingEmptySubsequences:false)
        guard octets.count == 4, octets.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) && UInt8($0) != nil }) else { return nil }
        return octets.compactMap { Int($0) }
    }
    static func isPrivateIPv4(_ text: String) -> Bool {
        guard let o = isIPv4(text) else { return false }
        return o[0] == 10 || (o[0] == 172 && (16...31).contains(o[1])) || (o[0] == 192 && o[1] == 168)
    }
    static func isLocalName(_ text: String) -> Bool {
        guard text.utf8.count <= 80, text.hasSuffix(".local"), text.count > ".local".count,
              !text.hasPrefix("-"), !text.hasPrefix(".") else { return false }
        return text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == ".") }
    }
    init?(address: String, code: String, local: String? = nil, lan: String? = nil) {
        guard Self.isIPv4(address) != nil,
              code.utf8.count == 32, code.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        if let local, !Self.isLocalName(local.lowercased()) { return nil }
        if let lan, !Self.isPrivateIPv4(lan) { return nil }
        self.address = address; self.code = code.lowercased()
        self.local = local?.lowercased(); self.lan = lan
    }
    init?(scanned: String) {
        guard scanned.utf8.count <= 1024, let parts = URLComponents(string:scanned), parts.scheme == "macmirroring",
              parts.host == "pair", parts.user == nil, parts.password == nil, parts.port == nil,
              parts.fragment == nil, parts.path.isEmpty, let items = parts.queryItems,
              (3...5).contains(items.count), Set(items.map(\.name)).count == items.count,
              Set(items.map(\.name)).isSuperset(of: ["v","address","code"]),
              Set(items.map(\.name)).isSubset(of: ["v","address","code","local","lan"]),
              items.first(where:{$0.name == "v"})?.value == "1",
              let address = items.first(where:{$0.name == "address"})?.value,
              let code = items.first(where:{$0.name == "code"})?.value else { return nil }
        self.init(address:address,code:code,
                  local:items.first(where:{$0.name == "local"})?.value,
                  lan:items.first(where:{$0.name == "lan"})?.value)
        if (items.contains { $0.name == "local" } && self.local == nil) || (items.contains { $0.name == "lan" } && self.lan == nil) { return nil }
    }
}


/// Local reveal of a known remote field; never changes remote display geometry.
enum PhoneKeyboardVisibility {
    static func offset(content: CGRect, field: RemoteTextRect?, keyboardTop: CGFloat,
                       fallbackY: CGFloat? = nil) -> CGFloat {
        guard keyboardTop.isFinite, keyboardTop > content.minY, content.height > 0 else { return 0 }
        let target = field?.frame(in: content)
        let anchor: CGFloat
        if let target {
            anchor = target.maxY + 16
        } else if let fallbackY, fallbackY.isFinite, (0...1).contains(fallbackY) {
            anchor = content.minY + fallbackY * content.height + 48
        } else { return 0 }
        return -min(max(0, anchor - keyboardTop), max(0, content.height - 44))
    }
}
