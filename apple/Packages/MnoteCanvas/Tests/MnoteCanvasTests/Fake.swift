import MnoteCanvas
import MnoteEngine
import Synchronization

/// A frame built in Swift.
nonisolated final class FakeFrame: CanvasFrame, @unchecked Sendable {
    let view: MnoteFrameView
    func withView<R>(_ body: (MnoteFrameView) throws -> R) rethrows -> R { try withExtendedLifetime(self) { try body(view) } }

    init(_ view: MnoteFrameView) { self.view = view }
}

/// Takes input in pieces and records it.
nonisolated final class FakeSource: CanvasSource, Sendable {
    struct State {
        var samples: [MnotePenSample] = []
        var cameras: [MnoteCamera] = []
        /// How many samples the next pushes take, then everything.
        var acceptance: [Int] = []
        var sequence: UInt64 = 0
        var frame: FakeFrame?
        /// How long after its own time each sample arrived.
        var lags: [Double] = []
    }
    let state = Mutex(State())

    func canvasPush(_ samples: UnsafeBufferPointer<MnotePenSample>) -> (accepted: Int, sequence: UInt64) {
        state.withLock { s in
            let n = s.acceptance.isEmpty ? samples.count : min(s.acceptance.removeFirst(), samples.count)
            s.samples += samples.prefix(n)
            s.lags += samples.prefix(n).map { CanvasClock.now() - $0.time_s }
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

    func canvasTick(targetTime: Double) {}

    func canvasFrame(after sequence: UInt64) -> (any CanvasFrame)? {
        state.withLock { s in s.frame.flatMap { $0.view.seq > sequence ? $0 : nil } }
    }
}
