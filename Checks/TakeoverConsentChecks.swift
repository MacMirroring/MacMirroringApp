import Foundation
@main struct TakeoverConsentChecks {
    static func main() {
        var consent = SessionTakeoverConsent(now: 10)
        precondition(!consent.consume(Data("wrong".utf8), now: 11))
        precondition(consent.consume(Data(consent.nonce.utf8), now: 12))
        precondition(!consent.consume(Data(consent.nonce.utf8), now: 13), "Cannot confirm twice")
        var expired = SessionTakeoverConsent(now: 10)
        precondition(!expired.consume(Data(expired.nonce.utf8), now: 40), "Expired offer must not end a session")
        var other = SessionTakeoverConsent(now: 10)
        precondition(!other.consume(Data(consent.nonce.utf8), now: 11), "An offer is not interchangeable across sockets")
        precondition(!other.consume(Data(other.nonce.utf8), now: .nan))
        print("PASS: correct consent, wrong/other nonce, expiry, replay and invalid timestamp")
    }
}
