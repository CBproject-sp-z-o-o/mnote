public import Foundation
public import Metal
public import MnoteEngine
import simd

#if os(iOS)
    import UIKit
#endif

/// The view a controller draws into.
protocol CanvasHost: AnyObject {
    /// Call `render` for the next display frame.
    func setNeedsRender()
}

/// The state of one canvas: camera, input and renderer. The app keeps it and passes it to `CanvasView`.
///
/// The app must call `frameReady()` when the document reports `.frameReady`.
public final class CanvasController {
    public let source: any CanvasSource
    public let renderer: CanvasRenderer

    public private(set) var camera = CanvasCamera()
    public private(set) var statistics = CanvasStatistics()

    // MARK: options

    /// Fingers draw, two of them pan and zoom. Off: only the pencil draws, one finger pans.
    public var drawWithTouch = false { didSet { onOptionsChange?() } }
    public var blocksPinchZoom = false
    public var showsScrollIndicators: Bool {
        get { renderer.showsScrollIndicators }
        set {
            renderer.showsScrollIndicators = newValue
            requestRender()
        }
    }
    public var showsDebugOverlay = false { didSet { onOptionsChange?() } }

    // MARK: callbacks

    /// Barrel and mouse buttons. Forward to `handle.shortcut(key:)`.
    public var onShortcut: ((ShortcutKey) -> Void)?
    public var onPencilDoubleTap: (() -> Void)?
    /// Called when a squeeze ends, with its location if the pencil hovers.
    public var onPencilSqueeze: ((CGPoint?) -> Void)?
    public var onCameraChange: ((CanvasCamera) -> Void)?

    var onOptionsChange: (() -> Void)?
    weak var host: (any CanvasHost)?

    // MARK: state

    #if os(macOS)
        private var memoryPressure: (any DispatchSourceMemoryPressure)?
    #else
        private var memoryWarning: (any NSObjectProtocol)?
    #endif
    private var sync = CameraSync()
    private var limits: ScrollLimits?
    private var pageFormat = SIMD2<Double>(0, 0)
    private var queue = PenQueue()
    private var frameSequence: UInt64 = 0
    private var appliedCommand: UInt64 = 0
    /// Around the selection highlight of the last frame, in document coordinates.
    private(set) var selectionBounds: CGRect?
    /// The stroke in progress began on the selection, so the pen moves it.
    private var downOnSelection = false
    private var isDraggingSelection: Bool { downOnSelection && queue.isDown }
    private var animating = false
    /// Points per second.
    private var inertia: SIMD2<Double>?
    private var lastRender: Double?
    private var recording: (PenRecording, start: Double)?
    /// Command number and sample time of input not yet seen in a frame.
    private var unshown: [(sequence: UInt64, time: Double)] = []
    private var lastPushed: UInt64 = 0
    /// Set while a gesture drives the camera, the engine's offset is not taken over then.
    var isGesturing = false

    public init(source: any CanvasSource, textureBudget: Int = CanvasRenderer.defaultBudget) throws {
        self.source = source
        source.canvasPrepare()
        renderer = try CanvasRenderer(textureBudget: textureBudget)
        renderer.onCommandFailure = { [weak self] in self?.requestRender() }
        watchMemory()
    }

