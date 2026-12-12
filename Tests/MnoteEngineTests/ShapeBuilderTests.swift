// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore
import Testing
@testable import MnoteEngine

private func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }

private func sample(_ phase: InputSample.Phase, _ x: Double, _ y: Double, ctrl: Bool = false) -> InputSample {
    var s = InputSample(phase: phase, pos: pt(x, y), pressure: nil, time: 0, device: .mouse)
    if ctrl { s.modifiers = [.control] }
    return s
}

/// Runs a script (`d` down/drag, `u` up, `p` proximity) and returns the last progress.
@discardableResult
private func run(_ b: inout ShapeBuilder, _ steps: [(Character, Double, Double)], _ c: Constraints = Constraints()) -> ShapeBuilderProgress {
    var last = ShapeBuilderProgress.inProgress
    for (k, x, y) in steps {
        last = b.handle(sample(k == "d" ? .down : k == "u" ? .up : .proximity, x, y), constraints: c)
    }
    return last
}

private func lineEnds(_ s: Shape) -> (CGPoint, CGPoint)? {
    if case .line(let a, let b) = s { return (a, b) }
    return nil
}

@Test func typeNamesMatchRnote() {
    #expect(ShapeBuilderType.allCases.map(\.rawValue).sorted() == [
        "arrow", "coord_system_2d", "coord_system_3d", "cubbez", "ellipse", "foci_ellipse", "grid", "line",
        "polygon", "polyline", "quadbez", "quadrant_coord_system_2d", "rectangle",
    ])
}

@Test func lineArrowDrag() {
    var l = ShapeBuilder(type: .line, start: pt(10, 10))
    #expect(run(&l, [("d", 50, 20)]) == .inProgress)
    #expect(l.preview == [.line(start: pt(10, 10), end: pt(50, 20))])
    #expect(run(&l, [("d", 60, 30), ("u", 99, 99)]) == .finished([.line(start: pt(10, 10), end: pt(60, 30))]))

    var a = ShapeBuilder(type: .arrow, start: pt(0, 0))
    #expect(run(&a, [("d", 5, 5), ("u", 5, 5)]) == .finished([.arrow(start: pt(0, 0), tip: pt(5, 5))]))
}

@Test func rectangleAndEllipse() {
    var r = ShapeBuilder(type: .rectangle, start: pt(100, 100))
    // dragging up-left yields positive extents
    let res = run(&r, [("d", 60, 80), ("u", 60, 80)])
    guard case .finished(let shapes) = res, case .rect(let rect) = shapes[0] else { Issue.record("no rect"); return }
    #expect(rect.halfExtents == CGSize(width: 20, height: 10))
    #expect(rect.bounds == CGRect(x: 60, y: 80, width: 40, height: 20))

    var e = ShapeBuilder(type: .ellipse, start: pt(50, 50))
    #expect(run(&e, [("d", 20, 80), ("u", 0, 0)]) == .finished([
        .ellipse(radii: CGSize(width: 30, height: 30), affine: CGAffineTransform(translationX: 50, y: 50)),
    ]))
}

@Test func fociEllipse() {
    var f = ShapeBuilder(type: .fociEllipse, start: pt(0, 0))
    #expect(f.preview.isEmpty)
    // pick the first focus, then drag the second, then the ellipse point
    #expect(run(&f, [("d", 10, 10), ("u", 10, 10), ("d", 30, 10), ("u", 30, 10), ("d", 20, 0), ("d", 20, 4)]) == .inProgress)
    let res = run(&f, [("u", 0, 0)])
    guard case .finished(let shapes) = res, case .ellipse(let radii, let affine) = shapes[0] else { Issue.record("no ellipse"); return }
    // foci (10,10)/(30,10), point (20,4): sum of distances = 2 * hypot(10, 6)
    let major = hypot(10, 6.0)
    #expect(abs(radii.width - major) < 1e-9)
    #expect(abs(radii.height - (major * major - 100).squareRoot()) < 1e-9)
    #expect(abs(affine.tx - 20) < 1e-9 && abs(affine.ty - 10) < 1e-9)
}

