// mnote — GPL-3.0-or-later.
import AppKit
import Observation
import QuartzCore
import MnoteCore
import MnoteEngine

/// The drawing surface: tiled committed content + overlay + input + typewriter text view.
@MainActor
final class CanvasView: NSView {
    let engine: Engine
    let tile = TileLayer()
    let source = TileSource()
    let overlayView = OverlayView()
    /// The brush stroke being drawn (and, after pen-up, until its tiles are redrawn): incremental bitmap layer above the overlay view.
    let liveLayer = LiveStrokeLayer()
    let sounds = SoundPlayer()
    var externalUndoManager: UndoManager?

    // Input state (see App/Input).
    var tabletDevice: PointingDevice = .pen
    var inTabletProximity = false
    var lastTabletEvent: NSEvent?
    var isDown = false
    var panning = false
    var tickTimer: Timer?
    var lastPenStyle: PenStyle?

    // Geometry state.
    var renderedZoom = 1.0
    var lastDocBounds = CGRect.null
    var zoomCommit: Task<Void, Never>?
    var didFit = false
    /// Brush stroke just finished: kept on the overlay until its tiles are redrawn (avoids a blink on pen-up).
    var committing: (key: StrokeKey, stroke: Stroke)?
    var lastLiveKey: StrokeKey?
    var syncScheduled = false

    // Typewriter.
    var editor: TextEditor?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var undoManager: UndoManager? { externalUndoManager ?? super.undoManager }

    init(engine: Engine) {
        self.engine = engine
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        tile.delegate = source
        tile.tileSize = CGSize(width: 512, height: 512)
        tile.levelsOfDetail = 1
        tile.shadowColor = NSColor.black.cgColor
        tile.shadowOpacity = 0.3
        tile.shadowRadius = 6
        tile.shadowOffset = .zero
        layer?.addSublayer(tile)
        overlayView.canvas = self
        overlayView.frame = bounds
        overlayView.autoresizingMask = [.width, .height]
        addSubview(overlayView)
        liveLayer.contentsScale = window?.backingScaleFactor ?? 2
        layer?.addSublayer(liveLayer)
        registerForDraggedTypes(Self.dropTypes)
        source.onAwaitDone = { [ref = WeakRef(self)] in ref.value?.finishCommit() }
        engine.onRecord = { [ref = WeakRef(self)] in MainActor.assumeIsolated { ref.value?.registerUndo() } }
        engine.onEvent = { [ref = WeakRef(self)] e in MainActor.assumeIsolated { ref.value?.sounds.handle(e, enabled: ref.value?.engine.config.penSounds ?? false) } }
        updateAppearance()
        sync()
    }

    required init?(coder: NSCoder) { fatalError() }

    // MARK: Coordinates

    func docPoint(_ viewPoint: CGPoint) -> CGPoint {
        let c = engine.camera
        return CGPoint(x: (viewPoint.x + c.offset.x) / c.zoom, y: (viewPoint.y + c.offset.y) / c.zoom)
    }

    func viewPoint(_ docPoint: CGPoint) -> CGPoint {
        let c = engine.camera
        return CGPoint(x: docPoint.x * c.zoom - c.offset.x, y: docPoint.y * c.zoom - c.offset.y)
    }

    /// The visible part of the document.
    var visibleDocRect: CGRect {
        let c = engine.camera
        return CGRect(x: c.offset.x / c.zoom, y: c.offset.y / c.zoom, width: bounds.width / c.zoom, height: bounds.height / c.zoom)
    }

    // MARK: Lifecycle

