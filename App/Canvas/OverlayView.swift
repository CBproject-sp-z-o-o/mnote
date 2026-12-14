// mnote — GPL-3.0-or-later.
import AppKit
import MnoteCore
import MnoteEngine
import MnoteRender

/// Transparent main-thread layer above the tiles: pen previews, selection, eraser, lasso, laser, tool feedback.
final class OverlayView: NSView {
    unowned var canvas: CanvasView!
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() { NotificationCenter.default.addObserver(self, selector: #selector(highlightsChanged), name: .mnoteHighlightsChanged, object: nil) }
    @objc private func highlightsChanged(_ n: Notification) { needsDisplay = true }

    private var lastInvalid = CGRect.null
    private var lastCamera: (offset: CGPoint, zoom: Double, size: CGSize)?

    /// Marks only what changed (previous and current extent of the tool UI, in view coordinates) as needing display.
    func invalidateOverlay() {
        guard let canvas else { return }
        let c = canvas.engine.camera
        let view = OverlayPainter.extent(engine: canvas.engine, committing: canvas.committing, liveKey: canvas.liveLayer.strokeKey) ?? .null
        let cam = (offset: c.offset, zoom: c.zoom, size: bounds.size)
        let moved = lastCamera.map { $0.offset != cam.offset || $0.zoom != cam.zoom || $0.size != cam.size } ?? true
        lastCamera = cam
        defer { lastInvalid = view }
        if moved { needsDisplay = true; return }
        let dirty = lastInvalid.union(view)
        if !dirty.isNull { setNeedsDisplay(dirty) }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let canvas, let ctx = NSGraphicsContext.current?.cgContext else { return }
        OverlayPainter.draw(in: ctx, engine: canvas.engine, accent: NSColor.controlAccentColor.cgColor, committing: canvas.committing, liveKey: canvas.liveLayer.strokeKey)
    }
}
