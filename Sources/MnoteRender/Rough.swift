// mnote — GPL-3.0-or-later.
// Port of the roughr 0.14 core (rough.js) as used by rnote-compose/src/style/rough, with Rnote's options:
// roughness 1, bowing 2, max randomness offset 2, curve fitting 0.95, curve step count 9, hachure gap = 4 * stroke width.
import CoreGraphics
import Foundation
import MnoteCore

struct RoughGen {
    enum Kind { case path, fillPath, fillSketch }
    struct Op { enum K { case move, line, curve }; var k: K; var d: [Double] }
    struct OpSet { var kind: Kind; var ops: [Op] }
    typealias Pt = CGPoint

    var rng: Rng
    let strokeWidth: Double
    var hachureAngle: Double // degrees
    let fillStyle: FillStyle
    let roughness = 1.0, bowing = 2.0, maxOffset = 2.0, curveFitting = 0.95, stepCount = 9.0
    var hachureGap = -1.0

    init(_ o: RoughOptions) {
        rng = Rng(seed: o.seed ?? 345) // roughr's default seed
        strokeWidth = o.strokeWidth
        // Rnote stores radians; the model's -41 default is degrees.
        hachureAngle = abs(o.hachureAngle) > 2 * .pi ? o.hachureAngle : o.hachureAngle * 180 / .pi
        fillStyle = o.fillStyle
    }

    // MARK: random offsets
    mutating func offset(_ lo: Double, _ hi: Double, _ gain: Double = 1) -> Double { roughness * gain * (rng.unit() * (hi - lo) + lo) }
    mutating func off(_ x: Double, _ gain: Double = 1) -> Double { offset(-x, x, gain) }

    // MARK: primitives
    mutating func line(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, overlay: Bool) -> [Op] {
        let lenSq = (x1 - x2) * (x1 - x2) + (y1 - y2) * (y1 - y2), len = lenSq.squareRoot()
        let gain = len < 200 ? 1 : len > 500 ? 0.4 : -0.0016668 * len + 1.233334
        var offs = maxOffset
        if offs * offs * 100 > lenSq { offs = len / 10 }
        let half = offs / 2
        let diverge = 0.2 + rng.unit() * 0.2
        var mx = bowing * maxOffset * (y2 - y1) / 200, my = bowing * maxOffset * (x1 - x2) / 200
        mx = off(mx, gain); my = off(my, gain)
        let r = overlay ? half : offs
        var ops = [Op(k: .move, d: [x1 + off(r, gain), y1 + off(r, gain)])]
        let c1x = mx + x1 + (x2 - x1) * diverge + off(r, gain), c1y = my + y1 + (y2 - y1) * diverge + off(r, gain)
        let c2x = mx + x1 + 2 * (x2 - x1) * diverge + off(r, gain), c2y = my + y1 + 2 * (y2 - y1) * diverge + off(r, gain)
        ops.append(Op(k: .curve, d: [c1x, c1y, c2x, c2y, x2 + off(r, gain), y2 + off(r, gain)]))
        return ops
    }

    mutating func doubleLine(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double) -> [Op] {
        line(x1, y1, x2, y2, overlay: false) + line(x1, y1, x2, y2, overlay: true)
    }

    mutating func linearPath(_ p: [Pt], close: Bool) -> OpSet {
        var ops: [Op] = []
        if p.count >= 2 {
            for i in 0..<(p.count - 1) { ops += doubleLine(p[i].x, p[i].y, p[i + 1].x, p[i + 1].y) }
            if close && p.count > 2 { ops += doubleLine(p[p.count - 1].x, p[p.count - 1].y, p[0].x, p[0].y) }
        }
        return OpSet(kind: .path, ops: ops)
    }

    mutating func bezierTo(_ s: Pt, _ c1: Pt, _ c2: Pt, _ e: Pt) -> OpSet {
        var ops: [Op] = []
        let ros = [maxOffset, maxOffset + 0.3]
        for i in 0..<2 {
            ops.append(Op(k: .move, d: i == 0 ? [s.x, s.y] : [s.x + off(ros[0]), s.y + off(ros[0])]))
            let f = Pt(x: e.x + off(ros[i]), y: e.y + off(ros[i]))
            ops.append(Op(k: .curve, d: [c1.x + off(ros[i]), c1.y + off(ros[i]), c2.x + off(ros[i]), c2.y + off(ros[i]), f.x, f.y]))
        }
        return OpSet(kind: .path, ops: ops)
    }

