import MnoteEngine
import Testing

@testable import MnoteCanvas

private func sample(_ phase: MnotePenPhase, _ t: Double) -> MnotePenSample {
    MnotePenSample(time: t, x: t, y: 0, phase: phase)
}

private func phases(_ samples: [MnotePenSample]) -> [MnotePenPhase] { samples.compactMap { MnotePenPhase(rawValue: $0.phase) } }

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
        queue.append([sample(MnotePenPhase_Down, 1), sample(MnotePenPhase_Move, 2), sample(MnotePenPhase_Move, 3)])
        let first = queue.flush(push)
        #expect(!first)
        queue.append([sample(MnotePenPhase_Up, 4), sample(MnotePenPhase_Down, 5)])
        limits = [2, 1]
        let second = queue.flush(push)
        #expect(second)
        #expect(taken.map(\.time_s) == [1, 2, 3, 4, 5])
        #expect(phases(taken) == [MnotePenPhase_Down, MnotePenPhase_Move, MnotePenPhase_Move, MnotePenPhase_Up, MnotePenPhase_Down])
    }

    @Test func largePushesAreSplit() {
        var queue = PenQueue()
        queue.append([sample(MnotePenPhase_Down, 0)] + (1...9000).map { sample(MnotePenPhase_Move, Double($0)) } + [sample(MnotePenPhase_Up, 9001)])
        var sizes: [Int] = []
        var last: MnotePenSample?
        queue.flush {
            sizes.append($0.count)
            last = $0.last
            return $0.count
        }
        #expect(sizes == [4096, 4096, 810])
        #expect(last?.phase == MnotePenPhase_Up.rawValue)
    }

    @Test func aDeadDocumentDoesNotLoseDownAndUp() {
        var queue = PenQueue()
        queue.append([sample(MnotePenPhase_Down, 0)] + (1...20000).map { sample(MnotePenPhase_Move, Double($0)) } + [sample(MnotePenPhase_Up, 20001)])
        queue.flush { _ in 0 }
        #expect(phases(queue.pending) == [MnotePenPhase_Down, MnotePenPhase_Up])
    }

    @Test func streamIsKeptWellFormed() {
        var queue = PenQueue()
        queue.append([
            sample(MnotePenPhase_Up, 0), sample(MnotePenPhase_Move, 1), sample(MnotePenPhase_Cancel, 2), sample(MnotePenPhase_Down, 3), sample(MnotePenPhase_Hover, 4),
            sample(MnotePenPhase_Down, 5), sample(MnotePenPhase_Up, 6),
        ])
        // Orphans dropped, moves without a down are hovering, cancel ends a hover, a lost release ends with Up.
        #expect(phases(queue.pending) == [MnotePenPhase_Hover, MnotePenPhase_Cancel, MnotePenPhase_Down, MnotePenPhase_Up, MnotePenPhase_Down, MnotePenPhase_Up])
    }

    @Test func endOnlyWhileDown() {
        var queue = PenQueue()
        queue.end(time: 1)
        #expect(queue.pending.isEmpty)
        queue.append([sample(MnotePenPhase_Down, 1)])
        queue.end(time: 2)
        queue.end(time: 3)
        #expect(phases(queue.pending) == [MnotePenPhase_Down, MnotePenPhase_Up])
        #expect(!queue.isDown)
    }

    @Test func badValuesDoNotPoisonTheBatch() {
        var queue = PenQueue()
        var bad = sample(MnotePenPhase_Move, 2)
        bad.x = .nan
        var noPressure = sample(MnotePenPhase_Move, 3)
        noPressure.pressure = .infinity
        queue.append([sample(MnotePenPhase_Down, 1), bad, noPressure])
        #expect(queue.pending.map(\.time_s) == [1, 3])
        #expect(queue.pending[1].pressure == 0.5)
    }

    @Test func recordingRoundTrips() throws {
        let controller = try CanvasController(source: FakeSource())
        controller.startRecording()
        let now = CanvasClock.now()
        controller.input([sample(MnotePenPhase_Down, now), sample(MnotePenPhase_Up, now + 0.01)])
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
        #expect(got.filter { $0.phase == MnotePenPhase_Down.rawValue }.count == 2)
        #expect(got.filter { $0.phase == MnotePenPhase_Up.rawValue }.count == 2)
    }
}

@Suite struct HoverCancelTests {
    /// A hover preview is ended by Up: a cancel would drop the selection.
    @Test func endingAHoverSendsUp() {
        var queue = PenQueue()
        queue.append([MnotePenSample(time: 1, x: 0, y: 0, phase: MnotePenPhase_Hover)])
        queue.end(time: 2)
        queue.end(time: 3)
        #expect(queue.pending.map(\.phase) == [MnotePenPhase_Hover.rawValue, MnotePenPhase_Up.rawValue])
        #expect(!queue.isDown)
    }
}

