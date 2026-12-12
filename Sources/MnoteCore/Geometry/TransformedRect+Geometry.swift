// mnote — GPL-3.0-or-later.
import CoreGraphics

extension TransformedRect {
    /// Corners top-left, top-right, bottom-right, bottom-left after `affine`.
    public var corners: [CGPoint] {
        CGRect(x: -halfExtents.width, y: -halfExtents.height, width: 2 * halfExtents.width, height: 2 * halfExtents.height)
            .cornerPoints.map { $0.applying(affine) }
    }
    public var bounds: CGRect { .bounding(of: corners)! }
    public var center: CGPoint { CGPoint.zero.applying(affine) }

    /// Point-in-rect in the rect's own (possibly rotated/sheared) frame.
    public func contains(_ p: CGPoint) -> Bool {
        guard affine.a * affine.d - affine.b * affine.c != 0 else { return false }
        let l = p.applying(affine.inverted())
        return abs(l.x) <= halfExtents.width && abs(l.y) <= halfExtents.height
    }

    public var outlinePath: CGPath {
        let path = CGMutablePath()
        path.addLines(between: corners)
        path.closeSubpath()
        return path
    }

    /// Maps the rect through `t` (applied after `affine`, like Rnote's `append_*`).
    public mutating func transform(by t: CGAffineTransform) { affine = affine.concatenating(t) }
}
