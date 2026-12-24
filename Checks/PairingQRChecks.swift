import Foundation
@main struct PairingQRChecks {
 static func main() {
  let code = "0123456789abcdef0123456789abcdef"
  let qr = MacPairingQR(address:"100.64.0.1",code:code)!
  precondition(MacPairingQR(scanned:qr.encoded) == qr)
  precondition(MacPairingQR(address:"100.64.0.1",code:code.uppercased()) == qr)
  for address in ["evil.example","127.0.0.1:80","100.64.0.999","1.2.3","1..2.3","1.2.3.4/path"] { precondition(MacPairingQR(address:address,code:code) == nil) }
  for text in ["https://example.com", qr.encoded + "&v=1", qr.encoded + "#fragment", qr.encoded.replacingOccurrences(of:"v=1",with:"v=2"), String(repeating:"x",count:1025)] { precondition(MacPairingQR(scanned:text) == nil) }
  precondition(MacPairingQR(address:"1.2.3.4",code:"bad") == nil)
  let both = MacPairingQR(address:"100.64.0.1",code:code,local:"My-Mac.local",lan:"192.168.1.20")!
  precondition(both.local == "my-mac.local" && MacPairingQR(scanned:both.encoded) == both)
  precondition(MacPairingQR(scanned:qr.encoded)?.local == nil && qr.encoded.contains("local=") == false)
  for local in ["evil.example","-a.local",".local","a b.local","a/b.local","x.local?y=1"] { precondition(MacPairingQR(address:"100.64.0.1",code:code,local:local) == nil) }
  for lan in ["8.8.8.8","100.64.0.1","192.169.1.1","172.32.0.1","10.0.0.999","192.168.1"] { precondition(MacPairingQR(address:"100.64.0.1",code:code,lan:lan) == nil) }
  precondition(MacPairingQR(scanned:both.encoded + "&lan=10.0.0.5") == nil && MacPairingQR(scanned:qr.encoded + "&extra=1") == nil)
  precondition(MacPairingQR(scanned:qr.encoded + "&lan=8.8.8.8") == nil)
  print("PASS QR payload roundtrip, case normalization, bounded strict scheme/version/address/code and duplicate rejection")
 }
}
