import Foundation
@main struct H264Checks {
    static func main() {
        precondition(H264AccessUnit.containsIDR(Data([0,0,0,2,0x65,1])))
        precondition(!H264AccessUnit.containsIDR(Data([0,0,0,2,0x41,1])))
        precondition(H264AccessUnit.containsIDR(Data([0,0,0,1,0x06,0,0,0,2,0x65,1])))
        precondition(!H264AccessUnit.containsIDR(Data([255,255,255,255,0x65])))
        precondition(!H264AccessUnit.containsIDR(Data([0,0,0,0,0x65])))
        precondition(!H264AccessUnit.containsIDR(Data([0,0,0,2,0x65])))
        precondition(!H264AccessUnit.containsIDR(Data()))
        print("PASS: IDR recognition, multiple NAL units, non-IDR, malformed lengths and truncated input")
    }
}
