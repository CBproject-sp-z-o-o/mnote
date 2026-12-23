public import MnoteEngine

/// An immutable snapshot of what to draw. All pointers of `view` live as long as the object.
public nonisolated protocol CanvasFrame: AnyObject, Sendable {
    var view: MnoteFrameView { get }
}

/// Where the canvas gets frames from and sends input to. `EngineDocument` in the app.
public nonisolated protocol CanvasSource: AnyObject, Sendable {
    /// Returns how many samples were taken, oldest first, and the number of the command.
    func canvasPush(_ samples: UnsafeBufferPointer<MnotePenSample>) -> (accepted: Int, sequence: UInt64)
    /// Returns the camera sequence number, 0 if not taken.
    func canvasSetCamera(_ camera: MnoteCamera) -> UInt64
    func canvasTick(targetTime: Double)
    func canvasFrame(after sequence: UInt64) -> (any CanvasFrame)?
}

nonisolated extension Frame: CanvasFrame {}

nonisolated extension EngineDocument: CanvasSource {
    public func canvasPush(_ samples: UnsafeBufferPointer<MnotePenSample>) -> (accepted: Int, sequence: UInt64) {
        let sequence = push(samples)
        return (sequence == 0 ? 0 : samples.count, sequence)
    }

    public func canvasSetCamera(_ camera: MnoteCamera) -> UInt64 { setCamera(camera) }

    public func canvasTick(targetTime: Double) { tick(targetTime: targetTime) }

    public func canvasFrame(after sequence: UInt64) -> (any CanvasFrame)? { frame(after: sequence) }
}
