import Foundation
import QuartzCore
public import MnoteEngine

/// Keeps the pen stream well formed and in order until the engine has taken all of it.
public nonisolated struct PenQueue {
    /// The most samples `mnote_pen_push` takes at once.
    public static let batchLimit = 4096

    public private(set) var pending: [MnotePenSample] = []
    public private(set) var isDown = false
    private var last: MnotePenSample?
    /// Where and when the stroke in progress began, and how far it got from there.
    private var began: MnotePenSample?
    private var travel = 0.0

    public init() {}

    public mutating func append(_ samples: some Sequence<MnotePenSample>) {
        for var sample in samples {
            // One bad value would make the engine reject the whole batch.
            guard sample.time_s.isFinite, sample.x.isFinite, sample.y.isFinite else { continue }
            if !sample.pressure.isFinite { sample.pressure = 0.5 }
            switch MnotePenPhase(rawValue: sample.phase) {
            case MnotePenPhase_Down:
                // A lost release must not merge two strokes.
                if isDown, let last { pending.append(last.with(phase: MnotePenPhase_Up)) }
                isDown = true
                began = sample
                travel = 0
            case MnotePenPhase_Move:
                if !isDown { sample.phase = MnotePenPhase_Hover.rawValue }
            case MnotePenPhase_Up:
                // Also ends a hover preview.
                if !isDown && !isHovering { continue }
                isDown = false
            case MnotePenPhase_Cancel:
                // Ends a stroke, or a hover preview.
                if !isDown && !isHovering { continue }
                isDown = false
            default:
                // Hovering while down cannot happen.
                if isDown { continue }
            }
            if isDown, let began { travel = max(travel, hypot(sample.x - began.x, sample.y - began.y)) }
            pending.append(sample)
            last = sample
        }
    }

    private var isHovering: Bool { last?.phase == MnotePenPhase_Hover.rawValue }

    /// End a stroke in progress where it is, keeping it, or the hover preview.
    public mutating func end(time: Double) {
        guard isDown || isHovering, var sample = last else { return }
        sample.time_s = time
        append([sample.with(phase: MnotePenPhase_Up)])
    }

    /// Drop the stroke in progress as if it had never begun. `takeBack` is asked to do that when the
    /// engine already has its start. Returns false if there is no stroke, or `takeBack` could not.
    @discardableResult
    public mutating func discard(takeBack: () -> Bool) -> Bool {
        guard isDown else { return false }
        if let start = pending.lastIndex(where: { $0.phase == MnotePenPhase_Down.rawValue }) {
            pending.removeSubrange(start...)
        } else {
            guard takeBack() else { return false }
            pending.removeAll()
        }
        isDown = false
        last = nil
        return true
    }

    /// A finger which barely moved was probably not meant to draw: it is the start of a two finger
    /// gesture, of a system gesture, or a palm. A palm stays however long, so the age does not count
    /// when the Pencil arrives.
    public func isStray(_ interruption: FingerInterruption, time: Double) -> Bool {
        guard isDown, let began, travel < 50 else { return false }
        return interruption == .pencil || time - began.time_s < 0.5
    }

    /// Keep only the newest of the moves at the end.
    public mutating func coalesceMoves() {
        while pending.count > 1, pending[pending.count - 1].phase == MnotePenPhase_Move.rawValue,
            pending[pending.count - 2].phase == MnotePenPhase_Move.rawValue
        {
            pending.remove(at: pending.count - 2)
        }
    }

    /// Hand over as much as `push` takes. It returns how many samples it accepted, oldest first.
    /// Returns whether everything was taken.
    @discardableResult
    public mutating func flush(_ push: (UnsafeBufferPointer<MnotePenSample>) -> Int) -> Bool {
        var done = 0
        pending.withUnsafeBufferPointer { all in
            while done < all.count {
                let rest = UnsafeBufferPointer(rebasing: all[done..<min(all.count, done + Self.batchLimit)])
                let taken = push(rest)
                if taken <= 0 { break }
                done += min(taken, rest.count)
            }
        }
        pending.removeFirst(done)
        // A document which takes nothing must not grow the queue without bound.
        if pending.count > 4 * Self.batchLimit {
            pending.removeAll {
                $0.phase == MnotePenPhase_Move.rawValue || $0.phase == MnotePenPhase_Hover.rawValue
            }
        }
        return pending.isEmpty
    }
}


