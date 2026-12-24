import Foundation

@main struct HalfFoldChecks {
    static func main() {
        precondition(HalfFoldPosture.isLaptop(partiallyOpen: true, angle: 110 * .pi / 180))
        precondition(HalfFoldPosture.isLaptop(partiallyOpen: true, angle: 90 * .pi / 180))
        precondition(!HalfFoldPosture.isLaptop(partiallyOpen: true, angle: 20 * .pi / 180), "nearly closed")
        precondition(!HalfFoldPosture.isLaptop(partiallyOpen: true, angle: 175 * .pi / 180), "nearly flat")
        precondition(!HalfFoldPosture.isLaptop(partiallyOpen: false, angle: 110 * .pi / 180), "closed or fully open")
        precondition(!HalfFoldPosture.isLaptop(partiallyOpen: true, angle: .nan), "bad angle")
        let edge = 58 * Double.pi / 180, just = 52 * Double.pi / 180
        precondition(!HalfFoldPosture.isLaptop(partiallyOpen: true, angle: just), "outside entry range")
        precondition(HalfFoldPosture.isLaptop(partiallyOpen: true, angle: just, wasLaptop: true), "stays inside hysteresis")
        precondition(HalfFoldPosture.isLaptop(partiallyOpen: true, angle: edge))
        precondition(!HalfFoldPosture.isLaptop(partiallyOpen: true, angle: 20 * .pi / 180, wasLaptop: true), "leaves when nearly closed")
        precondition(!HalfFoldPosture.isLaptop(partiallyOpen: false, angle: edge, wasLaptop: true), "fully open or closed always leaves")
        print("PASS: half-fold posture range and hysteresis")
    }
}
