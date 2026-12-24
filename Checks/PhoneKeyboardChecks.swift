import Foundation
@main struct PhoneKeyboardChecks {
 static func main() {
  let area = CGRect(x:0,y:0,width:430,height:932)
  let visible = RemoteTextRect(x:0.1,y:0.1,width:0.8,height:0.1)
  let bottom = RemoteTextRect(x:0.1,y:0.8,width:0.8,height:0.1)
  precondition(PhoneKeyboardVisibility.offset(content:area,field:visible,keyboardTop:600) == 0)
  let shift = PhoneKeyboardVisibility.offset(content:area,field:bottom,keyboardTop:600)
  precondition(abs(shift + 254.8) < 0.01)
  precondition(PhoneKeyboardVisibility.offset(content:area,field:nil,keyboardTop:600) == 0)
  precondition(PhoneKeyboardVisibility.offset(content:area,field:bottom,keyboardTop:.nan) == 0)
  precondition(PhoneKeyboardVisibility.offset(content:area,field:nil,keyboardTop:600,fallbackY:0.2) == 0)
  let fallback = PhoneKeyboardVisibility.offset(content:area,field:nil,keyboardTop:600,fallbackY:0.9)
  precondition(abs(fallback + 286.8) < 0.01)
  precondition(PhoneKeyboardVisibility.offset(content:area,field:visible,keyboardTop:600,fallbackY:0.9) == 0)
  precondition(PhoneKeyboardVisibility.offset(content:area,field:nil,keyboardTop:600,fallbackY:.nan) == 0)
  print("PASS keyboard reveal: field bounds take priority, covered tap anchor lifts, visible and invalid anchors stay put")
 }
}
