import MnoteCanvas
import MnoteEngine
import Synchronization

/// A frame built in Swift.
nonisolated final class FakeFrame: CanvasFrame, @unchecked Sendable {
    let view: MnoteFrameView
    func withView<R>(_ body: (MnoteFrameView) throws -> R) rethrows -> R { try withExtendedLifetime(self) { try body(view) } }

    /// Who holds the memory the view points into.
    var owner: AnyObject?
    init(_ view: MnoteFrameView, keeping owner: AnyObject? = nil) {
        self.view = view
        self.owner = owner
    }
}

/// Takes input in pieces and records it.
nonisolated final class FakeSource: CanvasSource, Sendable {
    struct State {
        var samples: [MnotePenSample] = []
        /// How many samples each push took.
        var calls: [Int] = []
        var canDiscard = false
        var discards = 0
        var cameras: [MnoteCamera] = []
        /// How many samples the next pushes take, then everything.
        var acceptance: [Int] = []
        var sequence: UInt64 = 0
        var frame: FakeFrame?
    }
    let state = Mutex(State())

    func canvasPush(_ samples: UnsafeBufferPointer<MnotePenSample>) -> (accepted: Int, sequence: UInt64) {
        state.withLock { s in
            let n = s.acceptance.isEmpty ? samples.count : min(s.acceptance.removeFirst(), samples.count)
            s.samples += samples.prefix(n)
            s.calls.append(n)
            if n > 0 { s.sequence += 1 }
            return (n, s.sequence)
        }
    }

    func canvasSetCamera(_ camera: MnoteCamera) -> UInt64 {
        state.withLock {
            $0.cameras.append(camera)
            return UInt64($0.cameras.count)
        }
    }

    func canvasDiscard() -> UInt64? {
        state.withLock { s in
            guard s.canDiscard else { return nil }
            s.discards += 1
            s.sequence += 1
            return s.sequence
        }
    }

    func canvasTick(targetTime: Double) {}

    func canvasFrame(after sequence: UInt64) -> (any CanvasFrame)? {
        state.withLock { s in s.frame.flatMap { $0.view.seq > sequence ? $0 : nil } }
    }
}