@Suite struct ReplayTests {
    /// Samples arrive one by one at their own time, as events do, not in batches. On a clock of the
    /// test, so the load of the machine does not decide.
    @Test func replayKeepsEventTimes() async throws {
        let source = FakeSource()
        let controller = try CanvasController(source: source)
        let recording = PenRecording.synthetic(strokes: 2)
        var now = 100.0
        var delivered: [Double] = []
        await EventReplayer.replay(recording, into: controller, now: { now }) { seconds in
            now += seconds
        } delivering: { _ in delivered.append(now) }
        let state = source.state.withLock { $0 }
        #expect(state.calls == Array(repeating: 1, count: 240))
        #expect(state.samples.map(\.time_s) == recording.samples.map { 100 + $0.t })
        #expect(delivered.count == 240)
        #expect(zip(delivered, state.samples).allSatisfy { abs($0 - $1.time_s) < 1e-9 })
    }
}

@Suite struct SelectionDragTests {
    private func sample(_ phase: MnotePenPhase, _ x: Double) -> MnotePenSample {
        MnotePenSample(time: CanvasClock.now(), x: x, y: 20, phase: phase, tool: MnoteTool_Mouse)
    }

    /// While a selection (a highlight group) is dragged, an engine which has not caught up only gets the
    /// newest position. Strokes get every sample, also one begun beside a selection which the frame on
    /// screen still shows.
    @Test(arguments: [(true, 40.0, true), (true, 300.0, false), (false, 40.0, false)])
    func movesAreCoalescedOnlyWhenDownLandsOnTheSelection(selected: Bool, x: Double, coalesced: Bool) throws {
        let source = FakeSource()
        let controller = try CanvasController(source: source)
        controller.resize([400, 300], scale: 2)
        // The outline of the selection, from 10 to 100.
        let outline = StrokeFrame(
            [.init(points: [[10, 10], [100, 10], [100, 100], [10, 100], [10, 10]])], groups: selected ? 1 : 0)
        source.state.withLock { $0.frame = outline.frame }
        defer { withExtendedLifetime(outline) {} }
        _ = controller.render(into: { nil }, targetTime: 0)

        controller.input([sample(MnotePenPhase_Down, x)])
        for d in 1...3 { controller.input([sample(MnotePenPhase_Move, x + Double(d))]) }
        let all = [x, x + 1, x + 2, x + 3]
        #expect(source.state.withLock { $0.samples.map(\.x) } == (coalesced ? [x] : all))
        _ = controller.render(into: { nil }, targetTime: 0)
        #expect(source.state.withLock { $0.samples.map(\.x) } == (coalesced ? [x, x + 3] : all))
        controller.input([sample(MnotePenPhase_Up, x + 4)])
        #expect(source.state.withLock { $0.samples.map(\.phase).last } == MnotePenPhase_Up.rawValue)
    }
}

@Suite struct DiscardTests {
    private func sample(_ phase: MnotePenPhase, _ x: Double, _ time: Double) -> MnotePenSample {
        MnotePenSample(time: time, x: x, y: 0, phase: phase, tool: MnoteTool_Touch)
    }

    /// A finger which barely moved gives way to a gesture, a long stroke is ink. A resting palm goes
    /// when the Pencil arrives, however long it lay there.
    @Test(arguments: [
        (10.0, 0.1, FingerInterruption.secondFinger, true), (10, 0.1, .systemGesture, true),
        (10, 2, .secondFinger, false), (60, 0.1, .secondFinger, false), (60, 0.1, .systemGesture, false),
        (10, 5, .pencil, true), (60, 5, .pencil, false),
    ])
    func strayRule(travel: Double, age: Double, interruption: FingerInterruption, stray: Bool) {
        var queue = PenQueue()
        queue.append([sample(MnotePenPhase_Down, 0, 1), sample(MnotePenPhase_Move, travel, 1.05)])
        #expect(queue.isStray(interruption, time: 1 + age) == stray)
    }

    @Test func aStrokeTheEngineHasNotSeenIsJustForgotten() {
        var queue = PenQueue()
        queue.append([sample(MnotePenPhase_Down, 0, 1), sample(MnotePenPhase_Up, 0, 2)])
        queue.append([sample(MnotePenPhase_Down, 0, 3), sample(MnotePenPhase_Move, 1, 4)])
        var asked = false
        #expect(queue.discard { asked = true; return true })
        #expect(!asked)
        #expect(queue.pending.map(\.time_s) == [1, 2])
        #expect(!queue.isDown)
    }

    private func controller(_ source: FakeSource) throws -> CanvasController {
        let controller = try CanvasController(source: source)
        controller.input([sample(MnotePenPhase_Down, 0, CanvasClock.now())])
        controller.input([sample(MnotePenPhase_Move, 5, CanvasClock.now())])
        return controller
    }

    @Test func aStrayStrokeIsDiscardedWithoutUp() throws {
        let source = FakeSource()
        source.state.withLock { $0.canDiscard = true }
        let controller = try controller(source)
        controller.giveUpFingerStroke(.secondFinger)
        let state = source.state.withLock { $0 }
        #expect(state.samples.map(\.phase) == [MnotePenPhase_Down.rawValue, MnotePenPhase_Move.rawValue])
        #expect(state.discards == 1)
        #expect(!controller.isPenDown)
    }

    /// The engine of today: the ink stays, to be undone by hand.
    @Test func aSourceWhichCannotDiscardGetsUp() throws {
        let source = FakeSource()
        let controller = try controller(source)
        controller.giveUpFingerStroke(.secondFinger)
        #expect(source.state.withLock { $0.samples.map(\.phase).last } == MnotePenPhase_Up.rawValue)
        #expect(!controller.isPenDown)
    }
}
