// mnote — GPL-3.0-or-later. Tilt/rotation-aware nibs; the result is baked into Element.pressure.
import CoreGraphics
import Foundation
import MnoteCore

public enum Nib: String, Sendable, Hashable, CaseIterable { case none, calligraphy, pencil }

/// Pressure (0...1) to store for `sample`. `direction` is the stroke direction (zero = unknown),
/// `nibAngle` the fixed nib orientation in radians; barrel `rotation` (degrees) is added when non-zero.
public func modulatedPressure(nib: Nib, sample: InputSample, direction: CGVector, nibAngle: Double) -> Double {
    let p = min(max(sample.pressure ?? 0.5, 0), 1)
    switch nib {
    case .none:
        return p
    case .calligraphy:
        guard direction.dx != 0 || direction.dy != 0 else { return p }
        let nibDir = nibAngle + sample.rotation * .pi / 180
        // Stroke along the nib edge is thin, across it full width.
        let across = abs(sin(atan2(direction.dy, direction.dx) - nibDir))
        return p * (0.15 + 0.85 * across)
    case .pencil:
        let tilt = min(hypot(sample.tilt.x, sample.tilt.y), 1)
        // Exponent < 1 lifts light pressure: more tilt = broader, softer mark.
        let soft = pow(p, 1 / (1 + 1.5 * tilt))
        return min(max(soft + 0.25 * sample.tangentialPressure, 0), 1)
    }
}