    mutating func quadTo(_ s: Pt, _ cp: Pt, _ e: Pt) -> OpSet {
        bezierTo(s, s + (cp - s) * (2.0 / 3), e + (cp - e) * (2.0 / 3), e)
    }

    /// Catmull-Rom style curve through the points (roughr `_curve`, tightness 0).
    func curveOps(_ p: [Pt]) -> [Op] {
        var ops: [Op] = []
        if p.count > 3 {
            ops.append(Op(k: .move, d: [p[1].x, p[1].y]))
            var i = 1
            while i + 2 < p.count {
                let b1 = Pt(x: p[i].x + (p[i + 1].x - p[i - 1].x) / 6, y: p[i].y + (p[i + 1].y - p[i - 1].y) / 6)
                let b2 = Pt(x: p[i + 1].x + (p[i].x - p[i + 2].x) / 6, y: p[i + 1].y + (p[i].y - p[i + 2].y) / 6)
                ops.append(Op(k: .curve, d: [b1.x, b1.y, b2.x, b2.y, p[i + 1].x, p[i + 1].y]))
                i += 1
            }
        } else if p.count == 3 {
            ops.append(Op(k: .move, d: [p[1].x, p[1].y]))
            ops.append(Op(k: .curve, d: [p[1].x, p[1].y, p[2].x, p[2].y, p[2].x, p[2].y]))
        }
        return ops
    }

    mutating func ellipseParams(_ w: Double, _ h: Double) -> (inc: Double, rx: Double, ry: Double) {
        let psq = (Double.pi * 2 * (((w / 2) * (w / 2) + (h / 2) * (h / 2)) / 2).squareRoot()).squareRoot()
        let steps = max(stepCount, stepCount / 200.0.squareRoot() * psq).rounded(.up)
        let rnd = 1 - curveFitting
        var rx = abs(w / 2), ry = abs(h / 2)
        rx += off(rx * rnd); ry += off(ry * rnd)
        return (2 * .pi / steps, rx, ry)
    }

    mutating func ellipsePoints(_ inc: Double, _ cx: Double, _ cy: Double, _ rx: Double, _ ry: Double, _ offs: Double, _ overlap: Double) -> (all: [Pt], core: [Pt]) {
        var core: [Pt] = [], all: [Pt] = []
        let radOffset = off(0.5) - .pi / 2
        all.append(Pt(x: off(offs) + cx + 0.9 * rx * cos(radOffset - inc), y: off(offs) + cy + 0.9 * ry * sin(radOffset - inc)))
        let end = .pi * 2 + radOffset - 0.01
        var a = radOffset
        while a < end {
            let p = Pt(x: off(offs) + cx + rx * cos(a), y: off(offs) + cy + ry * sin(a))
            core.append(p); all.append(p)
            a += inc
        }
        all.append(Pt(x: off(offs) + cx + rx * cos(radOffset + .pi * 2 + overlap * 0.5), y: off(offs) + cy + ry * sin(radOffset + .pi * 2 + overlap * 0.5)))
        all.append(Pt(x: off(offs) + cx + 0.98 * rx * cos(radOffset + overlap), y: off(offs) + cy + 0.98 * ry * sin(radOffset + overlap)))
        all.append(Pt(x: off(offs) + cx + 0.9 * rx * cos(radOffset + overlap * 0.5), y: off(offs) + cy + 0.9 * ry * sin(radOffset + overlap * 0.5)))
        return (all, core)
    }

    mutating func ellipseWithParams(_ cx: Double, _ cy: Double, _ p: (inc: Double, rx: Double, ry: Double)) -> (ops: [Op], core: [Pt]) {
        let overlap = p.inc * offset(0.1, offset(0.4, 1))
        let e1 = ellipsePoints(p.inc, cx, cy, p.rx, p.ry, 1, overlap)
        var ops = curveOps(e1.all)
        let e2 = ellipsePoints(p.inc, cx, cy, p.rx, p.ry, 1.5, 0)
        ops += curveOps(e2.all)
        return (ops, e1.core)
    }

