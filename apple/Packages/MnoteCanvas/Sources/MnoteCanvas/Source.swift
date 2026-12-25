public import MnoteEngine

/// An immutable snapshot of what to draw.
public nonisolated protocol CanvasFrame: AnyObject, Sendable {
    /// The pointers of the view are valid only inside `body`.
    func withView<R>(_ body: (MnoteFrameView) throws -> R) rethrows -> R
}

/// Where the canvas gets frames from and sends input to. `EngineDocument` in the app.
public nonisolated protocol CanvasSource: AnyObject, Sendable {
    /// Returns how many samples were taken, oldest first, and the number of the command.
    func canvasPush(_ samples: UnsafeBufferPointer<MnotePenSample>) -> (accepted: Int, sequence: UInt64)
    /// Returns the camera sequence number, 0 if not taken.
    func canvasSetCamera(_ camera: MnoteCamera) -> UInt64
    /// Take back the stroke in progress as if it had never begun: nothing is committed, no undo step,
    /// and the selection, a shape built over several strokes and text editing are as before its start.
    /// Returns the number of the command, nil if the source cannot do that.
    func canvasDiscard() -> UInt64?
    func canvasTick(targetTime: Double)
    func canvasFrame(after sequence: UInt64) -> (any CanvasFrame)?
    /// Called once, before the first frame.
    func canvasPrepare()
}

extension CanvasSource {
    public nonisolated func canvasPrepare() {}
    public nonisolated func canvasDiscard() -> UInt64? { nil }
}

nonisolated extension Frame: CanvasFrame {}

nonisolated extension EngineDocument: CanvasSource {
    public func canvasPush(_ samples: UnsafeBufferPointer<MnotePenSample>) -> (accepted: Int, sequence: UInt64) {
        let sequence = push(samples)
        return (sequence == 0 ? 0 : samples.count, sequence)
    }

    public func canvasSetCamera(_ camera: MnoteCamera) -> UInt64 { setCamera(camera) }

    public func canvasDiscard() -> UInt64? {
        let sequence = discardCurrentInput()
        return sequence == 0 ? nil : sequence
    }

    public func canvasTick(targetTime: Double) { tick(targetTime: targetTime) }

    /// The highlight of a selection comes as a group, built once and then only moved.
    public func canvasPrepare() { _ = handle.setOverlayGroups(enabled: true) }

    public func canvasFrame(after sequence: UInt64) -> (any CanvasFrame)? { frame(after: sequence) }
}