@Test func quadBez() {
    var b = ShapeBuilder(type: .quadbez, start: pt(0, 0))
    #expect(run(&b, [("d", 50, 80), ("u", 50, 80), ("d", 100, 0)]) == .inProgress)
    #expect(b.preview == [.quadBez(start: pt(0, 0), cp: pt(50, 80), end: pt(100, 0))])
    #expect(run(&b, [("d", 100, 10), ("u", 0, 0)]) == .finished([.quadBez(start: pt(0, 0), cp: pt(50, 80), end: pt(100, 10))]))
}

@Test func cubBez() {
    var b = ShapeBuilder(type: .cubbez, start: pt(0, 0))
    run(&b, [("d", 20, 50), ("u", 20, 50), ("d", 80, 50), ("u", 80, 50)])
    #expect(b.preview.count == 1) // the intermediate curve
    run(&b, [("d", 100, 0)])
    #expect(run(&b, [("u", 100, 0)]) == .finished([.cubBez(start: pt(0, 0), cp1: pt(20, 50), cp2: pt(80, 50), end: pt(100, 0))]))
}

@Test func polylineFinishesByClickingTheLastPointAgain() {
    var b = ShapeBuilder(type: .polyline, start: pt(0, 0))
    run(&b, [("u", 0, 0)]) // first click: pushes the start as first path point (Rnote quirk)
    run(&b, [("p", 40, 5), ("d", 50, 0), ("u", 50, 0), ("p", 60, 40), ("d", 100, 50), ("u", 100, 50)])
    #expect(b.preview == [.polyline(start: pt(0, 0), path: [pt(0, 0), pt(50, 0), pt(100, 50), pt(100, 50)])])
    // click within 8px of the last point
    #expect(run(&b, [("d", 103, 52)]) == .inProgress)
    #expect(run(&b, [("u", 103, 52)]) == .finished([.polyline(start: pt(0, 0), path: [pt(0, 0), pt(50, 0), pt(100, 50)])]))
}

@Test func polygonFinishesOnKeyAndCancel() {
    var b = ShapeBuilder(type: .polygon, start: pt(0, 0))
    run(&b, [("d", 100, 0), ("u", 100, 0), ("d", 100, 100), ("u", 100, 100)])
    #expect(b.handleKey(.enter) == .finished([.polygon(start: pt(0, 0), path: [pt(100, 0), pt(100, 100)])]))
    #expect(b.handle(sample(.cancel, 0, 0), constraints: Constraints()) == .finished([]))
    var l = ShapeBuilder(type: .line, start: pt(0, 0))
    #expect(l.handleKey(.escape) == .inProgress) // keys only matter for polylines/polygons
}

@Test func polylineAlwaysAllowsAxisSnapWhenEnabled() {
    var b = ShapeBuilder(type: .polyline, start: pt(0, 0))
    run(&b, [("d", 100, 7), ("u", 100, 7)], Constraints(enabled: true, ratios: []))
    #expect(b.preview == [.polyline(start: pt(0, 0), path: [pt(100, 0), pt(100, 0)])]) // committed point + live point
}

@Test func gridBuildsCellsAndLines() {
    var g = ShapeBuilder(type: .grid, start: pt(0, 0))
    #expect(run(&g, [("d", 10, 10)]) == .inProgress)
    #expect(g.preview.count == 4)
    run(&g, [("u", 10, 10), ("d", 35, 25)]) // 3 columns, 2 rows fit
    guard case .finished(let lines) = run(&g, [("u", 35, 25)]) else { Issue.record("not finished"); return }
    #expect(lines.count == 3 + 2 + 2 * 3 * 2) // top + left + per-cell right and bottom edges
    #expect(lines.allSatisfy { lineEnds($0) != nil })
    #expect(lineEnds(lines[0])! == (pt(0, 0), pt(10, 0)))
}

@Test func gridWithTinyFirstCellFinishesEmpty() {
    var g = ShapeBuilder(type: .grid, start: pt(0, 0))
    #expect(run(&g, [("d", 1, 1), ("u", 1, 1)]) == .finished([]))
}

