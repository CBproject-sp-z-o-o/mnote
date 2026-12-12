// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import Testing
@testable import MnoteCore

private func close(_ a: CGRect, _ b: CGRect, _ eps: Double = 1e-6) -> Bool {
    abs(a.minX - b.minX) < eps && abs(a.minY - b.minY) < eps && abs(a.maxX - b.maxX) < eps && abs(a.maxY - b.maxY) < eps
}

private func smooth(_ w: Double = 2) -> Style { var o = SmoothOptions(); o.strokeWidth = w; return .smooth(o) }
private func p(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }

private func lineBrush(_ pts: [CGPoint], width: Double = 2) -> BrushStroke {
    BrushStroke(path: PenPath(start: Element(pos: pts[0]), segments: pts.dropFirst().map { .lineTo(end: Element(pos: $0)) }), style: smooth(width))
}

private let rect100 = TransformedRect(CGRect(x: 0, y: 0, width: 100, height: 50))

private let allShapes: [Shape] = [
    .line(start: p(0, 0), end: p(100, 40)),
    .arrow(start: p(0, 0), tip: p(100, 40)),
    .rect(rect100),
    .ellipse(radii: CGSize(width: 40, height: 20), affine: CGAffineTransform(translationX: 50, y: 50)),
    .quadBez(start: p(0, 0), cp: p(50, 100), end: p(100, 0)),
    .cubBez(start: p(0, 0), cp1: p(30, 100), cp2: p(70, -100), end: p(100, 0)),
    .polyline(start: p(0, 0), path: [p(10, 30), p(60, 5)]),
    .polygon(start: p(0, 0), path: [p(10, 30), p(60, 5)]),
]

private func allStrokes() -> [Stroke] {
    var ts = TextStyle(); ts.fontSize = 20
    return [
        .brush(lineBrush([p(0, 0), p(50, 20), p(80, 80)], width: 4)),
        .text(TextStroke(text: "hi", affine: CGAffineTransform(translationX: 10, y: 10), textStyle: ts)),
        .vectorImage(VectorImage(svgData: "", intrinsicSize: CGSize(width: 10, height: 10), rectangle: rect100)),
        .bitmapImage(BitmapImage(pixels: Data(), pixelWidth: 1, pixelHeight: 1, innerRectangle: rect100, rectangle: rect100)),
    ] + allShapes.map { .shape(ShapeStroke(shape: $0, style: smooth(4))) }
}

@Test func shapeBounds() {
    #expect(close(Shape.line(start: p(10, 40), end: p(0, 0)).bounds, CGRect(x: 0, y: 0, width: 10, height: 40)))
    #expect(close(Shape.rect(rect100).bounds, CGRect(x: 0, y: 0, width: 100, height: 50)))
    #expect(close(allShapes[3].bounds, CGRect(x: 10, y: 30, width: 80, height: 40)))
    #expect(close(allShapes[4].bounds, CGRect(x: 0, y: 0, width: 100, height: 50))) // quad apex at y = 50
    let cub = allShapes[5].bounds
    #expect(cub.minY < -25 && cub.maxY > 25 && cub.minY > -100 && cub.maxY < 100) // extrema beyond the endpoints, inside the control hull
    #expect(close(allShapes[6].bounds, CGRect(x: 0, y: 0, width: 60, height: 30)))
}

@Test func rotatedRectBoundsAndContains() {
    var r = TransformedRect(halfExtents: CGSize(width: 10, height: 5), affine: CGAffineTransform(translationX: 100, y: 100))
    r.transform(by: Geo.rotation(.pi / 2, about: CGPoint(x: 100, y: 100)))
    #expect(close(r.bounds, CGRect(x: 95, y: 90, width: 10, height: 20)))
    #expect(r.contains(p(100, 109)))
    #expect(!r.contains(p(109, 100)))
    #expect(r.corners.count == 4)
}