    mutating func ellipseOps(_ cx: Double, _ cy: Double, _ w: Double, _ h: Double) -> [Op] {
        let p = ellipseParams(w, h)
        return ellipseWithParams(cx, cy, p).ops
    }

    // MARK: fills
    mutating func solidFill(_ polys: [[Pt]]) -> OpSet {
        var ops: [Op] = []
        for poly in polys where poly.count > 2 {
            for (i, p) in poly.enumerated() {
                ops.append(Op(k: i == 0 ? .move : .line, d: [p.x + off(maxOffset), p.y + off(maxOffset)]))
            }
        }
        return OpSet(kind: .fillPath, ops: ops)
    }

    mutating func patternFill(_ polys: [[Pt]]) -> OpSet {
        var ops: [Op] = []
        var gap = hachureGap < 0 ? strokeWidth * 4 : hachureGap
        gap = max(gap, 0.1)
        let fillWeight = strokeWidth / 2
        switch fillStyle {
        case .solid, .hachure:
            for l in hachureLines(polys, angle: hachureAngle, gap: gap) { ops += doubleLine(l.0.x, l.0.y, l.1.x, l.1.y) }
        case .crossHatch:
            for ang in [hachureAngle, hachureAngle + 90] {
                for l in hachureLines(polys, angle: ang, gap: gap) { ops += doubleLine(l.0.x, l.0.y, l.1.x, l.1.y) }
            }
        case .zigZag:
            let a = Double.pi / 180 * hachureAngle
            let (dgx, dgy) = (gap * 0.5 * cos(a), gap * 0.5 * sin(a))
            for l in hachureLines(polys, angle: hachureAngle, gap: gap) where (l.1 - l.0).length > 0 {
                ops += doubleLine(l.0.x - dgx, l.0.y + dgy, l.1.x, l.1.y)
                ops += doubleLine(l.0.x + dgx, l.0.y - dgy, l.1.x, l.1.y)
            }
        case .zigZagLine:
            let zz = gap
            for l in hachureLines(polys, angle: hachureAngle, gap: gap + zz) {
                let count = Int((l.1 - l.0).length / (2 * zz))
                var (p1, p2) = (l.0, l.1)
                if p1.x > p2.x { swap(&p1, &p2) }
                let alpha = atan((p2.y - p1.y) / (p2.x - p1.x))
                let dz = (zz * zz * 2).squareRoot()
                for i in 0..<max(0, count) {
                    let ls = Double(i) * 2 * zz, le = Double(i + 1) * 2 * zz
                    let s = Pt(x: p1.x + ls * cos(alpha), y: p1.y + ls * sin(alpha))
                    let e = Pt(x: p1.x + le * cos(alpha), y: p1.y + le * sin(alpha))
                    let m = Pt(x: s.x + dz * cos(alpha + .pi / 4), y: s.y + dz * sin(alpha + .pi / 4))
                    ops += doubleLine(s.x, s.y, m.x, m.y)
                    ops += doubleLine(m.x, m.y, e.x, e.y)
                }
            }
        case .dots:
            let ro = gap / 4
            for l in hachureLines(polys, angle: 0, gap: gap) {
                let len = (l.1 - l.0).length
                let count = (len / gap).rounded(.up) - 1
                if count < 0 { continue }
                let offs = len - count * gap
                let x = (l.0.x + l.1.x) / 2 - gap / 4, minY = min(l.0.y, l.1.y)
                for i in 0..<Int(count) {
                    let y = minY + offs + Double(i) * gap
                    let cx = (x - ro) + rng.unit() * 2 * ro, cy = (y - ro) + rng.unit() * 2 * ro
                    ops += ellipseOps(cx, cy, fillWeight, fillWeight)
                }
            }
        case .dashed:
            let offs = gap, dgap = gap
            for l in hachureLines(polys, angle: hachureAngle, gap: gap) {
                let len = (l.1 - l.0).length
                let count = Int((len / (offs + dgap)).rounded(.down))
                let startOffset = (len + dgap - Double(count) * (offs + dgap)) / 2
                var (p1, p2) = (l.0, l.1)
                if p1.x > p2.x { swap(&p1, &p2) }
                let alpha = atan((p2.y - p1.y) / (p2.x - p1.x))
                for i in 0..<max(0, count) {
                    let ls = Double(i) * (offs + dgap), le = ls + offs
                    ops += doubleLine(p1.x + (ls + startOffset) * cos(alpha), p1.y + (ls + startOffset) * sin(alpha),
                                      p1.x + (le + startOffset) * cos(alpha), p1.y + (le + startOffset) * sin(alpha))
                }
            }
        }
        return OpSet(kind: .fillSketch, ops: ops)
    }