@Test func coordinateSystems() {
    var c2 = ShapeBuilder(type: .coordSystem2D, start: pt(10, 0)) // y tip
    guard case .finished(let l2) = run(&c2, [("d", 30, 50), ("u", 30, 50)]) else { Issue.record(); return }
    // center (10, 50): up, down, right, left
    #expect(l2.compactMap(lineEnds).map(\.1) == [pt(10, 0), pt(10, 100), pt(30, 50), pt(-10, 50)])
    #expect(l2.compactMap(lineEnds).allSatisfy { $0.0 == pt(10, 50) })

    var q = ShapeBuilder(type: .quadrantCoordSystem2D, start: pt(10, 0))
    guard case .finished(let lq) = run(&q, [("d", 30, 50), ("u", 30, 50)]) else { Issue.record(); return }
    #expect(lq.compactMap(lineEnds).map(\.1) == [pt(10, 0), pt(30, 50)])

    var c3 = ShapeBuilder(type: .coordSystem3D, start: pt(10, 0))
    guard case .finished(let l3) = run(&c3, [("d", 30, 50), ("u", 30, 50)]) else { Issue.record(); return }
    #expect(l3.count == 6)
    let off = (50.0 + 20.0) / 4
    #expect(lineEnds(l3[4])!.1 == pt(10 - off, 50 + off))
    #expect(lineEnds(l3[5])!.1 == pt(10 + off, 50 - off))
}

@Test func constraintSnapping() {
    let all = Constraints(enabled: true, ratios: Set(Constraints.Ratio.allCases))
    #expect(Constraints(enabled: false, ratios: [.horizontal]).constrain(pt(10, 3)) == pt(10, 3))
    #expect(Constraints(enabled: true, ratios: [.horizontal]).constrain(pt(10, 3)) == pt(10, 0))
    #expect(Constraints(enabled: true, ratios: [.vertical]).constrain(pt(2, -9)) == pt(0, -9))
    #expect(Constraints(enabled: true, ratios: [.oneToOne]).constrain(pt(10, -3)) == pt(10, -10))
    #expect(Constraints(enabled: true, ratios: [.oneToOne]).constrain(pt(-3, 10)) == pt(-10, 10))
    #expect(Constraints(enabled: true, ratios: [.threeToTwo]).constrain(pt(30, 3)) == pt(30, 20))
    let g = Constraints(enabled: true, ratios: [.golden]).constrain(pt(16.18, 1))
    #expect(abs(g.y - 10) < 1e-9)
    // nearest of several: (10, 1) is closest to horizontal
    #expect(all.constrain(pt(10, 1)) == pt(10, 0))
    #expect(all.constrain(pt(10, 9)) == pt(10, 10))
    #expect(Constraints.shaperDefault.ratios == [.oneToOne, .horizontal, .vertical])
}

@Test func constraintsInBuildersAndCtrlToggle() {
    let c = Constraints(enabled: true, ratios: [.oneToOne])
    var r = ShapeBuilder(type: .rectangle, start: pt(0, 0))
    #expect(run(&r, [("d", 100, 40), ("u", 0, 0)], c) == .finished([.rect(TransformedRect(CGRect(x: 0, y: 0, width: 100, height: 100)))]))

    // Ctrl flips the switch: enabled + ctrl = off
    var r2 = ShapeBuilder(type: .rectangle, start: pt(0, 0))
    _ = r2.handle(sample(.down, 100, 40, ctrl: true), constraints: c)
    #expect(r2.preview == [.rect(TransformedRect(CGRect(x: 0, y: 0, width: 100, height: 40)))])
    // disabled + ctrl = on
    var r3 = ShapeBuilder(type: .rectangle, start: pt(0, 0))
    _ = r3.handle(sample(.down, 100, 40, ctrl: true), constraints: Constraints(enabled: false, ratios: [.oneToOne]))
    #expect(r3.preview == [.rect(TransformedRect(CGRect(x: 0, y: 0, width: 100, height: 100)))])

    // line always allows horizontal / vertical snapping when constraints are on
    var l = ShapeBuilder(type: .line, start: pt(0, 0))
    #expect(run(&l, [("d", 100, 6), ("u", 0, 0)], Constraints(enabled: true, ratios: [])) == .finished([.line(start: pt(0, 0), end: pt(100, 0))]))
}
