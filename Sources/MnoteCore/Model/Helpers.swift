// mnote — GPL-3.0-or-later.
import Foundation

extension PressureCurve {
    /// Stroke width for a pressure (Rnote rnote-compose/src/style/mod.rs).
    public func apply(width: Double, pressure: Double) -> Double {
        switch self {
        case .const: width
        case .linear: width * pressure
        case .sqrt: width * pressure.squareRoot()
        case .cbrt: width * Foundation.cbrt(pressure)
        case .pow2: width * pressure * pressure
        case .pow3: width * pressure * pressure * pressure
        }
    }
}
