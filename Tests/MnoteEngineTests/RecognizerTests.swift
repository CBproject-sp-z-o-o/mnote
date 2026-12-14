// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore
import Testing
@testable import MnoteEngine

private struct LCG {
    var s: UInt64 = 42
    mutating func next() -> Double { s = s &* 6364136223846793005 &+ 1442695040888963407; return Double(s >> 11) / Double(1 << 53) - 0.5 }
}

private func noisy(_ pts: [CGPoint], _ amp: Double = 1.5) -> [CGPoint] {
    var r = LCG()
    return pts.map { CGPoint(x: $0.x + r.next() * amp, y: $0.y + r.next() * amp) }
}

private func polyline(_ v: [CGPoint], perSide: Int = 30) -> [CGPoint] {
    var out: [CGPoint] = []
    for (a, b) in zip(v, v.dropFirst()) {
        for k in 0..<perSide { let t = Double(k) / Double(perSide); out.append(CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)) }
    }
    out.append(v.last!)
    return out
}

private func ellipsePts(rx: Double, ry: Double, rot: Double, c: CGPoint, n: Int = 100, sweep: Double = 2.1 * .pi) -> [CGPoint] {
    (0...n).map { i in
        let t = sweep * Double(i) / Double(n)
        let x = rx * cos(t), y = ry * sin(t)
        return CGPoint(x: c.x + x * cos(rot) - y * sin(rot), y: c.y + x * sin(rot) + y * cos(rot))
    }
}

private func rotatedPoly(_ corners: [CGPoint], rot: Double, c: CGPoint) -> [CGPoint] {
    corners.map { CGPoint(x: c.x + $0.x * cos(rot) - $0.y * sin(rot), y: c.y + $0.x * sin(rot) + $0.y * cos(rot)) }
}

@Test func recognizesCircle() {
    guard case .ellipse(let r, _)? = ShapeRecognizer.recognize(noisy(ellipsePts(rx: 80, ry: 80, rot: 0, c: CGPoint(x: 200, y: 200)))) else { Issue.record("no circle"); return }
    #expect(abs(r.width - 80) < 5 && abs(r.height - 80) < 5)
}

@Test func recognizesEllipse() {
    guard case .ellipse(let r, let t)? = ShapeRecognizer.recognize(noisy(ellipsePts(rx: 120, ry: 60, rot: 0.5, c: CGPoint(x: 300, y: 100)))) else { Issue.record("no ellipse"); return }
    #expect(abs(max(r.width, r.height) - 120) < 8 && abs(min(r.width, r.height) - 60) < 8)
    #expect(abs(t.tx - 300) < 6 && abs(t.ty - 100) < 6)
}

@Test func recognizesRotatedRect() {
    let corners = [CGPoint(x: -100, y: -60), CGPoint(x: 100, y: -60), CGPoint(x: 100, y: 60), CGPoint(x: -100, y: 60), CGPoint(x: -100, y: -60)]
    let pts = noisy(polyline(rotatedPoly(corners, rot: 0.4, c: CGPoint(x: 250, y: 250))))
    guard case .rect(let r)? = ShapeRecognizer.recognize(pts) else { Issue.record("no rect"); return }
    #expect(abs(max(r.halfExtents.width, r.halfExtents.height) - 100) < 6)
    #expect(abs(min(r.halfExtents.width, r.halfExtents.height) - 60) < 6)
    #expect(abs(r.affine.tx - 250) < 5 && abs(r.affine.ty - 250) < 5)
}

@Test func recognizesAxisAlignedRect() {
    let c = [CGPoint(x: 0, y: 0), CGPoint(x: 150, y: 0), CGPoint(x: 150, y: 90), CGPoint(x: 0, y: 90), CGPoint(x: 0, y: 0)]
    guard case .rect(let r)? = ShapeRecognizer.recognize(noisy(polyline(c))) else { Issue.record("no rect"); return }
    #expect(abs(r.affine.b) < 1e-9)
}

@Test func recognizesTriangle() {
    let v = [CGPoint(x: 0, y: 0), CGPoint(x: 160, y: 20), CGPoint(x: 60, y: 140), CGPoint(x: 0, y: 0)]
    guard case .polygon(_, let path)? = ShapeRecognizer.recognize(noisy(polyline(v))) else { Issue.record("no triangle"); return }
    #expect(path.count == 2)
}

private func expectPolygon(_ v: [CGPoint], corners: Int, rot: Double = 0.3, start: Int = 0, _ loc: SourceLocation = #_sourceLocation) {
    var ring = Array(v[start...] + v[..<start])
    ring.append(ring[0])
    let pts = noisy(polyline(rotatedPoly(ring, rot: rot, c: CGPoint(x: 250, y: 250))))
    guard case .polygon(let s, let path)? = ShapeRecognizer.recognize(pts) else { Issue.record("not a polygon", sourceLocation: loc); return }
    #expect(path.count + 1 == corners, sourceLocation: loc)
    let found = [s] + path
    for c in rotatedPoly(v, rot: rot, c: CGPoint(x: 250, y: 250)) {
        #expect(found.contains { hypot($0.x - c.x, $0.y - c.y) < 12 }, "corner \(c) missing", sourceLocation: loc)
    }
}

