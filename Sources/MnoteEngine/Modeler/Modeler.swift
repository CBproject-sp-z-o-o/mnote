// mnote — GPL-3.0-or-later.
// Port of Google's ink-stroke-modeler (Apache-2.0) as implemented by ink-stroke-modeler-rs 0.1.0
// (Apache-2.0 OR MIT, https://github.com/flxzt/ink-stroke-modeler-rs): wobble smoother,
// spring-mass position modeler, linear resampling, stylus-state (pressure) interpolation and
// end-of-stroke prediction. The Kalman predictor is not part of the Rust crate and is not ported.
import CoreGraphics
import Foundation

public struct ModelerParams: Sendable, Hashable {
    public var wobbleSmootherTimeout = 0.04
    public var wobbleSmootherSpeedFloor = 1.31
    public var wobbleSmootherSpeedCeiling = 1.44
    public var positionModelerSpringMassConstant = 11.0 / 32400.0
    public var positionModelerDragConstant = 72.0
    public var samplingMinOutputRate = 180.0
    public var samplingEndOfStrokeStoppingDistance = 0.001
    public var samplingEndOfStrokeMaxIterations = 20
    public var samplingMaxOutputsPerCall = 20
    public var stylusStateModelerMaxInputSamples = 10
    public init() {}
    public static let suggested = ModelerParams()
    /// Rnote's overrides (penpathmodeledbuilder.rs).
    public static let rnote: ModelerParams = {
        var p = ModelerParams()
        p.samplingMinOutputRate = 120
        p.samplingEndOfStrokeStoppingDistance = 0.01
        p.samplingEndOfStrokeMaxIterations = 20
        p.samplingMaxOutputsPerCall = 200
        p.stylusStateModelerMaxInputSamples = 20
        return p
    }()
}

public enum ModelerError: Error, Sendable { case duplicate, negativeTimeDelta, tooFarApart, order }

public struct Modeler: Sendable {
    public struct Input: Sendable, Hashable {
        public enum Kind: Sendable, Hashable { case down, move, up }
        public var kind: Kind
        public var pos: CGPoint
        public var time: Double
        public var pressure: Double
        public init(kind: Kind, pos: CGPoint, time: Double, pressure: Double) {
            self.kind = kind; self.pos = pos; self.time = time; self.pressure = pressure
        }
    }
    public struct Result: Sendable, Hashable {
        public var pos: CGPoint
        public var velocity: SIMD2<Double>
        public var acceleration: SIMD2<Double>
        public var time: Double
        public var pressure: Double
    }

    typealias V = SIMD2<Double>
    private struct Wobble { var pos: V; var weighted: V; var distance: Double; var duration: Double; var time: Double }
    private struct State { var pos: V; var vel: V = .zero; var acc: V = .zero; var time: Double }

    public private(set) var params: ModelerParams
    private var wobble: [Wobble] = []
    private var wobbleWeightedSum = V.zero, wobbleDurationSum = 0.0, wobbleDistanceSum = 0.0
    private var state: State?
    private var lastEvent: Input?
    private var lastCorrected = V.zero
    private var samples: [Input] = []

    public init(params: ModelerParams = .rnote) { self.params = params }

    public mutating func reset(params: ModelerParams? = nil) {
        if let params { self.params = params }
        wobble = []; wobbleWeightedSum = .zero; wobbleDurationSum = 0; wobbleDistanceSum = 0
        state = nil; lastEvent = nil; samples = []
    }

    public var isActive: Bool { lastEvent != nil }

    public mutating func update(_ input: Input) throws -> [Result] {
        let pos = V(input.pos.x, input.pos.y)
        switch input.kind {
        case .down:
            if lastEvent != nil { throw ModelerError.order }
            _ = smooth(pos, input.time)
            state = State(pos: pos, time: input.time)
            lastEvent = input; lastCorrected = pos
            samples = [input]
            return [Result(pos: input.pos, velocity: .zero, acceleration: .zero, time: input.time, pressure: input.pressure)]
        case .move, .up:
            guard let last = lastEvent else { throw ModelerError.order }
            if input.time - last.time < 0 { throw ModelerError.negativeTimeDelta }
            if input == last { throw ModelerError.duplicate }
            appendSample(input)
            let n = Int(((input.time - last.time) * params.samplingMinOutputRate).rounded(.up))
            if n > params.samplingMaxOutputsPerCall { throw ModelerError.tooFarApart }
            let end = smooth(pos, input.time)
            var out = along(from: lastCorrected, last.time, to: end, input.time, n)
            if input.kind == .move {
                lastEvent = input; lastCorrected = end
                return out
            }
            out += endOfStroke(anchor: pos)
            if out.isEmpty, let s = state {
                out.append(Result(pos: CGPoint(x: s.pos.x, y: s.pos.y), velocity: s.vel, acceleration: s.acc,
                                  time: s.time + 1 / params.samplingMinOutputRate, pressure: pressure(at: s.pos)))
            }
            lastEvent = nil
            return out
        }
    }