/// Why a finger stroke is given up.
public nonisolated enum FingerInterruption: Sendable {
    case secondFinger, pencil, systemGesture
}

nonisolated extension MnotePenSample {
    public init(
        time: Double, x: Double, y: Double, pressure: Double = 0.5, tiltX: Double = 0, tiltY: Double = 0,
        phase: MnotePenPhase, tool: MnoteTool = MnoteTool_Pen, modifiers: UInt8 = 0
    ) {
        self.init(
            time_s: time, x: x, y: y, pressure: pressure, tilt_x: tiltX, tilt_y: tiltY,
            phase: phase.rawValue, tool: tool.rawValue, modifiers: modifiers)
    }

    func with(phase: MnotePenPhase) -> MnotePenSample {
        var sample = self
        sample.phase = phase.rawValue
        return sample
    }
}

/// A recorded pen stream, times relative to its start.
public nonisolated struct PenRecording: Codable, Sendable {
    public struct Sample: Codable, Sendable {
        public var t, x, y, p, tx, ty: Double
        public var phase, tool, modifiers: UInt8
    }

    public var samples: [Sample] = []

    public init() {}

    public mutating func record(_ batch: some Sequence<MnotePenSample>, start: Double) {
        samples += batch.map {
            Sample(
                t: $0.time_s - start, x: $0.x, y: $0.y, p: $0.pressure, tx: $0.tilt_x, ty: $0.tilt_y,
                phase: $0.phase, tool: $0.tool, modifiers: $0.modifiers)
        }
    }

    public func samples(startingAt start: Double) -> [MnotePenSample] {
        samples.map {
            MnotePenSample(
                time_s: start + $0.t, x: $0.x, y: $0.y, pressure: $0.p, tilt_x: $0.tx, tilt_y: $0.ty,
                phase: $0.phase, tool: $0.tool, modifiers: $0.modifiers)
        }
    }

    /// Wavy lines of handwriting size, `rate` samples per second, for tests and benchmarks.
    public static func synthetic(
        strokes: Int, samplesPerStroke: Int = 120, origin: SIMD2<Double> = [80, 120], rate: Double = 240
    ) -> PenRecording {
        var recording = PenRecording()
        var t = 0.0
        for stroke in 0..<strokes {
            let y = origin.y + Double(stroke % 14) * 42
            let x = origin.x + Double(stroke / 14) * 260
            for i in 0..<samplesPerStroke {
                let u = Double(i) / Double(samplesPerStroke - 1)
                let phase =
                    i == 0 ? MnotePenPhase_Down : i == samplesPerStroke - 1 ? MnotePenPhase_Up : MnotePenPhase_Move
                recording.samples.append(
                    Sample(
                        t: t, x: x + u * 220, y: y + sin(u * 28) * 14, p: 0.2 + 0.7 * sin(u * .pi),
                        tx: 0, ty: 0, phase: phase.rawValue, tool: MnoteTool_Pen.rawValue,
                        modifiers: 0))
                t += 1 / rate
            }
            t += 0.05
        }
        return recording
    }
}

/// Replays a recording through the same entry point as real events, at its original pace.
public enum EventReplayer {
    /// Each sample is delivered at its own time, as an event would be. Tests bring their own clock.
    public static func replay(
        _ recording: PenRecording, into controller: CanvasController,
        now: () -> Double = { CanvasClock.now() },
        sleep: (Double) async -> Void = { try? await Task.sleep(for: .seconds($0), tolerance: .zero) },
        delivering: ([MnotePenSample]) -> Void = { _ in }
    ) async {
        let samples = recording.samples(startingAt: now())
        var i = 0
        while i < samples.count, !Task.isCancelled {
            let wait = samples[i].time_s - now()
            if wait > 0 { await sleep(wait) }
            var batch: [MnotePenSample] = []
            let due = now()
            while i < samples.count, samples[i].time_s <= due {
                batch.append(samples[i])
                i += 1
            }
            if !batch.isEmpty {
                delivering(batch)
                controller.input(batch)
            }
        }
    }
}

/// The clock of event timestamps: seconds of uptime without sleep.
public nonisolated enum CanvasClock {
    public static func now() -> Double {
        CACurrentMediaTime()
    }
}
