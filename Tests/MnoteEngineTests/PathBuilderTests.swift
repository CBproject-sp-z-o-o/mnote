// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore
import Testing
@testable import MnoteEngine

private func sample(_ phase: InputSample.Phase, _ x: Double, _ y: Double, _ t: Double, p: Double? = 0.5) -> InputSample {
    InputSample(phase: phase, pos: CGPoint(x: x, y: y), pressure: p, time: t, device: .pen)
}

private func run(_ type: PenPathBuilderType, n: Int = 12) -> PenPath {
    var b = PenPathBuilder(type: type, start: sample(.down, 0, 0, 0))
    var path = PenPath(start: b.start)
    for i in 1...n { path.segments += b.handle(sample(.move, Double(i) * 10, Double(i) * 5, Double(i) * 0.008)) }
    path.segments += b.finish(sample(.up, Double(n + 1) * 10, Double(n + 1) * 5, Double(n + 1) * 0.008))
    return path
}

@Test func simpleBuilderEmitsEveryPoint() {
    let p = run(.simple)
    #expect(p.segments.count == 14) // start duplicate + 12 moves + up (Rnote semantics)
    #expect(p.segments.last?.end.pos == CGPoint(x: 130, y: 65))
}

@Test func curvedBuilderEndsAtLastPoint() {
    let p = run(.curved)
    // Faithful to Rnote: the Catmull-Rom tail stops one sample short of the last input.
    #expect(p.segments.last?.end.pos == CGPoint(x: 120, y: 60))
    #expect(p.segments.contains { if case .cubBezTo = $0 { true } else { false } })
}

@Test func modeledBuilderFollowsLineAndEnds() {
    let p = run(.modeled)
    let end = p.segments.last!.end.pos
    #expect(abs(end.x - 130) < 0.5 && abs(end.y - 65) < 0.5)
    for s in p.segments { #expect(abs(s.end.pos.y - s.end.pos.x / 2) < 1.0) }
}

@Test func pressureDefaultsAndClamps() {
    var b = PenPathBuilder(type: .simple, start: sample(.down, 0, 0, 0, p: nil))
    #expect(b.start.pressure == 0.5)
    let seg = b.handle(sample(.move, 1, 1, 0.01, p: 3))
    #expect(seg.last?.end.pressure == 1)
}

@Test func modeledPredictionPreviewOnly() {
    var b = PenPathBuilder(type: .modeled, start: sample(.down, 0, 0, 0))
    _ = b.handle(sample(.move, 20, 0, 0.01))
    #expect(!b.predictedSegments.isEmpty)
    _ = b.finish(sample(.up, 40, 0, 0.02))
    #expect(b.predictedSegments.isEmpty)
}
