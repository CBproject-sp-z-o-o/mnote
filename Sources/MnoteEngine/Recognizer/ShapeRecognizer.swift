// mnote — GPL-3.0-or-later. Hold-to-recognize: turns a hand-drawn stroke into a clean shape.
import CoreGraphics
import Foundation
import MnoteCore

public enum ShapeRecognizer {
    public static func recognize(_ input: [CGPoint]) -> Shape? {
        guard let first = input.first, let last = input.last else { return nil }
        let len = pathLength(input)
        guard input.count >= 6, len >= 24 else { return nil }
        let pts = resample(input, count: 128)

        if dist(first, last) > 0.2 * len {
            return recognizeLine(input, pts, len) ?? recognizeArrow(pts, len)
        }
        // Closed: drawn about once (overlap/overshoot allowed), not scribbled over.
        return fitEllipse(pts, len) ?? fitRect(pts, len) ?? fitPolygon(pts, len)
    }

    // MARK: Open shapes
    private static func recognizeLine(_ raw: [CGPoint], _ pts: [CGPoint], _ len: Double) -> Shape? {
        let a = raw[0], b = raw[raw.count - 1]
        let chord = dist(a, b)
        guard chord > 0, len < 1.12 * chord else { return nil }
        let dev = pts.map { distToLine($0, a, b) }.max() ?? 0
        return dev < 0.05 * chord ? .line(start: a, end: b) : nil
    }

    private static func recognizeArrow(_ pts: [CGPoint], _ len: Double) -> Shape? {
        let v = rdp(pts, eps: max(0.03 * len, 2))
        guard v.count >= 3, v.count <= 6 else { return nil }
        let a = v[0]
        for j in 1..<(v.count - 1) {
            let tip = v[j]
            let shaft = dist(a, tip)
            guard shaft > 0 else { continue }
            let head = Array(v[(j + 1)...])
            let headLen = pathLength([tip] + head)
            guard headLen >= 0.08 * shaft, headLen <= 0.6 * shaft,
                  head.allSatisfy({ dist($0, tip) <= 0.45 * shaft }) else { continue }
            // straight shaft, then a sharp turn back at the tip
            let upTo = pts.firstIndex { dist($0, tip) < 0.05 * shaft } ?? pts.count
            guard pts[..<upTo].allSatisfy({ distToLine($0, a, tip) < 0.06 * shaft }) else { continue }
            let d1 = CGVector(dx: tip.x - a.x, dy: tip.y - a.y), d2 = CGVector(dx: head[0].x - tip.x, dy: head[0].y - tip.y)
            let turn = abs(atan2(d1.dx * d2.dy - d1.dy * d2.dx, d1.dx * d2.dx + d1.dy * d2.dy))
            if turn > 100 * .pi / 180 && turn < 178 * .pi / 180 { return .arrow(start: a, tip: tip) }
        }
        return nil
    }

    // MARK: Closed shapes
    /// Points in a frame rotated by `-angle` (so a rotated shape becomes axis aligned).
    private static func rotated(_ p: [CGPoint], _ angle: Double) -> [CGPoint] {
        let c = cos(angle), s = sin(angle)
        return p.map { CGPoint(x: $0.x * c + $0.y * s, y: -$0.x * s + $0.y * c) }
    }

    private static func extents(_ p: [CGPoint]) -> (minX: Double, maxX: Double, minY: Double, maxY: Double) {
        var e = (minX: Double.infinity, maxX: -Double.infinity, minY: Double.infinity, maxY: -Double.infinity)
        for q in p {
            e.minX = min(e.minX, q.x); e.maxX = max(e.maxX, q.x)
            e.minY = min(e.minY, q.y); e.maxY = max(e.maxY, q.y)
        }
        return e
    }

    private static func affine(center c: CGPoint, angle: Double) -> CGAffineTransform {
        CGAffineTransform(rotationAngle: angle).concatenating(CGAffineTransform(translationX: c.x, y: c.y))
    }

    /// Frame-local point back to world coordinates.
    private static func unrotate(_ x: Double, _ y: Double, _ angle: Double) -> CGPoint {
        CGPoint(x: x * cos(angle) - y * sin(angle), y: x * sin(angle) + y * cos(angle))
    }

