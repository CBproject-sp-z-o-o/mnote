// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore

/// SplitMix64: small seedable PRNG (exact Rnote/Pcg64 sequences are not reproduced).
struct Rng {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) * 0x1p-53 }
    mutating func uniform(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * unit() }
    mutating func normal(mean: Double, sd: Double) -> Double {
        let u1 = max(unit(), 1e-300), u2 = unit()
        return mean + sd * (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }
    mutating func exp1() -> Double { -log(1 - unit()) }
}

func seedAdvance(_ seed: UInt64) -> UInt64 { var r = Rng(seed: seed); return r.next() }

extension CGPoint {
    static func + (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x + b.x, y: a.y + b.y) }
    static func - (a: CGPoint, b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }
    static func * (a: CGPoint, k: Double) -> CGPoint { CGPoint(x: a.x * k, y: a.y * k) }
    var length: Double { hypot(x, y) }
    var unit: CGPoint { let l = length; return l > 0 ? self * (1 / l) : .zero }
    func lerp(_ o: CGPoint, _ t: Double) -> CGPoint { self + (o - self) * t }
}

extension RGBA {
    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var luma: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
}

extension CGAffineTransform {
    /// Scale factor of the transform (assumes similarity).
    var scaleFactor: Double { hypot(a, b) }
}

extension CGRect {
    func including(_ points: [CGPoint]) -> CGRect {
        points.reduce(self) { $0.union(CGRect(origin: $1, size: .zero)) }
    }
}

func boundingRect(_ points: [CGPoint]) -> CGRect {
    guard let f = points.first else { return .null }
    return CGRect(origin: f, size: .zero).including(points)
}

extension TransformedRect {
    var corners: [CGPoint] {
        let (hx, hy) = (halfExtents.width, halfExtents.height)
        return [(-hx, -hy), (hx, -hy), (hx, hy), (-hx, hy)].map { CGPoint(x: $0.0, y: $0.1).applying(affine) }
    }
    var localRect: CGRect { CGRect(x: -halfExtents.width, y: -halfExtents.height, width: 2 * halfExtents.width, height: 2 * halfExtents.height) }
}

/// Points of a quadratic bezier at t.
func quadPoint(_ p0: CGPoint, _ cp: CGPoint, _ p1: CGPoint, _ t: Double) -> CGPoint {
    let m = 1 - t
    return p0 * (m * m) + cp * (2 * m * t) + p1 * (t * t)
}

func cubPoint(_ p0: CGPoint, _ c1: CGPoint, _ c2: CGPoint, _ p1: CGPoint, _ t: Double) -> CGPoint {
    let m = 1 - t
    return p0 * (m * m * m) + c1 * (3 * m * m * t) + c2 * (3 * m * t * t) + p1 * (t * t * t)
}

func polylineLength(_ pts: [CGPoint]) -> Double {
    zip(pts, pts.dropFirst()).reduce(0) { $0 + ($1.1 - $1.0).length }
}