    /// Catch-up path from the current model state to the last raw input; does not alter the model.
    public func predict() -> [Result] {
        guard let last = lastEvent else { return [] }
        return endOfStroke(anchor: V(last.pos.x, last.pos.y))
    }

    // MARK: Wobble smoother
    private mutating func smooth(_ pos: V, _ time: Double) -> V {
        guard let back = wobble.last else {
            wobble.append(Wobble(pos: pos, weighted: .zero, distance: 0, duration: 0, time: time))
            return pos
        }
        let duration = time - back.time
        let weighted = pos * duration
        let distance = dist(pos, back.pos)
        wobble.append(Wobble(pos: pos, weighted: weighted, distance: distance, duration: duration, time: time))
        wobbleWeightedSum += weighted; wobbleDistanceSum += distance; wobbleDurationSum += duration
        var drop = 0
        while wobble[drop].time < time - params.wobbleSmootherTimeout {
            wobbleWeightedSum -= wobble[drop].weighted
            wobbleDistanceSum -= wobble[drop].distance
            wobbleDurationSum -= wobble[drop].duration
            drop += 1
        }
        wobble.removeFirst(drop)
        guard wobbleDurationSum >= 1e-12 else { return pos }
        let avg = wobbleWeightedSum / wobbleDurationSum
        let t = normalize01(params.wobbleSmootherSpeedFloor, params.wobbleSmootherSpeedCeiling, wobbleDistanceSum / wobbleDurationSum)
        return avg + (pos - avg) * t
    }

    private func normalize01(_ a: Double, _ b: Double, _ v: Double) -> Double {
        a == b ? (v > a ? 1 : 0) : min(max((v - a) / (b - a), 0), 1)
    }

    // MARK: Position modeler (spring-mass)
    private func step(_ s: inout State, anchor: V, time: Double) {
        let dt = time - s.time
        s.acc = (anchor - s.pos) / params.positionModelerSpringMassConstant - params.positionModelerDragConstant * s.vel
        s.vel += dt * s.acc
        s.pos += dt * s.vel
        s.time = time
    }

    private mutating func along(from a: V, _ t0: Double, to b: V, _ t1: Double, _ n: Int) -> [Result] {
        guard n > 0, var s = state else { return [] }
        var out: [Result] = []
        for i in 1...n {
            let f = Double(i) / Double(n)
            step(&s, anchor: a + f * (b - a), time: t0 + f * (t1 - t0))
            out.append(result(s))
        }
        state = s
        return out
    }

    private func endOfStroke(anchor: V) -> [Result] {
        guard var s = state else { return [] }
        let stop = params.samplingEndOfStrokeStoppingDistance
        var dt = 1 / params.samplingMinOutputRate
        var out: [Result] = []
        for _ in 0..<params.samplingEndOfStrokeMaxIterations {
            let prev = s
            step(&s, anchor: anchor, time: prev.time + dt)
            if dist(prev.pos, s.pos) < stop { return out }
            if nearestOnSegment(prev.pos, s.pos, anchor) < 1 {
                dt *= 0.5; s = prev; continue
            }
            out.append(result(s))
            if dist(s.pos, anchor) < stop { return out }
        }
        return out
    }

    private func dist(_ a: V, _ b: V) -> Double { ((a - b) * (a - b)).sum().squareRoot() }

    private func nearestOnSegment(_ s: V, _ e: V, _ p: V) -> Double {
        if s == e { return 0 }
        let d = e - s
        return min(max(((p - s) * d).sum() / (d * d).sum(), 0), 1)
    }

    // MARK: Stylus state (pressure)
    private mutating func appendSample(_ i: Input) {
        samples.append(i)
        if samples.count > max(params.stylusStateModelerMaxInputSamples, 1) { samples.removeFirst() }
    }

    private func pressure(at p: V) -> Double {
        switch samples.count {
        case 0: return 1
        case 1: return samples[0].pressure
        default:
            var best = Double.infinity, r = 0.0, p0 = 1.0, p1 = 1.0
            for i in 0..<samples.count - 1 {
                let a = V(samples[i].pos.x, samples[i].pos.y), b = V(samples[i + 1].pos.x, samples[i + 1].pos.y)
                let rc = nearestOnSegment(a, b, p)
                let d = dist(p, a + rc * (b - a))
                if d < best { best = d; r = rc; p0 = samples[i].pressure; p1 = samples[i + 1].pressure }
            }
            return p0 + (p1 - p0) * r
        }
    }

    private func result(_ s: State) -> Result {
        Result(pos: CGPoint(x: s.pos.x, y: s.pos.y), velocity: s.vel, acceleration: s.acc, time: s.time, pressure: pressure(at: s.pos))
    }
}