    private func watchMemory() {
        #if os(macOS)
            let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.renderer.trim() } }
            source.activate()
            memoryPressure = source
        #else
            memoryWarning = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
            ) { [weak self] _ in MainActor.assumeIsolated { self?.renderer.trim() } }
        #endif
    }

    isolated deinit {
        #if os(macOS)
            memoryPressure?.cancel()
        #else
            if let memoryWarning { NotificationCenter.default.removeObserver(memoryWarning) }
        #endif
    }

    /// A frame has been loaded and the camera is valid.
    public var isReady: Bool { limits != nil }

    public func frameReady() { requestRender() }

    func requestRender() { host?.setNeedsRender() }

    // MARK: input

    /// The one entry point of pen input: views and the replayer use it. Surface points.
    public func input(_ samples: [MnotePenSample]) {
        guard !samples.isEmpty else { return }
        let state = signposter.beginInterval("input")
        defer { signposter.endInterval("input", state) }
        if recording != nil { recording!.0.record(samples, start: recording!.start) }
        if samples.contains(where: { $0.phase == MnotePenPhase_Down.rawValue }) { inertia = nil }
        if let down = samples.last(where: { $0.phase == MnotePenPhase_Down.rawValue }) {
            takeFrame()
            let at = camera.documentPoint([down.x, down.y])
            downOnSelection = selectionBounds?.contains(CGPoint(x: at.x, y: at.y)) == true
        }
        queue.append(samples)
        // Moving thousands of strokes takes the engine longer than the time between two samples, and
        // only the newest position counts: send it when the last one was applied, or with the frame.
        if isDraggingSelection && lastPushed > appliedCommand {
            queue.coalesceMoves()
        } else {
            flushInput()
        }
        requestRender()
    }

    private func flushInput() {
        var newest: MnotePenSample?
        queue.flush { batch in
            let result = source.canvasPush(batch)
            if result.accepted > 0 {
                lastPushed = result.sequence
                newest = batch[min(result.accepted, batch.count) - 1]
            }
            return result.accepted
        }
        // Hovering is not timed.
        if let newest, newest.phase <= MnotePenPhase_Up.rawValue {
            unshown.append((lastPushed, newest.time_s))
            if unshown.count > 64 { unshown.removeFirst() }
        }
    }

    public var isPenDown: Bool { queue.isDown }

    /// End what the pen is doing and keep it: the stroke as far as it got, or the hover preview.
    /// For every interruption, such as losing the window or the view going away.
    public func endInput() {
        queue.end(time: CanvasClock.now())
        flushInput()
        requestRender()
    }

    /// End the hover preview, not a stroke.
    func endHover() {
        if !queue.isDown { endInput() }
    }

    /// A finger stroke is given up: discarded if it was barely begun, see `PenQueue.isStray`, else
    /// ended and kept. Also kept when the source cannot discard.
    func giveUpFingerStroke(_ interruption: FingerInterruption) {
        if queue.isStray(interruption, time: CanvasClock.now()) {
            // Waiting samples of an earlier stroke stay ahead of the discard.
            flushInput()
            let discarded = queue.discard {
                guard let sequence = source.canvasDiscard() else { return false }
                lastPushed = sequence
                return true
            }
            if discarded {
                requestRender()
                return
            }
        }
        endInput()
    }

    public func startRecording() { recording = (PenRecording(), CanvasClock.now()) }

    public func stopRecording() -> PenRecording {
        defer { recording = nil }
        return recording?.0 ?? PenRecording()
    }

    // MARK: camera

    func resize(_ size: SIMD2<Double>, scale: Double) {
        guard size.x > 0, size.y > 0, size != camera.size || scale != camera.scale else { return }
        camera.size = size
        camera.scale = scale
        if isReady { cameraChanged() } else { requestRender() }
    }

    private func cameraChanged() {
        let sequence = source.canvasSetCamera(camera.ffi)
        if sequence != 0 { sync.lastSet = sequence }
        onCameraChange?(camera)
        requestRender()
    }

    private func move(_ change: (inout CanvasCamera) -> Void) {
        guard let limits else { return }
        var next = camera
        change(&next)
        limits.clamp(&next)
        guard next != camera else { return }
        camera = next
        cameraChanged()
    }

    /// Move the view by surface points: positive values show what is further right and down.
    public func scroll(by delta: SIMD2<Double>) {
        move { $0.offset += delta }
    }

    public func setZoom(_ zoom: Double, anchor: CGPoint? = nil) {
        let anchor = anchor.map { SIMD2(Double($0.x), Double($0.y)) } ?? camera.size / 2
        move { $0.zoom(to: zoom, anchor: anchor) }
    }

    public func zoomIn() { setZoom(camera.zoom * 1.25) }
    public func zoomOut() { setZoom(camera.zoom / 1.25) }
    public func resetZoom() { setZoom(1) }

    public func fitWidth() { fit(wholePage: false) }
    public func fitPage() { fit(wholePage: true) }

    /// The page under the middle of the view, with 16 points around it.
    private func fit(wholePage: Bool) {
        guard pageFormat.x > 0, pageFormat.y > 0 else { return }
        let center = camera.documentPoint(camera.size / 2)
        let page = (center / pageFormat).rounded(.down) * pageFormat
        let available = camera.size - 32
        move {
            var zoom = available.x / pageFormat.x
            if wholePage { zoom = min(zoom, available.y / pageFormat.y) }
            $0.zoom = zoom.clamped(to: CanvasCamera.zoomRange)
            $0.offset.x = page.x * $0.zoom - (camera.size.x - pageFormat.x * $0.zoom) / 2
            $0.offset.y =
                wholePage
                ? page.y * $0.zoom - (camera.size.y - pageFormat.y * $0.zoom) / 2
                : center.y * $0.zoom - camera.size.y / 2
        }
    }

    /// Continue a pan which was let go at `velocity` points per second.
    func fling(_ velocity: SIMD2<Double>) {
        guard simd_length(velocity) > 80 else { return }
        inertia = velocity
        lastRender = CanvasClock.now()
        requestRender()
    }

    func stopInertia() { inertia = nil }

    private func stepInertia(now: Double) {
        guard var velocity = inertia else { return }
        let dt = min(now - (lastRender ?? now), 0.05)
        let before = camera.offset
        scroll(by: velocity * dt)
        // UIScrollView's normal deceleration rate, per millisecond.
        velocity *= pow(0.998, dt * 1000)
        inertia = simd_length(velocity) < 20 || (dt > 0 && camera.offset == before) ? nil : velocity
    }

    // MARK: rendering

    private func takeFrame() {
        guard let frame = source.canvasFrame(after: frameSequence) else { return }
        let state = signposter.beginInterval("acquire")
        defer { signposter.endInterval("acquire", state) }
        frame.withView { adopt($0) }
        renderer.setFrame(frame, camera: camera)
    }

    private func adopt(_ view: MnoteFrameView) {
        frameSequence = view.seq
        selectionBounds = view.group_count > 0 ? Self.bounds(view) : nil
        appliedCommand = view.applied_command
        animating = view.animating
        limits = ScrollLimits(view: view)
        pageFormat = [view.page.format_width, view.page.format_height]

        if sync.shouldAdopt(revision: view.camera_revision, hostSequence: view.host_camera_seq) {
            inertia = nil
            camera.offset = [view.camera.offset_x, view.camera.offset_y]
            camera.zoom = view.camera.zoom
            // Set it back, with the size of this view.
            if camera.size.x > 0 { cameraChanged() }
        } else if !isGesturing, inertia == nil, view.host_camera_seq >= sync.lastSet,
            view.camera.zoom == camera.zoom
        {
            // The engine clamps offsets, the document may have changed size.
            let offset = SIMD2(view.camera.offset_x, view.camera.offset_y)
            if offset != camera.offset {
                camera.offset = offset
                onCameraChange?(camera)
            }
        }
    }

    /// Of the items beside the groups: the box of the selection and its handles.
    private static func bounds(_ view: MnoteFrameView) -> CGRect? {
        var bounds = CGRect.null
        for element in UnsafeBufferPointer(start: view.path, count: view.path_count) {
            let p = element.points
            let points: [(Double, Double)] =
                switch element.verb {
                case MnotePathVerb_Move.rawValue, MnotePathVerb_Line.rawValue: [(p.0, p.1)]
                case MnotePathVerb_Quad.rawValue: [(p.2, p.3)]
                case MnotePathVerb_Cubic.rawValue: [(p.4, p.5)]
                default: []
                }
            for (x, y) in points { bounds = bounds.union(CGRect(x: x, y: y, width: 0, height: 0)) }
        }
        return bounds.isNull ? nil : bounds
    }

    struct RenderResult {
        var commandBuffer: (any MTLCommandBuffer)?
        /// Keep the display link running.
        var needsMore: Bool
        /// Sample times shown by this picture.
        var sampleTimes: [Double]
    }

    /// Draw the state for the display frame shown at `targetTime` into `target`.
    func render(into target: () -> (any MTLTexture)?, targetTime: Double) -> RenderResult {
        let start = CanvasClock.now()
        if !queue.pending.isEmpty { flushInput() }
        stepInertia(now: start)
        lastRender = start

        // The drawable first: that can block, and the newest engine frame is wanted after it.
        let drawable = target()
        statistics.drawableWait.add(CanvasClock.now() - start)
        takeFrame()
        // While drawing, the engine answers within a millisecond or so: waiting saves a whole frame.
        if queue.isDown, let newest = unshown.last?.sequence {
            // A dragged selection is what the user looks at, give the engine longer for it.
            let deadline = start + (downOnSelection ? 0.006 : 0.002)
            while appliedCommand < newest, CanvasClock.now() < deadline {
                usleep(150)
                takeFrame()
            }
        }
        if animating { source.canvasTick(targetTime: targetTime) }

        guard let texture = drawable else { return RenderResult(needsMore: true, sampleTimes: []) }
        let built = CanvasClock.now()
        let commandBuffer = renderer.encode(camera: camera, target: texture)

        var times: [Double] = []
        if commandBuffer != nil {
            times = unshown.filter { $0.sequence <= appliedCommand }.map(\.time)
            unshown.removeAll { $0.sequence <= appliedCommand || start - $0.time > 0.5 }
            statistics.cpu.add(CanvasClock.now() - built)
            statistics.gpu.add(renderer.lastGPUTime)
            statistics.textureBytes = renderer.textureBytes
            statistics.frames += 1
        }
        let needsMore =
            commandBuffer == nil || renderer.hasPendingUploads || inertia != nil || animating
            || !queue.pending.isEmpty || queue.isDown
        return RenderResult(commandBuffer: commandBuffer, needsMore: needsMore, sampleTimes: times)
    }

    // MARK: statistics

    func presented(at time: Double, previous: Double?, sampleTimes: [Double]) {
        guard time > 0 else { return }
        if let previous, time - previous < 0.1 { statistics.interval.add(time - previous) }
        for sample in sampleTimes { statistics.inputToPresent.add(time - sample) }
    }

    func setDisplayRefresh(_ seconds: Double) {
        if seconds > 0 { statistics.displayRefresh = seconds }
    }

    public func resetStatistics() { statistics = CanvasStatistics(displayRefresh: statistics.displayRefresh) }
}
