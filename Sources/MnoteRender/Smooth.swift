// mnote — GPL-3.0-or-later.
// Smooth style (rnote-compose/src/style/smooth): variable-width brush outlines and stroked shapes.
import CoreGraphics
import Foundation
import MnoteCore

extension SmoothOptions {
    /// Dash lengths scaled like Rnote's compute_piet_stroke_style.
    var dashPattern: [CGFloat] {
        let base: [Double]
        switch lineStyle {
        case .solid: return []
        case .dotted: base = [0, 0]
        case .dashedNarrow: base = [1, 0.618]
        case .dashedEquidistant: base = [1, 1]
        case .dashedWide: base = [1, 1.618]
        }
        let k = strokeWidth * M_E
        return base.enumerated().map { i, e in
            var v = e
            if lineCap == .straight || lineStyle != .dotted { v *= k }
            // A round cap adds a half disk on both ends of each dash, which the dash pattern does not count.
            if lineCap == .rounded && i % 2 == 1 { v += 2 * strokeWidth }
            return v
        }
    }
}

enum Smooth {
    /// Fills the variable-width outline of a brush stroke. `from` draws only `path.segments[from...]` (each segment's
    /// outline only depends on its predecessor's end, so appended segments can be drawn on top of earlier output);
    /// `opaque` ignores the stroke alpha (the caller applies it as layer opacity). Returns the drawn area (nil if nothing).
    @discardableResult
    static func drawBrush(_ path: PenPath, _ o: SmoothOptions, from: Int = 0, opaque: Bool = false, in ctx: CGContext) -> CGRect? {
        guard let color = o.strokeColor else { return nil }
        let full = CGMutablePath()
        var singlePos = true
        var prev = path.start
        let from = min(max(from, 0), path.segments.count)
        if from > 0, let i = path.segments[..<from].lastIndex(where: { $0.end.pos != path.start.pos }) { prev = path.segments[i].end }
        var area: CGRect?
        for seg in path.segments[from...] {
            if seg.end.pos == path.start.pos { continue }
            singlePos = false
            let (w0, w1) = (o.pressureCurve.apply(width: o.strokeWidth, pressure: prev.pressure),
                            o.pressureCurve.apply(width: o.strokeWidth, pressure: seg.end.pressure))
            let pts: [CGPoint]
            switch seg {
            case .lineTo(let end):
                pts = [prev.pos, end.pos]
            case .quadBezTo(let cp, let end):
                let len = polylineLength((0...16).map { quadPoint(prev.pos, cp, end.pos, Double($0) / 16) })
                let n = max(2, subsegments(len))
                pts = (0...n).map { quadPoint(prev.pos, cp, end.pos, Double($0) / Double(n)) }
            case .cubBezTo(let c1, let c2, let end):
                let len = polylineLength((0...16).map { cubPoint(prev.pos, c1, c2, end.pos, Double($0) / 16) })
                let n = max(2, subsegments(len))
                pts = (0...n).map { cubPoint(prev.pos, c1, c2, end.pos, Double($0) / Double(n)) }
            }
            addVariableWidth(zip(pts, pts.dropFirst()).map { ($0, $1) }, w0, w1, to: full)
            let b = boundingRect(pts).insetBy(dx: -max(w0, w1) - 2, dy: -max(w0, w1) - 2)
            area = area.map { $0.union(b) } ?? b
            prev = seg.end
        }
        ctx.setFillColor(opaque ? color.cg.copy(alpha: 1) ?? color.cg : color.cg)
        ctx.addPath(full)
        ctx.fillPath(using: .winding)
        if singlePos && from == 0 {
            let r = o.pressureCurve.apply(width: o.strokeWidth, pressure: path.start.pressure) * 0.5
            ctx.addEllipse(in: CGRect(x: path.start.pos.x - r, y: path.start.pos.y - r, width: 2 * r, height: 2 * r))
            ctx.fillPath()
            return CGRect(x: path.start.pos.x - r, y: path.start.pos.y - r, width: 2 * r, height: 2 * r).insetBy(dx: -2, dy: -2)
        }
        return area
    }

    /// Rnote's penpath::no_subsegments_for_segment_len.
    static func subsegments(_ len: Double) -> Int {
        len < 75 ? max(1, Int((len / 15).rounded(.up))) : 5
    }

