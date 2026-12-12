// mnote — GPL-3.0-or-later.
// Port of rnote-compose penpath (bounds / hitboxes / hittest / Transformable).
import CoreGraphics
import Foundation

extension Segment {
    mutating func transform(by t: CGAffineTransform) {
        func e(_ x: Element) -> Element { Element(pos: x.pos.applying(t), pressure: x.pressure) }
        switch self {
        case .lineTo(let end): self = .lineTo(end: e(end))
        case .quadBezTo(let cp, let end): self = .quadBezTo(cp: cp.applying(t), end: e(end))
        case .cubBezTo(let c1, let c2, let end): self = .cubBezTo(cp1: c1.applying(t), cp2: c2.applying(t), end: e(end))
        }
    }
}

extension PenPath {
    /// Rnote's cap for hitbox sub-segments per path segment.
    private static func subsegments(forLength len: Double) -> Int {
        len < 15 * 5 ? max(1, Int((len / 15).rounded(.up))) : 5
    }

    /// Pen-path elements flattened to `tolerance`; bezier pressures are interpolated between the segment ends.
    public func flattened(tolerance: Double = 0.25) -> [Element] {
        var out = [start]
        var prev = start
        for seg in segments {
            switch seg {
            case .lineTo(let end): out.append(end)
            case .quadBezTo(let cp, let end):
                let n = Self.flattenCount(prev.pos, [cp], end.pos, tolerance)
                for i in 1...n {
                    let t = Double(i) / Double(n)
                    out.append(Element(pos: Geo.quad(prev.pos, cp, end.pos, at: t), pressure: prev.pressure + (end.pressure - prev.pressure) * t))
                }
            case .cubBezTo(let c1, let c2, let end):
                let n = Self.flattenCount(prev.pos, [c1, c2], end.pos, tolerance)
                for i in 1...n {
                    let t = Double(i) / Double(n)
                    out.append(Element(pos: Geo.cubic(prev.pos, c1, c2, end.pos, at: t), pressure: prev.pressure + (end.pressure - prev.pressure) * t))
                }
            }
            prev = seg.end
        }
        return out
    }

    private static func flattenCount(_ a: CGPoint, _ ctrl: [CGPoint], _ b: CGPoint, _ tol: Double) -> Int {
        let chord = Geo.distance(a, b)
        // max control-point deviation from the chord drives the subdivision count
        let dev = ctrl.map { c -> Double in
            chord == 0 ? Geo.distance(a, c) : abs((b.x - a.x) * (a.y - c.y) - (a.x - c.x) * (b.y - a.y)) / chord
        }.max() ?? 0
        return max(1, min(64, Int((dev / tol).squareRoot().rounded(.up))))
    }

    /// Length of the flattened path.
    public var length: Double {
        let pts = flattened().map(\.pos)
        return zip(pts, pts.dropFirst()).reduce(0) { $0 + Geo.distance($1.0, $1.1) }
    }

    /// Exact AABB of the geometry (no stroke width); bezier extrema included.
    public var bounds: CGRect {
        var r = CGRect(origin: start.pos, size: .zero)
        var prev = start.pos
        for seg in segments {
            switch seg {
            case .lineTo(let end): r = r.union(CGRect(origin: end.pos, size: .zero))
            case .quadBezTo(let cp, let end): r = r.union(Geo.quadBounds(prev, cp, end.pos))
            case .cubBezTo(let c1, let c2, let end): r = r.union(Geo.cubicBounds(prev, c1, c2, end.pos))
            }
            prev = seg.end.pos
        }
        return r
    }

    public var outlinePath: CGPath {
        let p = CGMutablePath()
        p.move(to: start.pos)
        for seg in segments {
            switch seg {
            case .lineTo(let end): p.addLine(to: end.pos)
            case .quadBezTo(let cp, let end): p.addQuadCurve(to: end.pos, control: cp)
            case .cubBezTo(let c1, let c2, let end): p.addCurve(to: end.pos, control1: c1, control2: c2)
            }
        }
        return p
    }

    /// Hitbox boxes per segment index (nil index = the lone start point of a segment-less path).
    private func hitboxesBySegment() -> [(index: Int?, boxes: [CGRect])] {
        if segments.isEmpty { return [(nil, [CGRect(origin: start.pos, size: .zero)])] }
        var prev = start.pos
        return segments.enumerated().map { i, seg in
            defer { prev = seg.end.pos }
            let pts: [CGPoint]
            switch seg {
            case .lineTo(let end):
                let n = Self.subsegments(forLength: Geo.distance(prev, end.pos))
                pts = (0...n).map { Geo.lerp(prev, end.pos, Double($0) / Double(n)) }
            case .quadBezTo(let cp, let end):
                let n = Self.subsegments(forLength: Geo.distance(prev, cp) + Geo.distance(cp, end.pos))
                pts = (0...n).map { Geo.quad(prev, cp, end.pos, at: Double($0) / Double(n)) }
            case .cubBezTo(let c1, let c2, let end):
                let n = Self.subsegments(forLength: Geo.distance(prev, c1) + Geo.distance(c1, c2) + Geo.distance(c2, end.pos))
                pts = (0...n).map { Geo.cubic(prev, c1, c2, end.pos, at: Double($0) / Double(n)) }
            }
            return (i, zip(pts, pts.dropFirst()).map { CGRect.bounding(of: [$0, $1])! })
        }
    }

    /// Hitboxes without stroke width.
    public var hitboxes: [CGRect] { hitboxesBySegment().flatMap(\.boxes) }

    /// Indices (ascending) of the segments whose hitboxes, loosened by `loosened`, touch `rect`.
    public func hittest(_ rect: CGRect, loosened: Double = 0) -> [Int] {
        hitboxesBySegment().compactMap { i, boxes in
            guard let i, boxes.contains(where: { $0.loosened(by: loosened).touches(rect) }) else { return nil }
            return i
        }
    }

    public mutating func transform(by t: CGAffineTransform) {
        start.pos = start.pos.applying(t)
        for i in segments.indices { segments[i].transform(by: t) }
    }

    public mutating func translate(by v: CGVector) { transform(by: CGAffineTransform(translationX: v.dx, y: v.dy)) }
    public mutating func rotate(angle: Double, center: CGPoint) { transform(by: Geo.rotation(angle, about: center)) }
    public mutating func scale(by s: CGSize, anchor: CGPoint = .zero) { transform(by: Geo.scaling(s, about: anchor)) }
}
