import Foundation
import Intents
import Security

/// One Mac the share sheet may send to. The app mirrors its saved devices here;
/// the app's own keychain items and preferences are never moved or changed.
struct SharedMac: Codable, Identifiable, Equatable {
    var address: String
    var name: String
    var secret: String
    var port: UInt16
    var id: String { address }
}

/// Keychain storage shared by the app and its share extension through a keychain access group
/// (the team's wildcard profile allows it; App Groups would need a paid program).
/// The Mac list is a single keychain item because it carries the pairing secrets.
enum SharedPairings {
    /// "<TeamID>.com.macmirroring.shared", filled in at build time through Info.plist.
    static let group = (Bundle.main.object(forInfoDictionaryKey: "SharedKeychainGroup") as? String) ?? ""
    private static let service = "com.macmirroring.share-targets"
    private static let account = "macs-v1"

    private static func query(_ account: String) -> [String: Any] {
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                    kSecAttrAccount as String: account]
        if !group.isEmpty { query[kSecAttrAccessGroup as String] = group }
        return query
    }
    @discardableResult static func save(_ macs: [SharedMac]) -> Bool {
        guard let data = try? JSONEncoder().encode(macs) else { return false }
        return write(data, account: account)
    }
    private static func write(_ data: Data, account: String) -> Bool {
        let query = query(account)
        let values: [String: Any] = [kSecValueData as String: data]
        let result = SecItemUpdate(query as CFDictionary, values as CFDictionary)
        if result == errSecSuccess { return true }
        guard result == errSecItemNotFound else { return false }
        var item = query.merging(values) { _, new in new }
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
    static func load() -> [SharedMac] {
        guard let data = read(account: account),
              let macs = try? JSONDecoder().decode([SharedMac].self, from: data) else { return [] }
        return sorted(macs, lastUsed: lastUsed)
    }
    private static func read(account: String) -> Data? {
        var request = query(account); request[kSecReturnData as String] = true; request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess else { return nil }
        return value as? Data
    }
    /// Last-used Mac first, the rest in saved order.
    static func sorted(_ macs: [SharedMac], lastUsed: String?) -> [SharedMac] {
        guard let lastUsed, let index = macs.firstIndex(where: { $0.address == lastUsed }), index > 0 else { return macs }
        var copy = macs; copy.insert(copy.remove(at: index), at: 0); return copy
    }
    static var lastUsed: String? {
        get { read(account: "last-used-v1").flatMap { String(data: $0, encoding: .utf8) } }
        set { if let newValue { _ = write(Data(newValue.utf8), account: "last-used-v1") } }
    }
}

/// Share-sheet suggestions: each saved Mac is donated as a "contact" (a send-message intent keyed by its address),
/// so iOS can show it as a one-tap tile at the top of the share sheet. The extension reads the tapped tile back.
enum ShareSuggestions {
    static func intent(for mac: SharedMac) -> INSendMessageIntent {
        let name = mac.name.isEmpty ? mac.address : mac.name
        let handle = INPersonHandle(value: mac.address, type: .unknown)
        let person = INPerson(personHandle: handle, nameComponents: nil, displayName: name, image: nil, contactIdentifier: nil, customIdentifier: mac.address)
        let intent = INSendMessageIntent(recipients: [person], outgoingMessageType: .outgoingMessageText, content: nil,
                                         speakableGroupName: INSpeakableString(spokenPhrase: name),
                                         conversationIdentifier: mac.address, serviceName: nil, sender: nil, attachments: nil)
        return intent
    }
    static func donate(_ macs: [SharedMac]) {
        for mac in macs {
            let interaction = INInteraction(intent: intent(for: mac), response: nil)
            interaction.groupIdentifier = mac.address
            interaction.donate(completion: nil)
        }
    }
    /// The Mac whose tile started this share, if any.
    static func target(in intent: INIntent?, among macs: [SharedMac]) -> SharedMac? {
        guard let send = intent as? INSendMessageIntent, let id = send.conversationIdentifier else { return nil }
        return macs.first { $0.address == id }
    }
}