    private static func addVariableWidth(_ all: [(CGPoint, CGPoint)], _ w0: Double, _ w1: Double, to path: CGMutablePath) {
        let lines = all.filter { ($0.1 - $0.0).length > 0 }
        let n = Double(lines.count)
        guard n > 0 else { return }
        var pos: [CGPoint] = [], neg: [CGPoint] = []
        for (i, l) in lines.enumerated() {
            let ws = w0 + (w1 - w0) * (Double(i) / n), we = w0 + (w1 - w0) * (Double(i + 1) / n)
            let d = l.1 - l.0
            let orth = CGPoint(x: -d.unit.y, y: d.unit.x) // unit direction rotated by +90 degrees
            pos += [l.0 + orth * (ws * 0.5), l.1 + orth * (we * 0.5)]
            neg += [l.0 - orth * (ws * 0.5), l.1 - orth * (we * 0.5)]
        }
        let sd = (lines.first!.1 - lines.first!.0).unit, ed = (lines.last!.1 - lines.last!.0).unit
        if w0 > 0 && pos[0] != neg[0] {
            path.move(to: neg[0])
            path.addCurve(to: pos[0], control1: neg[0] - sd * (w0 * 2 / 3), control2: pos[0] - sd * (w0 * 2 / 3))
        } else {
            path.move(to: pos[0])
        }
        for p in pos { path.addLine(to: p) }
        if w1 > 0 && pos.last! != neg.last! {
            path.addCurve(to: neg.last!, control1: pos.last! + ed * (w1 * 2 / 3), control2: neg.last! + ed * (w1 * 2 / 3))
        } else {
            path.addLine(to: neg.last!)
        }
        for p in neg.reversed() { path.addLine(to: p) }
        path.closeSubpath()
    }

    // MARK: Shapes

    static func drawShape(_ shape: Shape, _ o: SmoothOptions, in ctx: CGContext) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineWidth(o.strokeWidth)
        ctx.setLineDash(phase: 0, lengths: o.dashPattern)
        ctx.setLineCap(o.lineCap == .rounded ? .round : .butt)
        var closedFill = true
        let path = CGMutablePath()
        switch shape {
        case .line(let s, let e):
            path.move(to: s); path.addLine(to: e); closedFill = false
        case .arrow(let s, let tip):
            let (l, r) = arrowTips(s, tip, o.strokeWidth)
            path.move(to: s); path.addLine(to: tip)
            path.move(to: l); path.addLine(to: tip); path.addLine(to: r)
            closedFill = false
        case .rect(let r):
            path.addRect(r.localRect, transform: r.affine)
        case .ellipse(let radii, let aff):
            path.addEllipse(in: CGRect(x: -radii.width, y: -radii.height, width: 2 * radii.width, height: 2 * radii.height), transform: aff)
        case .quadBez(let s, let cp, let e):
            path.move(to: s); path.addQuadCurve(to: e, control: cp)
        case .cubBez(let s, let c1, let c2, let e):
            path.move(to: s); path.addCurve(to: e, control1: c1, control2: c2)
        case .polyline(let s, let pts), .polygon(let s, let pts):
            guard let c = o.strokeColor else { return }
            if pts.allSatisfy({ $0 == s }) { // degenerate: Rnote draws a disc of radius stroke_width
                ctx.setFillColor(c.cg)
                ctx.fillEllipse(in: CGRect(x: s.x - o.strokeWidth, y: s.y - o.strokeWidth, width: 2 * o.strokeWidth, height: 2 * o.strokeWidth))
                return
            }
            path.move(to: s)
            for p in pts { path.addLine(to: p) }
            if case .polygon = shape { path.closeSubpath() } else { closedFill = false }
            ctx.setLineCap(.butt); ctx.setLineJoin(.bevel)
        }
        if closedFill, let f = o.fillColor {
            ctx.setFillColor(f.cg)
            ctx.addPath(path)
            ctx.fillPath()
        }
        if let c = o.strokeColor {
            ctx.setStrokeColor(c.cg)
            ctx.addPath(path)
            ctx.strokePath()
        }
    }

    /// lline/rline of rnote-compose shapes/arrow.rs.
    static func arrowTips(_ start: CGPoint, _ tip: CGPoint, _ strokeWidth: Double?) -> (CGPoint, CGPoint) {
        let d = (tip - start).length == 0 ? CGPoint(x: 1, y: 0) : (tip - start).unit
        let len = 10 * (1 + 0.18 * (strokeWidth ?? 0))
        let a = 13.0 / 16.0 * Double.pi
        func rot(_ v: CGPoint, _ t: Double) -> CGPoint { CGPoint(x: v.x * cos(t) - v.y * sin(t), y: v.x * sin(t) + v.y * cos(t)) }
        return (rot(d * len, a) + tip, rot(d * len, -a) + tip)
    }
}
