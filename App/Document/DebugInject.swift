// mnote — GPL-3.0-or-later. Debug hook: MNOTE_INJECT_STROKES=1 draws a few strokes through the engine after opening.
import Foundation
import MnoteCore
import MnoteEngine

enum DebugInject {
    @MainActor
    static func runIfRequested(_ engine: Engine) async {
        guard ProcessInfo.processInfo.environment["MNOTE_INJECT_STROKES"] == "1" else { return }
        try? await Task.sleep(for: .seconds(1))
        let c = engine.camera
        let origin = CGPoint(x: c.offset.x / c.zoom + 80, y: c.offset.y / c.zoom + 80)
        var t = ProcessInfo.processInfo.systemUptime
        for row in 0..<3 {
            for i in 0...60 {
                let x = origin.x + Double(i) * 6, y = origin.y + Double(row) * 70 + sin(Double(i) / 6 + Double(row)) * 25
                let phase: InputSample.Phase = i == 0 ? .down : i == 60 ? .up : .move
                let pressure = 0.2 + 0.7 * sin(Double(i) / 60 * .pi)
                t += 0.008
                engine.handle(InputSample(phase: phase, pos: CGPoint(x: x, y: y), pressure: pressure, time: t, device: .pen))
            }
        }
    }
}