    private static func fitEllipse(_ pts: [CGPoint], _ len: Double) -> Shape? {
        let n = Double(pts.count)
        let mx = pts.map(\.x).reduce(0, +) / n, my = pts.map(\.y).reduce(0, +) / n
        var sxx = 0.0, syy = 0.0, sxy = 0.0
        for p in pts { sxx += (p.x - mx) * (p.x - mx); syy += (p.y - my) * (p.y - my); sxy += (p.x - mx) * (p.y - my) }
        let angle = 0.5 * atan2(2 * sxy, sxx - syy)
        let r = rotated(pts, angle)
        let e = extents(r)
        let a = (e.maxX - e.minX) / 2, b = (e.maxY - e.minY) / 2
        guard a >= 6, b >= 6 else { return nil }
        let cx = (e.maxX + e.minX) / 2, cy = (e.maxY + e.minY) / 2
        let dev = r.map { p -> Double in
            let u = (p.x - cx) / a, w = (p.y - cy) / b
            return abs((u * u + w * w).squareRoot() - 1)
        }
        guard dev.reduce(0, +) / n < 0.07, (dev.max() ?? 1) < 0.22 else { return nil }
        let perim = Double.pi * (3 * (a + b) - ((3 * a + b) * (a + 3 * b)).squareRoot())
        guard len > 0.8 * perim, len < 1.4 * perim else { return nil }
        let center = unrotate(cx, cy, angle)
        if abs(a - b) < 0.1 * max(a, b) {
            let rad = (a + b) / 2
            return .ellipse(radii: CGSize(width: rad, height: rad), affine: affine(center: center, angle: 0))
        }
        return .ellipse(radii: CGSize(width: a, height: b), affine: affine(center: center, angle: angle))
    }

    private static func fitRect(_ pts: [CGPoint], _ len: Double) -> Shape? {
        var best = (area: Double.infinity, angle: 0.0)
        for deg in stride(from: 0.0, to: 90, by: 1) {
            let e = extents(rotated(pts, deg * .pi / 180))
            let area = (e.maxX - e.minX) * (e.maxY - e.minY)
            if area < best.area { best = (area, deg * .pi / 180) }
        }
        var angle = best.angle
        if angle < 3 * .pi / 180 || angle > 87 * .pi / 180 { angle = 0 }
        let r = rotated(pts, angle)
        let e = extents(r)
        let w = e.maxX - e.minX, h = e.maxY - e.minY
        guard min(w, h) >= 8, min(w, h) >= 0.1 * max(w, h) else { return nil }
        let side = (w + h) / 2
        let d = r.map { min($0.x - e.minX, e.maxX - $0.x, $0.y - e.minY, e.maxY - $0.y) }
        guard d.reduce(0, +) / Double(d.count) < 0.04 * side, (d.max() ?? 1) < 0.1 * side else { return nil }
        for corner in [(e.minX, e.minY), (e.maxX, e.minY), (e.maxX, e.maxY), (e.minX, e.maxY)] {
            guard r.contains(where: { hypot($0.x - corner.0, $0.y - corner.1) < 0.15 * side }) else { return nil }
        }
        guard len > 0.8 * 2 * (w + h), len < 1.4 * 2 * (w + h) else { return nil }
        let center = unrotate((e.maxX + e.minX) / 2, (e.maxY + e.minY) / 2, angle)
        return .rect(TransformedRect(halfExtents: CGSize(width: w / 2, height: h / 2), affine: affine(center: center, angle: angle)))
    }

    /// Closed polygon with 3...5 corners (triangle, any quadrilateral, pentagon). Rects are tried before this.
    private static func fitPolygon(_ pts: [CGPoint], _ len: Double) -> Shape? {
        let loop = pts + [pts[0]]
        let m = loop.indices.max { dist(loop[$0], loop[0]) < dist(loop[$1], loop[0]) }!
        let eps = 0.05 * len
        var v = Array(rdp(Array(loop[0...m]), eps: eps).dropLast()) + Array(rdp(Array(loop[m...]), eps: eps).dropLast())
        // The start point is not necessarily a corner: drop vertices that barely turn.
        func turn(_ i: Int) -> Double {
            let a = v[(i + v.count - 1) % v.count], b = v[i], c = v[(i + 1) % v.count]
            let d1 = CGVector(dx: b.x - a.x, dy: b.y - a.y), d2 = CGVector(dx: c.x - b.x, dy: c.y - b.y)
            return abs(atan2(d1.dx * d2.dy - d1.dy * d2.dx, d1.dx * d2.dx + d1.dy * d2.dy))
        }
        while v.count > 3, let i = v.indices.min(by: { turn($0) < turn($1) }), turn(i) < 25 * .pi / 180 { v.remove(at: i) }
        guard (3...5).contains(v.count) else { return nil }
        v = refineCorners(v, in: pts)
        let perim = v.indices.map { dist(v[$0], v[($0 + 1) % v.count]) }
        let total = perim.reduce(0, +)
        guard perim.min()! > (v.count == 3 ? 0.1 : 0.06) * len, len < 1.4 * total, len > 0.8 * total else { return nil }
        // simple polygon only (no bow-ties)
        let n = v.count
        for i in 0..<n { for j in min(i + 2, n)..<n where !(i == 0 && j == n - 1) {
            if segmentsCross(v[i], v[(i + 1) % n], v[j], v[(j + 1) % n]) { return nil }
        } }
        return .polygon(start: v[0], path: Array(v.dropFirst()))
    }

