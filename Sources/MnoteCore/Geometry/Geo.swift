// mnote — GPL-3.0-or-later.
// Low-level geometry helpers shared by shapes, strokes and (via `public`) the engine's pens.
import CoreGraphics
import Foundation

extension CGRect {
    /// AABB of the points; nil when empty.
    public static func bounding<S: Sequence>(of points: S) -> CGRect? where S.Element == CGPoint {
        var it = points.makeIterator()
        guard let f = it.next() else { return nil }
        var (x0, y0, x1, y1) = (f.x, f.y, f.x, f.y)
        while let p = it.next() { x0 = min(x0, p.x); y0 = min(y0, p.y); x1 = max(x1, p.x); y1 = max(y1, p.y) }
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// Grown by `d` on every side (p2d `loosened`).
    public func loosened(by d: Double) -> CGRect { CGRect(x: minX - d, y: minY - d, width: width + 2 * d, height: height + 2 * d) }

    /// Inclusive overlap test that, unlike `intersects`, also works for zero-sized rects.
    public func touches(_ o: CGRect) -> Bool { minX <= o.maxX && o.minX <= maxX && minY <= o.maxY && o.minY <= maxY }

    /// Inclusive containment of a whole rect (works for zero-sized rects).
    public func encloses(_ o: CGRect) -> Bool { minX <= o.minX && o.maxX <= maxX && minY <= o.minY && o.maxY <= maxY }

    /// Corners in order top-left, top-right, bottom-right, bottom-left (y down).
    public var cornerPoints: [CGPoint] { [CGPoint(x: minX, y: minY), CGPoint(x: maxX, y: minY), CGPoint(x: maxX, y: maxY), CGPoint(x: minX, y: maxY)] }

    /// AABB of this rect mapped through `t`.
    public func transformedBounds(_ t: CGAffineTransform) -> CGRect { .bounding(of: cornerPoints.map { $0.applying(t) })! }
}

public enum Geo {
    /// Even-odd point-in-polygon (the polygon is implicitly closed).
    public static func polygon(_ poly: [CGPoint], contains p: CGPoint) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in poly.indices {
            let a = poly[i], b = poly[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    /// Whether the closed segment a-b touches the (inclusive) rect (Liang–Barsky).
    public static func segment(_ a: CGPoint, _ b: CGPoint, touches r: CGRect) -> Bool {
        var t0 = 0.0, t1 = 1.0
        let dx = b.x - a.x, dy = b.y - a.y
        for (p, q) in [(-dx, a.x - r.minX), (dx, r.maxX - a.x), (-dy, a.y - r.minY), (dy, r.maxY - a.y)] {
            if p == 0 {
                if q < 0 { return false }
            } else {
                let t = q / p
                if p < 0 { if t > t1 { return false }; t0 = max(t0, t) } else { if t < t0 { return false }; t1 = min(t1, t) }
            }
        }
        return true
    }

    /// Whether the open polyline touches the rect (a single point counts as a degenerate segment).
    public static func polyline(_ pts: [CGPoint], touches r: CGRect) -> Bool {
        if pts.count == 1 { return r.minX <= pts[0].x && pts[0].x <= r.maxX && r.minY <= pts[0].y && pts[0].y <= r.maxY }
        return zip(pts, pts.dropFirst()).contains { segment($0, $1, touches: r) }
    }

    /// Whether `r` lies entirely inside the closed polygon.
    public static func polygon(_ poly: [CGPoint], encloses r: CGRect) -> Bool {
        let c = r.cornerPoints
        guard c.allSatisfy({ polygon(poly, contains: $0) }) else { return false }
        var j = poly.count - 1
        for i in poly.indices {
            for k in c.indices where properlyCross(poly[j], poly[i], c[k], c[(k + 1) % 4]) { return false }
            j = i
        }
        return true
    }

    static func properlyCross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func o(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> Double { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        let (o1, o2, o3, o4) = (o(a, b, c), o(a, b, d), o(c, d, a), o(c, d, b))
        return o1 * o2 < 0 && o3 * o4 < 0
    }

    public static func distance(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(b.x - a.x, b.y - a.y) }
    public static func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t) }

    public static func quad(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, at t: Double) -> CGPoint {
        let u = 1 - t
        return CGPoint(x: u * u * p0.x + 2 * u * t * p1.x + t * t * p2.x, y: u * u * p0.y + 2 * u * t * p1.y + t * t * p2.y)
    }

    public static func cubic(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint, at t: Double) -> CGPoint {
        let u = 1 - t
        let (a, b, c, d) = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
        return CGPoint(x: a * p0.x + b * p1.x + c * p2.x + d * p3.x, y: a * p0.y + b * p1.y + c * p2.y + d * p3.y)
    }

    /// Exact AABB of a quadratic bezier (endpoints plus per-axis extrema).
    public static func quadBounds(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint) -> CGRect {
        var pts = [p0, p2]
        for axis in [\CGPoint.x, \CGPoint.y] {
            let den = p0[keyPath: axis] - 2 * p1[keyPath: axis] + p2[keyPath: axis]
            if den != 0 {
                let t = (p0[keyPath: axis] - p1[keyPath: axis]) / den
                if t > 0, t < 1 { pts.append(quad(p0, p1, p2, at: t)) }
            }
        }
        return .bounding(of: pts)!
    }

    /// Exact AABB of a cubic bezier.
    public static func cubicBounds(_ p0: CGPoint, _ p1: CGPoint, _ p2: CGPoint, _ p3: CGPoint) -> CGRect {
        var pts = [p0, p3]
        for axis in [\CGPoint.x, \CGPoint.y] {
            let (a0, a1, a2, a3) = (p0[keyPath: axis], p1[keyPath: axis], p2[keyPath: axis], p3[keyPath: axis])
            // derivative / 3 = a t^2 + b t + c
            let a = -a0 + 3 * a1 - 3 * a2 + a3, b = 2 * (a0 - 2 * a1 + a2), c = a1 - a0
            var roots: [Double] = []
            if abs(a) < 1e-12 {
                if b != 0 { roots = [-c / b] }
            } else {
                let disc = b * b - 4 * a * c
                if disc >= 0 { let s = disc.squareRoot(); roots = [(-b + s) / (2 * a), (-b - s) / (2 * a)] }
            }
            for t in roots where t > 0 && t < 1 { pts.append(cubic(p0, p1, p2, p3, at: t)) }
        }
        return .bounding(of: pts)!
    }

    /// Boxes of the consecutive point pairs, each pair cut into pieces of at most `maxLen` (Rnote's 15px hitbox elements).
    public static func hitboxes(along pts: [CGPoint], maxLen: Double = 15) -> [CGRect] {
        guard let first = pts.first else { return [] }
        if pts.count == 1 { return [CGRect(origin: first, size: .zero)] }
        return zip(pts, pts.dropFirst()).flatMap { a, b -> [CGRect] in
            let n = max(1, Int((distance(a, b) / maxLen).rounded(.up)))
            return (0..<n).map { i in .bounding(of: [lerp(a, b, Double(i) / Double(n)), lerp(a, b, Double(i + 1) / Double(n))])! }
        }
    }

    /// Transform scaling by `s` about `anchor` (translate(-anchor), scale, translate(anchor)).
    public static func scaling(_ s: CGSize, about anchor: CGPoint) -> CGAffineTransform {
        CGAffineTransform(translationX: -anchor.x, y: -anchor.y)
            .concatenating(CGAffineTransform(scaleX: s.width, y: s.height))
            .concatenating(CGAffineTransform(translationX: anchor.x, y: anchor.y))
    }

    /// Transform rotating by `angle` (radians) about `center`.
    public static func rotation(_ angle: Double, about center: CGPoint) -> CGAffineTransform {
        CGAffineTransform(translationX: -center.x, y: -center.y)
            .concatenating(CGAffineTransform(rotationAngle: angle))
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
    }
}
