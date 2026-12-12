// mnote — GPL-3.0-or-later.
// Port of rnote-compose constraints.rs.
import CoreGraphics
import Foundation
import MnoteCore

/// Shaper aspect-ratio constraints. `enabled` is the persistent switch; Ctrl inverts it per event (see `ShapeBuilder.handle`).
public struct Constraints: Sendable, Hashable {
    public enum Ratio: String, Sendable, Hashable, CaseIterable {
        case horizontal, vertical
        case oneToOne = "one_to_one", threeToTwo = "three_to_two", golden

        public static let goldenRatio = 1.618

        /// Snaps a drag vector onto this ratio (keeps the dominant axis).
        public func constrain(_ v: CGPoint) -> CGPoint {
            func follow(_ k: Double) -> CGPoint {
                abs(v.x) > abs(v.y)
                    ? CGPoint(x: v.x, y: abs(v.x / k) * sign(v.y))
                    : CGPoint(x: abs(v.y / k) * sign(v.x), y: v.y)
            }
            switch self {
            case .horizontal: return CGPoint(x: v.x, y: 0)
            case .vertical: return CGPoint(x: 0, y: v.y)
            case .oneToOne: return follow(1)
            case .threeToTwo: return follow(1.5)
            case .golden: return follow(Self.goldenRatio)
            }
        }

        // Rust f64::signum: +-1, never 0.
        private func sign(_ x: Double) -> Double { x.sign == .minus ? -1 : 1 }
    }

    public var enabled: Bool
    public var ratios: Set<Ratio>
    public init(enabled: Bool = false, ratios: Set<Ratio> = []) { self.enabled = enabled; self.ratios = ratios }

    /// Rnote's shaper default: 1:1, horizontal and vertical.
    public static let shaperDefault = Constraints(enabled: false, ratios: [.oneToOne, .horizontal, .vertical])

    /// Snaps `v` (a drag vector) to the nearest allowed ratio; unchanged when disabled or no ratios.
    public func constrain(_ v: CGPoint) -> CGPoint {
        guard enabled else { return v }
        var best: (d: Double, p: CGPoint)?
        for r in Ratio.allCases where ratios.contains(r) {
            let p = r.constrain(v)
            let d = Geo.distance(p, v)
            if best == nil || d <= best!.d { best = (d, p) }
        }
        return best?.p ?? v
    }
}
