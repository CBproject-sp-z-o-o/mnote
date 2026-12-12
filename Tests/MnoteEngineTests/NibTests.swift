// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore
import Testing
@testable import MnoteEngine

private func sample(p: Double? = 0.6, tilt: CGPoint = .zero, rot: Double = 0, tan: Double = 0) -> InputSample {
    var s = InputSample(phase: .move, pos: .zero, pressure: p, time: 0, device: .pen)
    s.tilt = tilt; s.rotation = rot; s.tangentialPressure = tan
    return s
}

@Test func nibNoneIsPressure() {
    #expect(modulatedPressure(nib: .none, sample: sample(), direction: CGVector(dx: 1, dy: 0), nibAngle: 0) == 0.6)
    #expect(modulatedPressure(nib: .none, sample: sample(p: nil), direction: .zero, nibAngle: 0) == 0.5)
}

@Test func calligraphyWidthGrowsAcrossNib() {
    var last = -1.0
    for deg in stride(from: 0.0, through: 90, by: 15) {
        let a = deg * .pi / 180
        let v = modulatedPressure(nib: .calligraphy, sample: sample(), direction: CGVector(dx: cos(a), dy: sin(a)), nibAngle: 0)
        #expect(v > last); last = v
        #expect((0...1).contains(v))
    }
}

@Test func calligraphyBarrelRotationShiftsNib() {
    let dir = CGVector(dx: 1, dy: 0)
    let flat = modulatedPressure(nib: .calligraphy, sample: sample(), direction: dir, nibAngle: 0)
    let rotated = modulatedPressure(nib: .calligraphy, sample: sample(rot: 90), direction: dir, nibAngle: 0)
    #expect(rotated > flat)
}

@Test func pencilTiltBroadensAndTangentialAdds() {
    var last = -1.0
    for t in stride(from: 0.0, through: 1, by: 0.25) {
        let v = modulatedPressure(nib: .pencil, sample: sample(tilt: CGPoint(x: t, y: 0)), direction: .zero, nibAngle: 0)
        #expect(v > last); last = v
    }
    let a = modulatedPressure(nib: .pencil, sample: sample(), direction: .zero, nibAngle: 0)
    let b = modulatedPressure(nib: .pencil, sample: sample(tan: 0.5), direction: .zero, nibAngle: 0)
    #expect(b > a)
    #expect(modulatedPressure(nib: .pencil, sample: sample(p: 1, tan: 1), direction: .zero, nibAngle: 0) == 1)
}
