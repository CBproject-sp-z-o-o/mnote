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

    override func draw(_ dirtyRect: NSRect) {
        guard let canvas, let ctx = NSGraphicsContext.current?.cgContext else { return }
        let engine = canvas.engine
        let cam = engine.camera, z = cam.zoom
        let o = engine.overlay
        let accent = NSColor.controlAccentColor.cgColor
        ctx.saveGState()
        ctx.translateBy(x: -cam.offset.x, y: -cam.offset.y)
        ctx.scaleBy(x: z, y: z)
        let px = 1 / z
        if let k = engine.liveStrokeKey, let live = engine.store.strokes[k] { Renderer.draw(live, in: ctx) }
        if let c = canvas.committing { Renderer.draw(c.stroke, in: ctx) }
        for s in o.strokes { Renderer.draw(s, in: ctx) }
        let find = engine.findHighlights
        for (i, r) in find.rects.enumerated() {
            ctx.setFillColor(i == find.current ? CGColor(srgbRed: 1, green: 0.6, blue: 0, alpha: 0.5) : CGColor(srgbRed: 1, green: 0.9, blue: 0, alpha: 0.4))
            ctx.fill(r.insetBy(dx: -3 * px, dy: -3 * px))
        }

        if let v = o.verticalSpace {
            let d = engine.store.document
            let band = CGRect(x: d.x, y: min(v.start, v.current), width: d.width, height: abs(v.current - v.start))
            ctx.setFillColor(accent.copy(alpha: 0.12)!)
            ctx.fill(band)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.5 * px)
            ctx.stroke(CGRect(x: band.minX, y: band.minY, width: band.width, height: 0))
            ctx.stroke(CGRect(x: band.minX, y: band.maxY, width: band.width, height: 0))
        }
        if let b = o.typewriterBox {
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1 * px)
            ctx.setLineDash(phase: 0, lengths: [4 * px, 3 * px])
            ctx.stroke(b.insetBy(dx: -2 * px, dy: -2 * px))
            ctx.setLineDash(phase: 0, lengths: [])
        }
        if let sel = o.selection {
            ctx.setFillColor(accent.copy(alpha: 0.08)!)
            ctx.fill(sel.bounds)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.5 * px)
            ctx.stroke(sel.bounds)
            ctx.setFillColor(accent)
            for h in sel.resizeHandles { ctx.fill(h.insetBy(dx: 2 * px, dy: 2 * px)) }
            ctx.fillEllipse(in: sel.rotateHandle.insetBy(dx: 2 * px, dy: 2 * px))
            if let c = sel.rotationCenter {
                ctx.setLineWidth(1.5 * px)
                ctx.addLines(between: [CGPoint(x: c.x - 8 * px, y: c.y), CGPoint(x: c.x + 8 * px, y: c.y)])
                ctx.addLines(between: [CGPoint(x: c.x, y: c.y - 8 * px), CGPoint(x: c.x, y: c.y + 8 * px)])
                ctx.strokePath()
            }
        }
        if let e = o.eraser {
            ctx.setFillColor(CGColor(gray: 1, alpha: 0.35))
            ctx.fill(e)
            ctx.setStrokeColor(CGColor(gray: 0.15, alpha: 0.9))
            ctx.setLineWidth(1.5 * px)
            ctx.stroke(e)
        }
        if let first = o.lasso.first, let last = o.lasso.last {
            ctx.setFillColor(accent.copy(alpha: 0.1)!)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.5 * px)
            ctx.setLineDash(phase: 0, lengths: [6 * px, 4 * px])
            switch o.lassoStyle {
            case .rectangle:
                let r = CGRect(x: min(first.x, last.x), y: min(first.y, last.y), width: abs(last.x - first.x), height: abs(last.y - first.y))
                ctx.fill(r); ctx.stroke(r)
            case .single:
                ctx.strokeEllipse(in: CGRect(x: last.x - 4 * px, y: last.y - 4 * px, width: 8 * px, height: 8 * px))
            default:
                ctx.addLines(between: o.lasso)
                if o.lassoStyle == .polygon { ctx.closePath(); ctx.drawPath(using: .fillStroke) } else { ctx.strokePath() }
            }
            ctx.setLineDash(phase: 0, lengths: [])
        }
        if !o.laser.isEmpty {
            let now = ProcessInfo.processInfo.systemUptime
            ctx.setLineCap(.round)
            ctx.setLineWidth(6)
            var prev: LaserPoint?
            for p in o.laser {
                ctx.setStrokeColor(CGColor(srgbRed: 1, green: 0.1, blue: 0.1, alpha: p.opacity(at: now)))
                ctx.move(to: (prev != nil && !p.isStart) ? prev!.pos : p.pos)
                ctx.addLine(to: p.pos)
                ctx.strokePath()
                prev = p
            }
        }
        for p in o.shaperPoints {
            let r = CGRect(x: p.x - 4 * px, y: p.y - 4 * px, width: 8 * px, height: 8 * px)
            ctx.setFillColor(accent)
            ctx.fillEllipse(in: r)
            ctx.setStrokeColor(CGColor(gray: 1, alpha: 1))
            ctx.setLineWidth(1 * px)
            ctx.strokeEllipse(in: r)
        }
        ctx.restoreGState()
    }
}