    /// Scanline hachure (roughr scan_line_hachure.rs): `angle`+90 degrees rotated scan, then rotated back.
    func hachureLines(_ polys: [[Pt]], angle: Double, gap: Double) -> [(Pt, Pt)] {
        let ang = angle + 90
        func rot(_ p: Pt, _ deg: Double) -> Pt {
            let r = deg * .pi / 180
            return Pt(x: p.x * cos(r) - p.y * sin(r), y: p.x * sin(r) + p.y * cos(r))
        }
        struct Edge { var ymin, ymax, x, islope: Double }
        var edges: [Edge] = []
        for poly in polys {
            var v = poly.map { rot($0, ang) }
            if let f = v.first, f != v.last { v.append(f) }
            guard v.count > 2 else { continue }
            for (p1, p2) in zip(v, v.dropFirst()) where p1.y != p2.y {
                let ymin = min(p1.y, p2.y)
                edges.append(Edge(ymin: ymin, ymax: max(p1.y, p2.y), x: ymin == p1.y ? p1.x : p2.x, islope: (p2.x - p1.x) / (p2.y - p1.y)))
            }
        }
        edges.sort { ($0.ymin, $0.x, $0.ymax) < ($1.ymin, $1.x, $1.ymax) }
        guard var y = edges.first?.ymin else { return [] }
        var lines: [(Pt, Pt)] = [], active: [Edge] = []
        while true {
            let ix = edges.firstIndex { $0.ymin > y } ?? edges.count
            active += edges[0..<ix]
            edges.removeSubrange(0..<ix)
            active.removeAll { $0.ymax <= y }
            active.sort { $0.x < $1.x }
            if active.count > 1 {
                for i in stride(from: 0, to: active.count - 1, by: 2) {
                    lines.append((rot(Pt(x: active[i].x, y: y), -ang), rot(Pt(x: active[i + 1].x, y: y), -ang)))
                }
            }
            y += gap
            for i in active.indices { active[i].x += gap * active[i].islope }
            if edges.isEmpty && active.isEmpty { break }
        }
        return lines
    }

    // MARK: drawables (generator.rs): fill sets first, then outline
    mutating func lineSet(_ a: Pt, _ b: Pt) -> [OpSet] {
        [OpSet(kind: .path, ops: doubleLine(a.x, a.y, b.x, b.y))]
    }

    mutating func polygonSets(_ pts: [Pt], close: Bool, filled: Bool, stroked: Bool) -> [OpSet] {
        let outline = linearPath(pts, close: close)
        var sets: [OpSet] = []
        if filled { sets.append(fillStyle == .solid ? solidFill([pts]) : patternFill([pts])) }
        if stroked { sets.append(outline) }
        return sets
    }

    mutating func rectangleSets(_ x: Double, _ y: Double, _ w: Double, _ h: Double, filled: Bool, stroked: Bool) -> [OpSet] {
        polygonSets([Pt(x: x, y: y), Pt(x: x + w, y: y), Pt(x: x + w, y: y + h), Pt(x: x, y: y + h)], close: true, filled: filled, stroked: stroked)
    }