@Test func composedBoundsPerStyle() {
    let line = Shape.line(start: p(0, 0), end: p(10, 0))
    #expect(close(line.composedBounds(style: smooth(4)), CGRect(x: -2, y: -2, width: 14, height: 4)))
    var rough = RoughOptions(); rough.strokeWidth = 2
    #expect(close(line.composedBounds(style: .rough(rough)), CGRect(x: -21, y: -21, width: 52, height: 42)))
    #expect(close(line.composedBounds(style: .textured(TexturedOptions())), line.bounds))
    // arrow head is wider than the stem
    let arrow = Shape.arrow(start: p(0, 0), tip: p(100, 0))
    #expect(arrow.bounds.height > 0)
    #expect(arrow.composedBounds(style: smooth(2)).width > 100)
}

@Test func brushBoundsAndHitboxes() {
    let s = Stroke.brush(lineBrush([p(0, 0), p(100, 0)], width: 4))
    #expect(close(s.bounds, CGRect(x: -2, y: -2, width: 104, height: 4)))
    #expect(s.hitboxes.count == 5) // Rnote caps long segments at 5 sub-boxes
    #expect(s.hitboxes.allSatisfy { $0.height == 4 })
    #expect(s.contains(point: p(50, 1.5)))
    #expect(!s.contains(point: p(50, 10)))
    #expect(s.contains(point: p(50, 10), tolerance: 8))
}

@Test func penPathFlatteningAndLength() {
    let path = PenPath(start: Element(pos: p(0, 0), pressure: 0), segments: [
        .quadBezTo(cp: p(50, 100), end: Element(pos: p(100, 0), pressure: 1)),
    ])
    let pts = path.flattened()
    #expect(pts.count > 4)
    #expect(pts.first!.pos == p(0, 0) && pts.last!.pos == p(100, 0))
    #expect(pts.map(\.pressure) == pts.map(\.pressure).sorted()) // interpolated 0 -> 1
    #expect(path.length > 100 && path.length < 160)
    #expect(close(path.bounds, CGRect(x: 0, y: 0, width: 100, height: 50)))
    #expect(PenPath(start: Element(pos: p(3, 4))).hitboxes.count == 1)
}

@Test func transformRoundTripAllVariants() {
    for original in allStrokes() {
        var s = original
        s.translate(by: CGVector(dx: 30, dy: -20))
        #expect(close(s.bounds, original.bounds.offsetBy(dx: 30, dy: -20), 1e-6))
        s.translate(by: CGVector(dx: -30, dy: 20))
        #expect(close(s.bounds, original.bounds, 1e-6))

        s.rotate(angle: 0.7, center: p(20, 20))
        s.rotate(angle: -0.7, center: p(20, 20))
        s.scale(by: CGSize(width: 2, height: 3), anchor: p(5, 5))
        s.scale(by: CGSize(width: 0.5, height: 1.0 / 3), anchor: p(5, 5))
        #expect(close(s.bounds, original.bounds, 1e-6), "\(original)")
    }
}

@Test func rotateQuarterTurnMovesGeometry() {
    var s = Stroke.shape(ShapeStroke(shape: .line(start: p(0, 0), end: p(10, 0)), style: smooth(2)))
    s.rotate(angle: .pi / 2, center: .zero)
    guard case .shape(let x) = s, case .line(let a, let b) = x.shape else { Issue.record("not a line"); return }
    #expect(abs(a.x) < 1e-9 && abs(a.y) < 1e-9 && abs(b.x) < 1e-9 && abs(b.y - 10) < 1e-9)
}

@Test func scaleWidthUsesGeometricMean() {
    var s = Stroke.brush(lineBrush([p(0, 0), p(10, 10)], width: 4))
    s.scale(by: CGSize(width: 4, height: 1), anchor: .zero) // sqrt(4*1) = 2
    guard case .brush(let b) = s else { return }
    #expect(b.style.geometryStrokeWidth == 8)
    #expect(b.path.segments.last!.end.pos == p(40, 10))

    // text/images keep no stroke width; affine absorbs the scale
    var img = Stroke.vectorImage(VectorImage(svgData: "", intrinsicSize: .zero, rectangle: rect100))
    img.scale(by: CGSize(width: 2, height: 2), anchor: .zero)
    #expect(close(img.bounds, CGRect(x: 0, y: 0, width: 200, height: 100)))
}

