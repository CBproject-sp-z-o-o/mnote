// mnote — GPL-3.0-or-later.
// Rendering entry points. Every function is a pure function over value types + a CGContext, so it is safe to call
// from any thread (e.g. CATiledLayer's background draws).
//
// CONTEXT CONVENTION: the caller sets a y-down CTM in document coordinates (document point (x, y) maps to the
// context through the CTM; px at 96 dpi). Text and images are flipped internally so they come out upright under it.
import CoreGraphics
import Foundation
import MnoteCore

public enum Renderer {
    /// Draws one stroke (any style, shape, text or image).
    public static func draw(_ stroke: Stroke, in ctx: CGContext) {
        switch stroke {
        case .brush(let b):
            switch b.style {
            case .smooth(let o): Smooth.drawBrush(b.path, o, in: ctx)
            case .textured(let o): Textured.drawBrush(b.path, o, in: ctx)
            case .rough(let o): Smooth.drawBrush(b.path, smooth(from: o), in: ctx) // Rnote has no rough pen paths
            }
        case .shape(let s):
            switch s.style {
            case .smooth(let o): Smooth.drawShape(s.shape, o, in: ctx)
            case .rough(let o): Rough.drawShape(s.shape, o, in: ctx)
            case .textured(let o):
                if case .line(let a, let b) = s.shape { Textured.drawLine(a, b, o, in: ctx) }
                else { var so = SmoothOptions(); so.strokeWidth = o.strokeWidth; so.strokeColor = o.strokeColor; Smooth.drawShape(s.shape, so, in: ctx) }
            }
        case .text(let t): Content.drawText(t, in: ctx)
        case .vectorImage(let v): Content.drawVector(v, in: ctx)
        case .bitmapImage(let b): Content.drawBitmap(b, in: ctx)
        }
    }

    /// Alpha of the stroke colour if `stroke` can be drawn incrementally by `drawBrushSegments` (smooth brush strokes).
    public static func incrementalBrushAlpha(_ stroke: Stroke) -> Double? {
        guard case .brush(let b) = stroke else { return nil }
        switch b.style {
        case .smooth(let o): return o.strokeColor?.a
        case .rough(let o): return o.strokeColor?.a
        case .textured: return nil
        }
    }

    /// Draws only `path.segments[from...]` of a brush stroke that `incrementalBrushAlpha` accepted, fully opaque (the caller
    /// applies the alpha), on top of what earlier calls drew. Returns the document-space area touched.
    @discardableResult
    public static func drawBrushSegments(_ b: BrushStroke, from: Int, in ctx: CGContext) -> CGRect? {
        switch b.style {
        case .smooth(let o): Smooth.drawBrush(b.path, o, from: from, opaque: true, in: ctx)
        case .rough(let o): Smooth.drawBrush(b.path, smooth(from: o), from: from, opaque: true, in: ctx)
        case .textured: nil
        }
    }

    /// Culling bounds of every stroke in `store`; pass to `drawStrokes` to avoid recomputing them for each tile.
    public static func strokeBounds(_ store: Store) -> [StrokeKey: CGRect] {
        var out: [StrokeKey: CGRect] = [:]
        for key in store.drawOrder { if let s = store.strokes[key] { out[key] = conservativeBounds(s) } }
        return out
    }

    /// Draws the strokes of `store` in draw order, skipping those that cannot intersect `rect` (document coordinates).
    /// Highlighter-layer strokes are blended with multiply, like Rnote.
    public static func drawStrokes(_ store: Store, in rect: CGRect, ctx: CGContext, bounds: [StrokeKey: CGRect]? = nil) {
        for key in store.drawOrder {
            guard let s = store.strokes[key], (bounds?[key] ?? conservativeBounds(s)).intersects(rect) else { continue }
            if store.chrono.slots[key.index].value?.layer == .highlighter {
                ctx.saveGState()
                ctx.setBlendMode(.multiply)
                draw(s, in: ctx)
                ctx.restoreGState()
            } else {
                draw(s, in: ctx)
            }
        }
    }

    /// Renders `rect` (document coordinates) of the store at `scale` pixels per document px, y-down inside. Nil if too large.
    public static func renderImage(_ store: Store, rect: CGRect, scale: Double, withBackground: Bool, withPattern: Bool, optimizePrinting: Bool) -> CGImage? {
        let (w, h) = (Int((rect.width * scale).rounded(.up)), Int((rect.height * scale).rounded(.up)))
        guard w > 0, h > 0, w <= 16384, h <= 16384,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: Double(h))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        if withBackground {
            drawBackground(store.document, in: rect, ctx: ctx, withPattern: withPattern, optimizePrinting: optimizePrinting)
        }
        drawStrokes(store, in: rect, ctx: ctx)
        return ctx.makeImage()
    }

    private static func smooth(from o: RoughOptions) -> SmoothOptions {
        var s = SmoothOptions()
        s.strokeWidth = o.strokeWidth; s.strokeColor = o.strokeColor; s.fillColor = o.fillColor
        return s
    }

    /// Cheap, generous bounds for culling (the official `Stroke.bounds` lives in the geometry package).
    static func conservativeBounds(_ s: Stroke) -> CGRect {
        switch s {
        case .brush(let b):
            var pts = [b.path.start.pos]
            for seg in b.path.segments {
                switch seg {
                case .lineTo(let e): pts.append(e.pos)
                case .quadBezTo(let c, let e): pts += [c, e.pos]
                case .cubBezTo(let c1, let c2, let e): pts += [c1, c2, e.pos]
                }
            }
            return boundingRect(pts).insetBy(dx: -(styleWidth(b.style) + 20), dy: -(styleWidth(b.style) + 20))
        case .shape(let sh):
            let m = styleWidth(sh.style) * 2 + 25 // rough style jitters outside the outline; arrow tips grow with width
            let pts: [CGPoint]
            switch sh.shape {
            case .line(let a, let b): pts = [a, b]
            case .arrow(let a, let t): let (l, r) = Smooth.arrowTips(a, t, styleWidth(sh.style)); pts = [a, t, l, r]
            case .rect(let r): pts = r.corners
            case .ellipse(let radii, let aff):
                pts = TransformedRect(halfExtents: radii, affine: aff).corners
            case .quadBez(let a, let c, let e): pts = [a, c, e]
            case .cubBez(let a, let c1, let c2, let e): pts = [a, c1, c2, e]
            case .polyline(let a, let p), .polygon(let a, let p): pts = [a] + p
            }
            return boundingRect(pts).insetBy(dx: -m, dy: -m)
        case .text(let t):
            return boundingRect(TransformedRect(halfExtents: CGSize(width: t.layoutSize.width / 2, height: t.layoutSize.height / 2),
                                                affine: CGAffineTransform(translationX: t.layoutSize.width / 2, y: t.layoutSize.height / 2).concatenating(t.affine)).corners)
                .insetBy(dx: -4, dy: -4)
        case .vectorImage(let v): return boundingRect(v.rectangle.corners)
        case .bitmapImage(let b): return boundingRect(b.rectangle.corners)
        }
    }

    private static func styleWidth(_ s: Style) -> Double {
        switch s {
        case .smooth(let o): o.strokeWidth
        case .rough(let o): o.strokeWidth
        case .textured(let o): o.strokeWidth
        }
    }
}