    mutating func ellipseSets(_ w: Double, _ h: Double, filled: Bool, stroked: Bool) -> [OpSet] {
        let p = ellipseParams(w, h)
        let r = ellipseWithParams(0, 0, p)
        var sets: [OpSet] = []
        if filled {
            if fillStyle == .solid {
                sets.append(OpSet(kind: .fillPath, ops: ellipseWithParams(0, 0, p).ops))
            } else {
                sets.append(patternFill([r.core]))
            }
        }
        if stroked { sets.append(OpSet(kind: .path, ops: r.ops)) }
        return sets
    }

    mutating func curveSets(_ s: Pt, _ c1: Pt, _ c2: Pt, _ e: Pt, filled: Bool, stroked: Bool) -> [OpSet] {
        let outline = bezierTo(s, c1, c2, e)
        var sets: [OpSet] = []
        if filled {
            let poly = (0...16).map { cubPoint(s, c1, c2, e, Double($0) / 16) }
            sets.append(fillStyle == .solid ? solidFill([poly]) : patternFill([poly]))
        }
        if stroked { sets.append(outline) }
        return sets
    }
}

enum Rough {
    static func drawShape(_ shape: Shape, _ o: RoughOptions, in ctx: CGContext) {
        let stroked = o.strokeColor != nil
        let filled = (o.fillColor?.a ?? 0) > 0
        func draw(_ sets: [RoughGen.OpSet]) { render(sets, o, in: ctx) }
        var g = RoughGen(o)
        switch shape {
        case .line(let s, let e):
            draw(stroked ? g.lineSet(s, e) : [])
        case .arrow(let s, let tip):
            let (l, r) = Smooth.arrowTips(s, tip, o.strokeWidth)
            draw(stroked ? g.lineSet(s, tip) : [])
            var g2 = RoughGen(o)
            draw(stroked ? [g2.linearPath([l, tip, r], close: false)] : [])
        case .rect(let r):
            ctx.saveGState()
            ctx.concatenate(r.affine)
            let b = r.localRect
            draw(g.rectangleSets(b.minX, b.minY, b.width, b.height, filled: filled, stroked: stroked))
            ctx.restoreGState()
        case .ellipse(let radii, let aff):
            ctx.saveGState()
            ctx.concatenate(aff)
            draw(g.ellipseSets(radii.width * 2, radii.height * 2, filled: filled, stroked: stroked))
            ctx.restoreGState()
        case .quadBez(let s, let cp, let e):
            let c1 = s + (cp - s) * (2.0 / 3), c2 = e + (cp - e) * (2.0 / 3)
            draw(g.curveSets(s, c1, c2, e, filled: filled, stroked: stroked))
        case .cubBez(let s, let c1, let c2, let e):
            draw(g.curveSets(s, c1, c2, e, filled: filled, stroked: stroked))
        case .polyline(let s, let pts):
            draw(stroked ? [g.linearPath([s] + pts, close: false)] : [])
        case .polygon(let s, let pts):
            draw(g.polygonSets([s] + pts, close: true, filled: filled, stroked: stroked))
        }
    }

    static func render(_ sets: [RoughGen.OpSet], _ o: RoughOptions, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        for set in sets {
            let path = CGMutablePath()
            for op in set.ops {
                switch op.k {
                case .move: path.move(to: CGPoint(x: op.d[0], y: op.d[1]))
                case .line: path.addLine(to: CGPoint(x: op.d[0], y: op.d[1]))
                case .curve: path.addCurve(to: CGPoint(x: op.d[4], y: op.d[5]), control1: CGPoint(x: op.d[0], y: op.d[1]), control2: CGPoint(x: op.d[2], y: op.d[3]))
                }
            }
            ctx.addPath(path)
            switch set.kind {
            case .path:
                guard let c = o.strokeColor else { continue }
                ctx.setStrokeColor(c.cg); ctx.setLineWidth(o.strokeWidth); ctx.strokePath()
            case .fillSketch:
                guard let c = o.fillColor else { continue }
                ctx.setStrokeColor(c.cg); ctx.setLineWidth(o.strokeWidth / 2); ctx.strokePath()
            case .fillPath:
                guard let c = o.fillColor else { continue }
                ctx.setFillColor(c.cg); ctx.fillPath()
            }
        }
    }
}
