// mnote — GPL-3.0-or-later.
// Port of rnote-compose shapes (bounds / hitboxes / outline / Transformable).
import CoreGraphics
import Foundation

extension Shape {
    // Rnote Arrow constants.
    private static let arrowTipLength = 10.0
    private static let arrowTipAngle = 13.0 / 16.0 * Double.pi

    /// Arrow head points (left, right), the tip lines growing with the stroke width like Rnote.
    public static func arrowHead(start: CGPoint, tip: CGPoint, strokeWidth: Double = 0) -> (left: CGPoint, right: CGPoint) {
        let len = Geo.distance(start, tip)
        let dir = len == 0 ? CGPoint(x: 1, y: 0) : CGPoint(x: (tip.x - start.x) / len, y: (tip.y - start.y) / len)
        let l = arrowTipLength * (1 + 0.18 * strokeWidth)
        func rot(_ a: Double) -> CGPoint {
            CGPoint(x: (cos(a) * dir.x - sin(a) * dir.y) * l + tip.x, y: (sin(a) * dir.x + cos(a) * dir.y) * l + tip.y)
        }
        return (rot(arrowTipAngle), rot(-arrowTipAngle))
    }

    /// Geometry-only AABB (no stroke width).
    public var bounds: CGRect { bounds(arrowStrokeWidth: 0) }

    private func bounds(arrowStrokeWidth w: Double) -> CGRect {
        switch self {
        case .line(let s, let e): return .bounding(of: [s, e])!
        case .arrow(let s, let t):
            let h = Shape.arrowHead(start: s, tip: t, strokeWidth: w)
            return .bounding(of: [h.left, h.right, s, t])!
        case .rect(let r): return r.bounds
        case .ellipse(let radii, let affine):
            return CGRect(x: -radii.width, y: -radii.height, width: 2 * radii.width, height: 2 * radii.height).transformedBounds(affine)
        case .quadBez(let s, let cp, let e): return Geo.quadBounds(s, cp, e)
        case .cubBez(let s, let c1, let c2, let e): return Geo.cubicBounds(s, c1, c2, e)
        case .polyline(let s, let p), .polygon(let s, let p): return .bounding(of: [s] + p)!
        }
    }

    /// Bounds including the stroke of `style` (Rnote `composed_bounds`; textured strokes are not loosened).
    public func composedBounds(style: Style) -> CGRect {
        let w = style.geometryStrokeWidth
        switch style {
        case .smooth:
            if case .arrow = self { return bounds(arrowStrokeWidth: w).loosened(by: w) }
            return bounds.loosened(by: w * 0.5)
        case .rough:
            let margin = w * 0.5 + 20
            if case .arrow = self { return bounds(arrowStrokeWidth: w).loosened(by: margin) }
            return bounds.loosened(by: margin)
        case .textured: return bounds
        }
    }

    /// Flattened outline as a point list (closed shapes repeat their first point), with segments of about 15px.
    public var outlinePoints: [CGPoint] {
        func sampled(_ n: Int, _ f: (Double) -> CGPoint) -> [CGPoint] { (0...n).map { f(Double($0) / Double(n)) } }
        func count(_ ctrl: [CGPoint]) -> Int {
            let len = zip(ctrl, ctrl.dropFirst()).reduce(0) { $0 + Geo.distance($1.0, $1.1) }
            return max(2, min(256, Int((len / 15).rounded(.up))))
        }
        switch self {
        case .line(let s, let e), .arrow(let s, let e): return [s, e]
        case .rect(let r): return r.corners + [r.corners[0]]
        case .ellipse(let radii, let affine):
            let scale = max(radii.width * hypot(affine.a, affine.b), radii.height * hypot(affine.c, affine.d))
            let n = max(16, min(512, Int((2 * Double.pi * scale / 15).rounded(.up))))
            return sampled(n) { CGPoint(x: radii.width * cos(2 * .pi * $0), y: radii.height * sin(2 * .pi * $0)).applying(affine) }
        case .quadBez(let s, let cp, let e): return sampled(count([s, cp, e])) { Geo.quad(s, cp, e, at: $0) }
        case .cubBez(let s, let c1, let c2, let e): return sampled(count([s, c1, c2, e])) { Geo.cubic(s, c1, c2, e, at: $0) }
        case .polyline(let s, let p): return [s] + p
        case .polygon(let s, let p): return [s] + p + [s]
        }
    }

    /// Many small AABBs along the outline (Rnote `hitboxes`, without stroke width).
    public var hitboxes: [CGRect] { Geo.hitboxes(along: outlinePoints) }

    /// Geometry-only outline (the arrow includes its head lines).
    public var outlinePath: CGPath {
        let p = CGMutablePath()
        switch self {
        case .line(let s, let e): p.move(to: s); p.addLine(to: e)
        case .arrow(let s, let t):
            let h = Shape.arrowHead(start: s, tip: t)
            p.move(to: s); p.addLine(to: t)
            p.move(to: h.left); p.addLine(to: t); p.addLine(to: h.right)
        case .rect(let r): return r.outlinePath
        case .ellipse(let radii, let affine):
            p.addEllipse(in: CGRect(x: -radii.width, y: -radii.height, width: 2 * radii.width, height: 2 * radii.height), transform: affine)
        case .quadBez(let s, let cp, let e): p.move(to: s); p.addQuadCurve(to: e, control: cp)
        case .cubBez(let s, let c1, let c2, let e): p.move(to: s); p.addCurve(to: e, control1: c1, control2: c2)
        case .polyline(let s, let pts): p.move(to: s); p.addLines(between: pts)
        case .polygon(let s, let pts): p.move(to: s); p.addLines(between: pts); p.closeSubpath()
        }
        return p
    }

    /// Maps every point through `t`; affine-based shapes compose `t` after their affine (Rnote semantics).
    public mutating func transform(by t: CGAffineTransform) {
        func m(_ p: CGPoint) -> CGPoint { p.applying(t) }
        switch self {
        case .line(let s, let e): self = .line(start: m(s), end: m(e))
        case .arrow(let s, let tip): self = .arrow(start: m(s), tip: m(tip))
        case .rect(var r): r.transform(by: t); self = .rect(r)
        case .ellipse(let radii, let a): self = .ellipse(radii: radii, affine: a.concatenating(t))
        case .quadBez(let s, let cp, let e): self = .quadBez(start: m(s), cp: m(cp), end: m(e))
        case .cubBez(let s, let c1, let c2, let e): self = .cubBez(start: m(s), cp1: m(c1), cp2: m(c2), end: m(e))
        case .polyline(let s, let p): self = .polyline(start: m(s), path: p.map(m))
        case .polygon(let s, let p): self = .polygon(start: m(s), path: p.map(m))
        }
    }

    public mutating func translate(by v: CGVector) { transform(by: CGAffineTransform(translationX: v.dx, y: v.dy)) }
    public mutating func rotate(angle: Double, center: CGPoint) { transform(by: Geo.rotation(angle, about: center)) }
    public mutating func scale(by s: CGSize, anchor: CGPoint = .zero) { transform(by: Geo.scaling(s, about: anchor)) }
}