    override func layout() {
        super.layout()
        sync()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        tile.contentsScale = window?.backingScaleFactor ?? 2
        liveLayer.contentsScale = window?.backingScaleFactor ?? 2
        commitZoom()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    private func updateAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.underPageBackgroundColor.cgColor
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        tile.contentsScale = window?.backingScaleFactor ?? 2
        window?.makeFirstResponder(self)
        updateTrackingAreas()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for a in trackingAreas { removeTrackingArea(a) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func resetCursorRects() {
        let style = engine.penStyle
        addCursorRect(bounds, cursor: style == .brush || style == .shaper || style == .eraser ? .crosshair : style == .typewriter ? .iBeam : .arrow)
    }

    // MARK: Engine -> view

    /// Re-arms observation of the engine state the canvas displays; any change schedules a `sync`.
    private func observe() {
        let ref = WeakRef(self)
        withObservationTracking {
            _ = engine.store
            _ = engine.selection
            _ = engine.selectionBounds
            _ = engine.editingText
            _ = engine.laserTrail
            _ = engine.config
            _ = engine.penMode
        } onChange: {
            Task { @MainActor in ref.value?.scheduleSync() }
        }
    }

    func scheduleSync() {
        guard !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [ref = WeakRef(self)] in MainActor.assumeIsolated { ref.value?.sync() } }
    }

    /// Pulls everything the engine changed into the layers. Call after every engine call.
    func sync() {
        syncScheduled = false
        observe()
        var cam = engine.camera
        if bounds.width > 0, cam.size != bounds.size {
            cam.size = bounds.size
            engine.camera = cam
        }
        if !didFit, bounds.width > 0 {
            didFit = true
            if engine.store.strokes.keys.isEmpty, engine.camera.offset == .zero { engine.returnToOrigin(viewWidth: bounds.width) }
        }
        // While a brush stroke is live it is drawn on the overlay; tiles are untouched until pen-up.
        let live = engine.liveStrokeKey
        if live == nil, let k = lastLiveKey, let st = engine.store.strokes[k] { committing = (k, st) }
        lastLiveKey = live
        let dirty = live == nil ? engine.takeDirtyRect() : nil
        if dirty != nil { source.update(store: tileStore()) }
        let docBounds = engine.store.document.bounds, z = engine.camera.zoom
        if docBounds != lastDocBounds {
            lastDocBounds = docBounds
            commitZoom()
        } else if z != renderedZoom {
            scheduleZoomCommit()
        } else if let d = dirty {
            invalidateTiles(d)
            if let c = committing {
                source.await(tiles: tiles(covering: c.stroke.bounds))
                // safety net in case a tile is never redrawn (e.g. scrolled away)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [ref = WeakRef(self), k = c.key] in
                    MainActor.assumeIsolated { if ref.value?.committing?.key == k { ref.value?.finishCommit() } }
                }
            }
        }
        layoutTile()
        syncLiveLayer()
        overlayView.invalidateOverlay()
        syncEditor()
        if engine.penStyle != lastPenStyle {
            lastPenStyle = engine.penStyle
            window?.invalidateCursorRects(for: self)
        }
        if !engine.laserTrail.isEmpty { startTimer() }
    }

    /// The store the tiles draw: the text stroke being edited is shown by the text view instead.
    private func tileStore() -> Store {
        var s = engine.store
        if let k = engine.liveStrokeKey { s.strokes.slots[k.index].value = nil } // drawn by the overlay instead
        if let k = engine.editingText, case .text(var t)? = s.strokes[k] {
            t.text = ""
            s.strokes[k] = .text(t)
        }
        return s
    }

    private func scheduleZoomCommit() {
        zoomCommit?.cancel()
        zoomCommit = Task { [ref = WeakRef(self)] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            ref.value?.commitZoom()
        }
    }

    func finishCommit() {
        committing = nil
        syncLiveLayer()
        overlayView.invalidateOverlay()
    }

    /// Shows the live (or just-finished, not yet tiled) brush stroke on the incremental layer.
    private func syncLiveLayer() {
        let c = engine.camera
        let shown: (key: StrokeKey, stroke: Stroke)?
        if let k = engine.liveStrokeKey, let s = engine.store.strokes[k] { shown = (k, s) } else { shown = committing.map { ($0.key, $0.stroke) } }
        liveLayer.show(shown?.stroke, key: shown?.key, offset: c.offset, zoom: c.zoom, size: bounds.size, scale: Double(window?.backingScaleFactor ?? 2))
    }