@Test func anchoredScaleKeepsAnchorFixed() {
    var s = Stroke.shape(ShapeStroke(shape: .rect(rect100), style: smooth(0)))
    s.scale(by: CGSize(width: 2, height: 2), anchor: p(100, 50)) // bottom-right corner
    #expect(close(s.bounds, CGRect(x: -100, y: -50, width: 200, height: 100)))
}

@Test func polygonContainment() {
    let s = Stroke.brush(lineBrush([p(10, 10), p(40, 10), p(40, 40)], width: 2))
    let big = [p(0, 0), p(100, 0), p(100, 100), p(0, 100)]
    let small = [p(0, 0), p(30, 0), p(30, 100), p(0, 100)]
    let apart = [p(200, 200), p(300, 200), p(300, 300)]
    #expect(s.isContained(in: big))
    #expect(!s.isContained(in: small))
    #expect(!s.isContained(in: apart))
    // concave polygon notch cutting through the stroke
    let notch = [p(0, 0), p(100, 0), p(100, 100), p(60, 100), p(60, 20), p(55, 20), p(55, 100), p(0, 100)]
    #expect(Stroke.brush(lineBrush([p(20, 50), p(80, 50)])).isContained(in: notch) == false)
}

@Test func rectAndPathIntersection() {
    let s = Stroke.brush(lineBrush([p(0, 0), p(100, 100)], width: 2))
    #expect(s.intersects(rect: CGRect(x: 45, y: 45, width: 10, height: 10)))
    #expect(!s.intersects(rect: CGRect(x: 80, y: 0, width: 10, height: 10))) // inside bounds, off the line
    #expect(s.intersects(path: [p(0, 100), p(100, 0)]))
    #expect(!s.intersects(path: [p(0, 100), p(40, 100)]))
    #expect(s.intersects(path: [p(50, 50)]))
}

@Test func hollowShapeOnlyHitsOutline() {
    let s = Stroke.shape(ShapeStroke(shape: .rect(TransformedRect(CGRect(x: 0, y: 0, width: 100, height: 100))), style: smooth(2)))
    #expect(s.contains(point: p(0, 50)))
    #expect(!s.contains(point: p(50, 50)))
    #expect(s.intersects(path: [p(-10, 50), p(10, 50)]))
    #expect(!s.intersects(path: [p(40, 40), p(60, 60)]))
}

@Test func splitRemovesHitSegments() {
    // 11 points => 10 segments; eraser hits around x = 50 (segments 4 and 5 touch it)
    let b = lineBrush((0...10).map { p(Double($0) * 10, 0) }, width: 2)
    let pieces = b.split(byHitRect: CGRect(x: 48, y: -3, width: 4, height: 6))
    #expect(pieces.count == 2)
    #expect(pieces[0].path.start.pos == p(0, 0))
    #expect(pieces[0].path.segments.count == 4)
    #expect(pieces[1].path.start.pos == p(60, 0)) // end of the last hit segment
    #expect(pieces[1].path.segments.count == 4)
    #expect(pieces.allSatisfy { $0.style == b.style })
}

@Test func splitEdgeCases() {
    let b = lineBrush((0...10).map { p(Double($0) * 10, 0) }, width: 2)
    #expect(b.split(byHitRect: CGRect(x: 500, y: 500, width: 1, height: 1)) == [b])
    #expect(b.split(byHitRect: CGRect(x: -1, y: -1, width: 3, height: 2)).count == 1) // head erased, tail kept
    #expect(b.split(byHitRect: CGRect(x: -5, y: -5, width: 200, height: 10)).isEmpty)
    let tail = b.split(byHitRect: CGRect(x: 99, y: -1, width: 3, height: 2))
    #expect(tail.count == 1 && tail[0].path.start.pos == p(0, 0) && tail[0].path.segments.count == 9)
}
