import Foundation
@main struct ViewportRepairChecks {
 static func main() {
  var policy = ViewportRepairPolicy()
  let expected = RemoteDesktopViewport(width:1032,height:958)
  func observe(_ now:Double,_ height:Int=1376) -> Bool {
   policy.observe(expected:expected,sourceWidth:1032,sourceHeight:height,now:now)
  }
  precondition(!observe(0) && !observe(1)) // Allow the original resize to finish.
  precondition(observe(2) && !observe(3) && observe(4))
  precondition(!observe(8) && !observe(100)) // Two tries, no endless recreation loop.
  precondition(!observe(101,958) && observe(104)) // A later mismatch can recover.
  precondition(!observe(.nan))
  precondition(!policy.observe(expected:.init(width:800,height:900),sourceWidth:1032,sourceHeight:958,now:105))
  precondition(!policy.observe(expected:expected,sourceWidth:0,sourceHeight:0,now:200))
  print("PASS viewport repair: startup grace, source comparison, bounded retries, recovery, changed target and invalid samples")
 }
}