    /// Re-renders all tiles at the current zoom.
    func commitZoom() {
        zoomCommit?.cancel()
        renderedZoom = engine.camera.zoom
        source.update(store: tileStore(), zoom: renderedZoom)
        layoutTile(resetBounds: true)
        tile.setNeedsDisplay()
    }

    private func layerRect(_ r: CGRect) -> CGRect {
        let b = engine.store.document.bounds, z = renderedZoom
        var l = CGRect(x: (r.minX - b.minX) * z, y: (r.minY - b.minY) * z, width: r.width * z, height: r.height * z).insetBy(dx: -3, dy: -3)
        if !tile.contentsAreFlipped() { l.origin.y = tile.bounds.height - l.maxY }
        return l.intersection(tile.bounds)
    }

    private func invalidateTiles(_ r: CGRect) {
        guard !r.isInfinite else { tile.setNeedsDisplay(); return }
        let l = layerRect(r)
        if !l.isNull, !l.isEmpty { tile.setNeedsDisplay(l) }
    }

    /// Tile grid rects (layer points) intersecting a document rect.
    private func tiles(covering r: CGRect) -> [CGRect] {
        let l = layerRect(r)
        guard !l.isNull, !l.isEmpty else { return [] }
        let tw = tile.tileSize.width / max(tile.contentsScale, 1), th = tile.tileSize.height / max(tile.contentsScale, 1)
        var out: [CGRect] = []
        for i in Int(l.minX / tw)...Int((l.maxX - 0.001) / tw) {
            for j in Int(l.minY / th)...Int((l.maxY - 0.001) / th) {
                out.append(CGRect(x: Double(i) * tw, y: Double(j) * th, width: tw, height: th).intersection(tile.bounds))
            }
        }
        return out
    }

    /// Positions the tile layer: its top-left at the document's top-left in view coordinates, scaled while a zoom is pending.
    private func layoutTile(resetBounds: Bool = false) {
        let c = engine.camera, b = engine.store.document.bounds, rz = renderedZoom
        let flipped = layer?.isGeometryFlipped ?? true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let size = CGRect(x: 0, y: 0, width: b.width * rz, height: b.height * rz)
        if tile.bounds != size || resetBounds {
            tile.bounds = size
            tile.shadowPath = CGPath(rect: size, transform: nil)
        }
        tile.anchorPoint = CGPoint(x: 0, y: flipped ? 0 : 1)
        let tl = CGPoint(x: b.minX * c.zoom - c.offset.x, y: b.minY * c.zoom - c.offset.y)
        tile.position = CGPoint(x: tl.x, y: flipped ? tl.y : bounds.height - tl.y)
        let s = c.zoom / rz
        tile.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
    }

    // MARK: Undo

    func registerUndo() {
        guard let um = undoManager else { return }
        um.levelsOfUndo = Engine.historyMaxLength
        um.registerUndo(withTarget: self) { t in
            t.engine.undo()
            t.sync()
            t.registerRedo()
        }
    }

    private func registerRedo() {
        undoManager?.registerUndo(withTarget: self) { t in
            t.engine.redo()
            t.sync()
            t.registerUndo()
        }
    }

    // MARK: Timer (hold-to-recognize, laser fade)

    func startTimer() {
        guard tickTimer == nil else { return }
        let ref = WeakRef(self)
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
            MainActor.assumeIsolated { ref.value?.tickFired() }
        }
    }

    private func tickFired() {
        engine.tick(time: ProcessInfo.processInfo.systemUptime)
        sync()
        if !isDown, engine.laserTrail.isEmpty {
            tickTimer?.invalidate()
            tickTimer = nil
        }
    }
}
