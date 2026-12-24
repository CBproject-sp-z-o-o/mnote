import MnoteEngine
import Testing

@testable import MnoteCanvas

private func sample(_ phase: PenPhase, _ t: Double) -> MnotePenSample {
    MnotePenSample(time: t, x: t, y: 0, phase: phase)
}

private func phases(_ samples: [MnotePenSample]) -> [PenPhase] { samples.compactMap { PenPhase(rawValue: $0.phase) } }

@Suite struct InputTests {
    @Test func partialAcceptanceKeepsOrderAndReleases() {
        var queue = PenQueue()
        var taken: [MnotePenSample] = []
        var limits = [1, 0]
        func push(_ batch: UnsafeBufferPointer<MnotePenSample>) -> Int {
            let n = limits.isEmpty ? batch.count : min(limits.removeFirst(), batch.count)
            taken += batch.prefix(n)
            return n
        }
        queue.append([sample(.down, 1), sample(.move, 2), sample(.move, 3)])
        let first = queue.flush(push)
        #expect(!first)
        queue.append([sample(.up, 4), sample(.down, 5)])
        limits = [2, 1]
        let second = queue.flush(push)
        #expect(second)
        #expect(taken.map(\.time_s) == [1, 2, 3, 4, 5])
        #expect(phases(taken) == [.down, .move, .move, .up, .down])
    }

    @Test func largePushesAreSplit() {
        var queue = PenQueue()
        queue.append([sample(.down, 0)] + (1...9000).map { sample(.move, Double($0)) } + [sample(.up, 9001)])
        var sizes: [Int] = []
        var last: MnotePenSample?
        queue.flush {
            sizes.append($0.count)
            last = $0.last
            return $0.count
        }
        #expect(sizes == [4096, 4096, 810])
        #expect(last?.phase == PenPhase.up.rawValue)
    }

    @Test func aDeadDocumentDoesNotLoseDownAndUp() {
        var queue = PenQueue()
        queue.append([sample(.down, 0)] + (1...20000).map { sample(.move, Double($0)) } + [sample(.up, 20001)])
        queue.flush { _ in 0 }
        #expect(phases(queue.pending) == [.down, .up])
    }

    @Test func streamIsKeptWellFormed() {
        var queue = PenQueue()
        queue.append([
            sample(.up, 0), sample(.move, 1), sample(.cancel, 2), sample(.down, 3), sample(.hover, 4),
            sample(.down, 5), sample(.up, 6),
        ])
        // Orphans dropped, moves without a down are hovering, cancel ends a hover, a lost release cancels.
        #expect(phases(queue.pending) == [.hover, .cancel, .down, .cancel, .down, .up])
    }

    @Test func cancelOnlyWhileDown() {
        var queue = PenQueue()
        queue.cancel(time: 1)
        #expect(queue.pending.isEmpty)
        queue.append([sample(.down, 1)])
        queue.cancel(time: 2)
        queue.cancel(time: 3)
        #expect(phases(queue.pending) == [.down, .cancel])
        #expect(!queue.isDown)
    }

    @Test func badValuesDoNotPoisonTheBatch() {
        var queue = PenQueue()
        var bad = sample(.move, 2)
        bad.x = .nan
        var noPressure = sample(.move, 3)
        noPressure.pressure = .infinity
        queue.append([sample(.down, 1), bad, noPressure])
        #expect(queue.pending.map(\.time_s) == [1, 3])
        #expect(queue.pending[1].pressure == 0.5)
    }

    @Test func recordingRoundTrips() throws {
        let controller = try CanvasController(source: FakeSource())
        controller.startRecording()
        let now = CanvasClock.now()
        controller.input([sample(.down, now), sample(.up, now + 0.01)])
        let recording = controller.stopRecording()
        let replayed = recording.samples(startingAt: 100)
        #expect(replayed.map(\.phase) == [0, 2])
        #expect(abs(replayed[1].time_s - replayed[0].time_s - 0.01) < 1e-6)
    }

    @Test func replayerUsesTheSameEntryPoint() async throws {
        let source = FakeSource()
        source.state.withLock { $0.acceptance = [3, 0, 1] }
        let controller = try CanvasController(source: source)
        let recording = PenRecording.synthetic(strokes: 2, samplesPerStroke: 20, rate: 2000)
        await EventReplayer.replay(recording, into: controller)
        // What was refused goes out with the next flush.
        _ = controller.render(into: { nil }, targetTime: 0)
        let got = source.state.withLock { $0.samples }
        #expect(got.count == 40)
        #expect(got.map(\.time_s) == got.map(\.time_s).sorted())
        #expect(got.filter { $0.phase == PenPhase.down.rawValue }.count == 2)
        #expect(got.filter { $0.phase == PenPhase.up.rawValue }.count == 2)
    }
}

@Suite struct HoverCancelTests {
    /// Item 8: a hover preview is ended by cancel.
    @Test func cancelPassesWhileHovering() {
        var queue = PenQueue()
        queue.append([MnotePenSample(time: 1, x: 0, y: 0, phase: .hover)])
        queue.cancel(time: 2)
        queue.cancel(time: 3)
        #expect(queue.pending.map(\.phase) == [PenPhase.hover.rawValue, PenPhase.cancel.rawValue])
        #expect(!queue.isDown)
    }
}

@Suite struct ReplayTests {
    /// Samples arrive one by one at their own time, as events do, not in batches.
    @Test func replayKeepsEventTimes() async throws {
        let source = FakeSource()
        let controller = try CanvasController(source: source)
        await EventReplayer.replay(.synthetic(strokes: 2), into: controller)
        let lags = source.state.withLock { $0.lags }.sorted()
        #expect(lags.count == 240)
        #expect(lags[lags.count / 2] < 0.003, "median lag \(lags[lags.count / 2])")
    }
}
