// mnote — GPL-3.0-or-later.
// Port of rnote-engine strokes: bounds, hitboxes, hit tests, Transformable, eraser split.
import CoreGraphics
import Foundation

extension Style {
    var geometryStrokeWidth: Double {
        switch self {
        case .smooth(let o): o.strokeWidth
        case .rough(let o): o.strokeWidth
        case .textured(let o): o.strokeWidth
        }
    }

    func withStrokeWidth(_ w: Double) -> Style {
        switch self {
        case .smooth(var o): o.strokeWidth = w; return .smooth(o)
        case .rough(var o): o.strokeWidth = w; return .rough(o)
        case .textured(var o): o.strokeWidth = w; return .textured(o)
        }
    }
}

extension Stroke {
    /// AABB including the stroke width (brush: half width around the path, as Rnote; text: laid-out box).
    public var bounds: CGRect {
        switch self {
        case .brush(let b): b.path.bounds.loosened(by: b.style.geometryStrokeWidth * 0.5)
        case .shape(let s): s.shape.composedBounds(style: s.style)
        case .text(let t):
            CGRect(origin: .zero, size: CGSize(width: max(t.layoutSize.width, 1), height: max(t.layoutSize.height, 1))).transformedBounds(t.affine)
        case .vectorImage(let v): v.rectangle.bounds
        case .bitmapImage(let b): b.rectangle.bounds
        }
    }

    /// Small AABBs along the stroke, loosened by half the stroke width. Text and images use their bounds.
    public var hitboxes: [CGRect] {
        switch self {
        case .brush(let b): b.path.hitboxes.map { $0.loosened(by: b.style.geometryStrokeWidth * 0.5) }
        case .shape(let s): s.shape.hitboxes.map { $0.loosened(by: s.style.geometryStrokeWidth * 0.5) }
        case .text, .vectorImage, .bitmapImage: [bounds]
        }
    }

    /// Geometry outline (images/text: their bounds rectangle).
    public var outlinePath: CGPath {
        switch self {
        case .brush(let b): b.path.outlinePath
        case .shape(let s): s.shape.outlinePath
        case .text, .vectorImage, .bitmapImage: CGPath(rect: bounds, transform: nil)
        }
    }

    /// Whether `point` is inside any hitbox grown by `tolerance`.
    public func contains(point: CGPoint, tolerance: Double = 0) -> Bool {
        hitboxes.contains { $0.loosened(by: tolerance).touches(CGRect(origin: point, size: .zero)) }
    }

    /// Selector polygon mode: every hitbox lies inside the (implicitly closed) polygon.
    public func isContained(in polygon: [CGPoint]) -> Bool {
        guard polygon.count >= 3 else { return false }
        if Geo.polygon(polygon, encloses: bounds) { return true }
        let boxes = hitboxes
        return !boxes.isEmpty && boxes.allSatisfy { Geo.polygon(polygon, encloses: $0) }
    }

    /// Selector rect mode / eraser: some hitbox touches `rect`.
    public func intersects(rect: CGRect) -> Bool {
        bounds.touches(rect) && hitboxes.contains { $0.touches(rect) }
    }

    /// Selector intersecting-path mode: the open polyline crosses some hitbox.
    public func intersects(path: [CGPoint]) -> Bool {
        guard let pb = CGRect.bounding(of: path), bounds.touches(pb) else { return false }
        return hitboxes.contains { Geo.polyline(path, touches: $0) }
    }

    // MARK: Transforms (Rnote `Transformable`)

    private mutating func transformGeometry(_ t: CGAffineTransform) {
        switch self {
        case .brush(var b): b.path.transform(by: t); self = .brush(b)
        case .shape(var s): s.shape.transform(by: t); self = .shape(s)
        case .text(var x): x.affine = x.affine.concatenating(t); self = .text(x)
        case .vectorImage(var v): v.rectangle.transform(by: t); self = .vectorImage(v)
        case .bitmapImage(var b): b.rectangle.transform(by: t); self = .bitmapImage(b)
        }
    }

    public mutating func translate(by v: CGVector) { transformGeometry(CGAffineTransform(translationX: v.dx, y: v.dy)) }

    public mutating func rotate(angle: Double, center: CGPoint) { transformGeometry(Geo.rotation(angle, about: center)) }

    /// Resize about `anchor` (the selector pivot). Brush/shape stroke widths scale by the geometric mean of the factors.
    public mutating func scale(by s: CGSize, anchor: CGPoint = .zero) {
        transformGeometry(Geo.scaling(s, about: anchor))
        let k = (s.width * s.height).squareRoot()
        switch self {
        case .brush(var b): b.style = b.style.withStrokeWidth(b.style.geometryStrokeWidth * k); self = .brush(b)
        case .shape(var x): x.style = x.style.withStrokeWidth(x.style.geometryStrokeWidth * k); self = .shape(x)
        default: break
        }
    }
}

extension BrushStroke {
    /// Eraser "split colliding strokes": removes the segments hit by `rect` and returns the remaining pieces in path order.
    /// Returns `[self]` when nothing is hit and `[]` when nothing is left (Rnote trashes the stroke).
    public func split(byHitRect rect: CGRect) -> [BrushStroke] {
        let w = style.geometryStrokeWidth
        let segs = path.segments
        guard path.bounds.loosened(by: w * 0.5).touches(rect), let first = path.hittest(rect, loosened: w * 0.5).first else { return [self] }
        let hits = path.hittest(rect, loosened: w * 0.5)

        var pieces: [BrushStroke] = []
        if first > 0 { pieces.append(BrushStroke(path: PenPath(start: path.start, segments: Array(segs[..<first])), style: style)) }
        // Between two hits, the first hit segment's end starts the piece; pieces need at least one more segment.
        for (prev, next) in zip(hits, hits.dropFirst() + [segs.count]) where next - prev > 1 {
            pieces.append(BrushStroke(path: PenPath(start: segs[prev].end, segments: Array(segs[(prev + 1)..<next])), style: style))
        }
        return pieces
    }
}