    /// RDP can pick any point of a plateau (e.g. both lower corners of a parallelogram are equally far from the chord).
    /// Re-pick each corner as the point of the ring between its neighbours that is farthest from their chord.
    private static func refineCorners(_ v: [CGPoint], in ring: [CGPoint]) -> [CGPoint] {
        let n = ring.count
        var idx = v.compactMap { c in ring.firstIndex(of: c) }
        guard idx.count == v.count else { return v }
        for _ in 0..<2 {
            for k in idx.indices {
                let a = idx[(k + idx.count - 1) % idx.count], c = idx[(k + 1) % idx.count]
                var i = (a + 1) % n, best = idx[k], dmax = -1.0
                while i != c {
                    let d = distToLine(ring[i], ring[a], ring[c])
                    if d > dmax { dmax = d; best = i }
                    i = (i + 1) % n
                }
                idx[k] = best
            }
        }
        return idx.map { ring[$0] }
    }

    private static func segmentsCross(_ a: CGPoint, _ b: CGPoint, _ c: CGPoint, _ d: CGPoint) -> Bool {
        func side(_ p: CGPoint, _ q: CGPoint, _ r: CGPoint) -> Double { (q.x - p.x) * (r.y - p.y) - (q.y - p.y) * (r.x - p.x) }
        return side(a, b, c) * side(a, b, d) < 0 && side(c, d, a) * side(c, d, b) < 0
    }

    // MARK: Geometry
    private static func dist(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }

    private static func pathLength(_ p: [CGPoint]) -> Double {
        zip(p, p.dropFirst()).reduce(0) { $0 + dist($1.0, $1.1) }
    }

    private static func distToLine(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y, l = hypot(dx, dy)
        return l == 0 ? dist(p, a) : abs((p.x - a.x) * dy - (p.y - a.y) * dx) / l
    }

    private static func resample(_ p: [CGPoint], count: Int) -> [CGPoint] {
        let step = pathLength(p) / Double(count - 1)
        var out = [p[0]], acc = 0.0, prev = p[0]
        for q in p.dropFirst() {
            var seg = dist(prev, q)
            while seg > 0, acc + seg >= step {
                let t = (step - acc) / seg
                prev = CGPoint(x: prev.x + (q.x - prev.x) * t, y: prev.y + (q.y - prev.y) * t)
                out.append(prev)
                seg = dist(prev, q); acc = 0
            }
            acc += seg; prev = q
        }
        if out.count < count { out.append(p[p.count - 1]) }
        return out
    }

    /// Ramer–Douglas–Peucker.
    private static func rdp(_ p: [CGPoint], eps: Double) -> [CGPoint] {
        guard p.count > 2 else { return p }
        var idx = 0, dmax = 0.0
        for i in 1..<(p.count - 1) {
            let d = distToLine(p[i], p[0], p[p.count - 1])
            if d > dmax { dmax = d; idx = i }
        }
        guard dmax > eps else { return [p[0], p[p.count - 1]] }
        return Array(rdp(Array(p[...idx]), eps: eps).dropLast()) + rdp(Array(p[idx...]), eps: eps)
    }
}

/// Detects the pen resting in place while down. Feed every sample (also periodic ticks with the same position).
public struct HoldDetector: Sendable {
    public var radius = 3.0
    public var duration = 0.6
    private var anchor: CGPoint?
    private var since = 0.0
    public init() {}

    public mutating func reset() { anchor = nil }

    public mutating func feed(_ s: InputSample) -> Bool {
        switch s.phase {
        case .down:
            anchor = s.pos; since = s.time
            return false
        case .move:
            guard let a = anchor, hypot(s.pos.x - a.x, s.pos.y - a.y) <= radius else {
                anchor = s.pos; since = s.time
                return false
            }
            return s.time - since >= duration
        default:
            anchor = nil
            return false
        }
    }
}
