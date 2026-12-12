// mnote — GPL-3.0-or-later.
// Textured style (rnote-compose/src/style/textured): seeded dot scatter along each segment.
import CoreGraphics
import Foundation
import MnoteCore

enum Textured {
    static func drawBrush(_ path: PenPath, _ o: TexturedOptions, in ctx: CGContext) {
        guard let color = o.strokeColor else { return }
        let full = CGMutablePath()
        var seed = o.seed ?? 0 // unseeded strokes get a fixed seed so redraws are stable
        var prev = path.start
        for seg in path.segments {
            defer { seed = seedAdvance(seed) }
            if seg.end.pos == path.start.pos { continue }
            let w = o.pressureCurve.apply(width: o.strokeWidth, pressure: (prev.pressure + seg.end.pressure) * 0.5)
            addDots(from: prev.pos, to: seg.end.pos, width: w, o, seed: seed, to: full)
            prev = seg.end
        }
        ctx.setFillColor(color.cg)
        ctx.addPath(full)
        ctx.fillPath(using: .winding)
    }

    static func drawLine(_ a: CGPoint, _ b: CGPoint, _ o: TexturedOptions, in ctx: CGContext) {
        guard let color = o.strokeColor else { return }
        let p = CGMutablePath()
        addDots(from: a, to: b, width: o.strokeWidth, o, seed: o.seed ?? 0, to: p)
        ctx.setFillColor(color.cg)
        ctx.addPath(p)
        ctx.fillPath(using: .winding)
    }

    private static func addDots(from a: CGPoint, to b: CGPoint, width: Double, _ o: TexturedOptions, seed: UInt64, to path: CGMutablePath) {
        let vec = b - a, len = vec.length
        guard len > 0, width > 0 else { return }
        var rng = Rng(seed: seed)
        let (hx, hy) = (len * 0.5, width * 0.5)
        let radii = CGPoint(x: 1.2, y: 0.3) * (1 + width * 0.1)
        let angle = atan2(vec.y, vec.x)
        let center = a + vec * 0.5
        let n = Int((4 * hx * hy * 0.1 * o.density).rounded())
        for _ in 0..<max(0, n) {
            let x = rng.uniform(-hx, hx)
            let y = sampleY(o.distribution, &rng, -hy, hy)
            let rot = angle + rng.uniform(-.pi / 8, .pi / 8)
            let rx = rng.uniform(radii.x * 0.8, radii.x * 1.25), ry = rng.uniform(radii.y * 0.8, radii.y * 1.25)
            let pos = CGPoint(x: x, y: y).applying(CGAffineTransform(rotationAngle: angle)) + center
            let t = CGAffineTransform(translationX: pos.x, y: pos.y).rotated(by: rot)
            path.addEllipse(in: CGRect(x: -rx, y: -ry, width: 2 * rx, height: 2 * ry), transform: t)
        }
    }

    /// textureddotsdistribution.rs: sample symmetric to the range centre, uniform fallback if out of range.
    private static func sampleY(_ d: TexturedDistribution, _ rng: inout Rng, _ lo: Double, _ hi: Double) -> Double {
        let s: Double
        switch d {
        case .uniform: s = rng.uniform(lo, hi)
        case .normal: s = rng.normal(mean: (lo + hi) / 2, sd: (hi - lo) / 6)
        case .exponential:
            let sign = rng.unit() < 0.5 ? 1.0 : -1.0
            s = (lo + hi) / 2 + sign * (hi - lo) / 4 * rng.exp1()
        case .reverseExponential:
            let positive = rng.unit() < 0.5
            s = (positive ? lo : hi) + (positive ? 1 : -1) * (hi - lo) / 4 * rng.exp1()
        }
        return s >= lo && s < hi ? s : rng.uniform(lo, hi)
    }
}
