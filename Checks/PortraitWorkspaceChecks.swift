import Foundation
@main struct PortraitWorkspaceChecks {
    static func main() throws {
        let phone = RemoteDesktopViewport.fitting(width:430,height:932,scale:3)!
        let phoneRotated = RemoteDesktopViewport.fitting(width:932,height:430,scale:3)!
        precondition(phone.width == phoneRotated.height && phone.height == phoneRotated.width)
        precondition(abs(Double(phone.width)/Double(phone.height) - 430.0/932.0) < 0.002)
        let aboveKeyboard = RemoteDesktopViewport.fitting(width:1032, height:826, scale:2)!
        precondition(aboveKeyboard == RemoteDesktopViewport(width:1032, height:826))
        precondition(RemoteDesktopViewport.fitting(width:1033, height:827, scale:2) == aboveKeyboard)
        let bounded = RemoteDesktopViewport.fitting(width:1200, height:2000, scale:3)!
        precondition(bounded.valid && bounded.height == 1376 && bounded.width <= 1376)
        precondition(abs(Double(bounded.width)/Double(bounded.height) - 0.6) < 0.003)
        for bad in [Double.nan,Double.infinity,-1,0] {
            precondition(RemoteDesktopViewport.fitting(width:bad, height:800, scale:2) == nil)
            precondition(RemoteDesktopViewport.fitting(width:1032, height:bad, scale:2) == nil)
            precondition(RemoteDesktopViewport.fitting(width:1032, height:800, scale:bad) == nil)
        }
        precondition(RemoteDesktopViewport.fitting(width:100,height:100,scale:2) == nil)
        precondition(!RemoteDesktopViewport(width:2000,height:800).valid)
        precondition(!RemoteDesktopViewport(width:1033,height:800).valid)
        let encoded = try JSONEncoder().encode(aboveKeyboard)
        let decoded = try JSONDecoder().decode(RemoteDesktopViewport.self,from:encoded)
        precondition(decoded == aboveKeyboard)
        print("PASS portrait workspace: viewport aspect, Retina scaling, descriptor limits, quantization, malformed dimensions and wire roundtrip")
    }
}
