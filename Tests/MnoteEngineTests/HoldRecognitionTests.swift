// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore
import Testing
@testable import MnoteEngine

private func polyPts(_ c: [CGPoint], perSide: Int = 30) -> [CGPoint] {
    var out: [CGPoint] = []
    for (a, b) in zip(c, c.dropFirst()) { for k in 0..<perSide { let t = Double(k) / Double(perSide); out.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)) } }
    out.append(c.last!)
    return out
}

private func rectPts(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> [CGPoint] {
    polyPts([CGPoint(x: x, y: y), CGPoint(x: x + w, y: y), CGPoint(x: x + w, y: y + h), CGPoint(x: x, y: y + h), CGPoint(x: x, y: y)])
}

private func circlePts(_ cx: Double, _ cy: Double, _ r: Double) -> [CGPoint] {
    (0...100).map { CGPoint(x: cx + r * cos(2.1 * .pi * Double($0) / 100), y: cy + r * sin(2.1 * .pi * Double($0) / 100)) }
}

/// Draws `pts` at 100 Hz, rests the pen for 1 s (30 Hz ticks, like the canvas timer), lifts. Returns the next start time.
@MainActor private func drawAndHold(_ e: Engine, _ pts: [CGPoint], t0: Double) -> Double {
    for (i, p) in pts.enumerated() {
        e.handle(InputSample(phase: i == 0 ? .down : .move, pos: p, pressure: 0.5, time: t0 + 0.01 * Double(i), device: .pen))
    }
    let end = t0 + 0.01 * Double(pts.count)
    var t = end
    while t < end + 1.0 { t += 1.0 / 30; e.tick(time: t) }
    e.handle(InputSample(phase: .up, pos: pts.last!, pressure: 0.5, time: t, device: .pen))
    return t + 0.1
}

@MainActor private func shapeCount(_ e: Engine) -> Int {
    e.store.drawOrder.filter { if case .shape? = e.store.strokes[$0] { true } else { false } }.count
}

@MainActor @Test func repeatedRecognitionStaysFast() {
    let e = Engine()
    e.config.brush.shapeRecognition = true
    var t = 0.0
    let start = Date()
    for i in 0..<6 {
        t = drawAndHold(e, rectPts(50 + Double(i) * 10, 50, 100, 70), t0: t)
        t = drawAndHold(e, circlePts(300, 300 + Double(i) * 5, 60), t0: t)
    }
    let dt = Date().timeIntervalSince(start)
    #expect(shapeCount(e) == 12)
    #expect(dt < 2)
}
