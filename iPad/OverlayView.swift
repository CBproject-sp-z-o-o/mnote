// mnote — GPL-3.0-or-later.
import UIKit
import MnoteCore
import MnoteEngine

/// Transparent main-thread layer above the tiles: pen previews, selection, eraser, lasso, laser, tool feedback.
final class OverlayView: UIView {
    unowned var canvas: CanvasView!

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isOpaque = false
        backgroundColor = .clear
        NotificationCenter.default.addObserver(self, selector: #selector(highlightsChanged), name: .mnoteHighlightsChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError() }

    @objc private func highlightsChanged(_ n: Notification) { setNeedsDisplay() }

    private var lastInvalid = CGRect.null
    private var lastCamera: (offset: CGPoint, zoom: Double, size: CGSize)?

    /// Marks only what changed (previous and current extent of the tool UI, in view coordinates) as needing display.
    @MainActor func invalidateOverlay() {
        guard let canvas else { return }
        let c = canvas.engine.camera
        let view = OverlayPainter.extent(engine: canvas.engine, committing: canvas.committing, liveKey: canvas.liveLayer.strokeKey) ?? .null
        let cam = (offset: c.offset, zoom: c.zoom, size: bounds.size)
        let moved = lastCamera.map { $0.offset != cam.offset || $0.zoom != cam.zoom || $0.size != cam.size } ?? true
        lastCamera = cam
        defer { lastInvalid = view }
        if moved { setNeedsDisplay(); return }
        let dirty = lastInvalid.union(view)
        if !dirty.isNull { setNeedsDisplay(dirty) }
    }

    override func draw(_ rect: CGRect) {
        guard let canvas, let ctx = UIGraphicsGetCurrentContext() else { return }
        MainActor.assumeIsolated {
            OverlayPainter.draw(in: ctx, engine: canvas.engine, accent: tintColor.cgColor, committing: canvas.committing, liveKey: canvas.liveLayer.strokeKey)
        }
    }
}