@Test func recognizesQuadrilaterals() {
    let trapezoid = [CGPoint(x: -60, y: -50), CGPoint(x: 60, y: -50), CGPoint(x: 120, y: 50), CGPoint(x: -120, y: 50)]
    let parallelogram = [CGPoint(x: -60, y: -50), CGPoint(x: 120, y: -50), CGPoint(x: 60, y: 50), CGPoint(x: -120, y: 50)]
    let rhombus = [CGPoint(x: 0, y: -80), CGPoint(x: 60, y: 0), CGPoint(x: 0, y: 80), CGPoint(x: -60, y: 0)]
    let irregular = [CGPoint(x: -100, y: -60), CGPoint(x: 90, y: -30), CGPoint(x: 120, y: 70), CGPoint(x: -70, y: 40)]
    for q in [trapezoid, parallelogram, rhombus, irregular] {
        for start in [0, 2] { expectPolygon(q, corners: 4, start: start) }
        expectPolygon(q, corners: 4, rot: 0)
    }
}

@Test func recognizesPentagon() {
    let v = (0..<5).map { CGPoint(x: 90 * cos(Double($0) * 2 * .pi / 5 - .pi / 2), y: 90 * sin(Double($0) * 2 * .pi / 5 - .pi / 2)) }
    expectPolygon(v, corners: 5)
}

@Test func rectStaysRectWhenStartedMidEdge() {
    let corners = [CGPoint(x: 0, y: 40), CGPoint(x: 0, y: 0), CGPoint(x: 150, y: 0), CGPoint(x: 150, y: 90), CGPoint(x: 0, y: 90), CGPoint(x: 0, y: 40)]
    guard case .rect? = ShapeRecognizer.recognize(noisy(polyline(corners))) else { Issue.record("no rect"); return }
}

@Test func rejectsBowTieAndClosedScribble() {
    let bow = polyline([CGPoint(x: 0, y: 0), CGPoint(x: 150, y: 100), CGPoint(x: 150, y: 0), CGPoint(x: 0, y: 100), CGPoint(x: 0, y: 0)])
    #expect(ShapeRecognizer.recognize(noisy(bow)) == nil)
    var r = LCG(s: 11)
    var walk = [CGPoint(x: 200, y: 200)]
    for _ in 0..<150 { walk.append(CGPoint(x: walk.last!.x + r.next() * 60, y: walk.last!.y + r.next() * 60)) }
    walk.append(walk[0])
    #expect(ShapeRecognizer.recognize(walk) == nil)
}

@Test func recognizesLine() {
    let pts = noisy(polyline([CGPoint(x: 10, y: 10), CGPoint(x: 210, y: 70)], perSide: 80), 1.5)
    guard case .line(let a, let b)? = ShapeRecognizer.recognize(pts) else { Issue.record("no line"); return }
    #expect(abs(a.x - 10) < 2 && abs(b.x - 210) < 2)
}

@Test func recognizesArrow() {
    let v = [CGPoint(x: 0, y: 0), CGPoint(x: 200, y: 0), CGPoint(x: 170, y: -25)]
    guard case .arrow(let s, let t)? = ShapeRecognizer.recognize(noisy(polyline(v, perSide: 60), 1)) else { Issue.record("no arrow"); return }
    #expect(abs(s.x) < 5 && abs(t.x - 200) < 8)
}

@Test func rejectsScribbleAndZigzag() {
    var r = LCG(s: 7)
    let scribble = (0..<200).map { _ in CGPoint(x: 100 + r.next() * 200, y: 100 + r.next() * 200) }
    #expect(ShapeRecognizer.recognize(scribble) == nil)
    let zig = polyline([CGPoint(x: 0, y: 0), CGPoint(x: 40, y: 50), CGPoint(x: 80, y: 0), CGPoint(x: 120, y: 50), CGPoint(x: 160, y: 0), CGPoint(x: 200, y: 50)], perSide: 15)
    #expect(ShapeRecognizer.recognize(zig) == nil)
    #expect(ShapeRecognizer.recognize([]) == nil)
    #expect(ShapeRecognizer.recognize([CGPoint(x: 1, y: 1)]) == nil)
}

@Test func holdDetector() {
    func s(_ p: InputSample.Phase, _ x: Double, _ t: Double) -> InputSample { InputSample(phase: p, pos: CGPoint(x: x, y: 0), pressure: 0.5, time: t, device: .pen) }
    var h = HoldDetector()
    let r = [h.feed(s(.down, 0, 0)), h.feed(s(.move, 1, 0.3)), h.feed(s(.move, 2, 0.65))]
    #expect(r == [false, false, true])
    var m = HoldDetector()
    // moving restarts the timer
    let q = [m.feed(s(.down, 0, 0)), m.feed(s(.move, 10, 0.5)), m.feed(s(.move, 10, 1.0)), m.feed(s(.move, 11, 1.2))]
    #expect(q == [false, false, false, true])
}
