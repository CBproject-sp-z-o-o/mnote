// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import Testing
@testable import MnoteEngine

/// Straight line at constant speed, 120 Hz input, pressure ramp.
private func runStraight() throws -> [Modeler.Result] {
    var m = Modeler(params: .rnote)
    var out = try m.update(.init(kind: .down, pos: .zero, time: 0, pressure: 0.2))
    for i in 1...30 {
        let t = Double(i) / 120
        out += try m.update(.init(kind: .move, pos: CGPoint(x: 600 * t, y: 300 * t), time: t, pressure: 0.2 + 0.02 * Double(i)))
    }
    out += try m.update(.init(kind: .up, pos: CGPoint(x: 155, y: 77.5), time: 31.0 / 120, pressure: 0.9))
    return out
}

@Test func modelerStraightLineStaysOnLineAndEndsAtLastInput() throws {
    let out = try runStraight()
    for r in out { #expect(abs(r.pos.y - r.pos.x / 2) < 0.3) }
    let last = out.last!.pos
    #expect(abs(last.x - 155) < 0.1 && abs(last.y - 77.5) < 0.1)
    for (a, b) in zip(out, out.dropFirst()) { #expect(b.time > a.time) }
    for r in out { #expect((0...1).contains(r.pressure)) }
}

@Test func modelerLagsBehindInputWhileMoving() throws {
    let out = try runStraight()
    let mid = out[20]
    #expect(mid.pos.x < 600 * mid.time) // spring-mass trails the anchor
}

// Reference values from ink-stroke-modeler-rs position_modeler tests (suggested params, 180 Hz).
@Test func modelerFirstStepMatchesRustReference() throws {
    var m = Modeler(params: .suggested)
    _ = try m.update(.init(kind: .down, pos: .zero, time: 0, pressure: 1))
    let r = try m.update(.init(kind: .move, pos: CGPoint(x: 1, y: 0), time: 1.0 / 180, pressure: 1))
    #expect(abs(r[0].pos.x - 0.0909) < 0.005)
    #expect(abs(r[0].velocity.x - 16.3636) < 0.01)
}

private func arc() throws -> [Modeler.Result] {
    var m = Modeler(params: .rnote)
    func p(_ a: Double) -> CGPoint { CGPoint(x: 100 + 60 * sin(a), y: 100 + 60 * (1 - cos(a))) }
    var out = try m.update(.init(kind: .down, pos: p(0), time: 0, pressure: 0.5))
    for i in 1...20 {
        let t = Double(i) * 0.01
        out += try m.update(.init(kind: .move, pos: p(t * 8), time: t, pressure: 0.3 + 0.02 * Double(i)))
    }
    out += try m.update(.init(kind: .up, pos: p(1.7), time: 0.21, pressure: 0.7))
    return out
}

// Snapshot of the Rnote-parameter output for a fixed arc (regression guard against porting drift).
@Test func modelerRegressionSnapshot() throws {
    let out = try arc()
    #expect(out.count == snapshotCount)
    for (i, x, y, pr) in snapshot {
        #expect(abs(out[i].pos.x - x) < 1e-3 && abs(out[i].pos.y - y) < 1e-3 && abs(out[i].pressure - pr) < 1e-3, "index \(i): \(out[i])")
    }
}

@Test func modelerErrorsAndPredict() throws {
    var m = Modeler()
    #expect(throws: ModelerError.self) { try m.update(.init(kind: .move, pos: .zero, time: 0, pressure: 1)) }
    _ = try m.update(.init(kind: .down, pos: .zero, time: 0, pressure: 1))
    #expect(throws: ModelerError.self) { try m.update(.init(kind: .down, pos: .zero, time: 0, pressure: 1)) }
    _ = try m.update(.init(kind: .move, pos: CGPoint(x: 10, y: 0), time: 0.01, pressure: 1))
    #expect(throws: ModelerError.self) { try m.update(.init(kind: .move, pos: CGPoint(x: 10, y: 0), time: 0.01, pressure: 1)) }
    #expect(throws: ModelerError.self) { try m.update(.init(kind: .move, pos: CGPoint(x: 11, y: 0), time: 0.0, pressure: 1)) }
    #expect(throws: ModelerError.self) { try m.update(.init(kind: .move, pos: CGPoint(x: 11, y: 0), time: 5, pressure: 1)) }
    let p = m.predict()
    #expect(!p.isEmpty)
    #expect(p.last!.pos.x > 0)
}

private let snapshotCount = 50
private let snapshot: [(Int, Double, Double, Double)] = [
    (0, 100.0, 100.0, 0.5),
    (4, 102.49650407631601, 100.15030846749218, 0.40620556984512446),
    (8, 109.45885545682216, 101.07271444589783, 0.33973808811409445),
    (16, 127.58691273580152, 106.99574674306807, 0.41993057253391514),
    (24, 143.123110909017, 118.42101037127047, 0.5009207661647747),
    (32, 154.0049282975533, 134.09669705287962, 0.5809062167792496),
    (40, 159.4044977195743, 152.3982221214525, 0.6608968949288596),
    (49, 159.56611079155297, 167.72597034347515, 0.7),
]
