// mnote — GPL-3.0-or-later.
// Shared between the macOS canvas and a future iPadOS one: only QuartzCore / CoreGraphics / MnoteRender, no AppKit/UIKit.
import CoreGraphics
import QuartzCore
import MnoteCore
import MnoteRender

/// Shows the brush stroke being drawn. A persistent bitmap (viewport at backing scale) receives only the segments added
/// since the last update, so the per-event cost no longer grows with the stroke length. The stroke is drawn opaque and its
/// alpha applied as layer opacity, so translucent self-overlaps do not double-blend (as in the committed tiles).
/// Styles that cannot be drawn incrementally are redrawn whole, clipped to the dirty rect.
/// Main thread only. The layer is placed over the viewport in view coordinates (y-down, origin top-left).
final class LiveStrokeLayer: CALayer {
    /// Stroke currently shown; nil when empty.
    private(set) var strokeKey: StrokeKey?
    private var drawnSegments = 0
    private var started = false
    private var incremental = true
    private var camera: (offset: CGPoint, zoom: Double, size: CGSize, scale: Double)?
    private var buffer: UnsafeMutableRawPointer?
    private var bufferSize = 0
    private var bitmap: CGContext?

    deinit { buffer?.deallocate() }

    override init() {
        super.init()
        isOpaque = false
        anchorPoint = .zero
        actions = ["contents": NSNull(), "opacity": NSNull(), "bounds": NSNull(), "position": NSNull()]
    }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    /// Brings the layer in line with `stroke` (nil clears it). `key` identifies the stroke; segments are assumed append-only
    /// for one key. `offset`/`zoom` map document to view coordinates; `size`/`scale` are the viewport in points / backing scale.
    func show(_ stroke: Stroke?, key: StrokeKey?, offset: CGPoint, zoom: Double, size: CGSize, scale: Double) {
        guard let stroke, let key, case .brush(let b) = stroke, size.width > 0, size.height > 0 else { return clear() }
        let cam = (offset: offset, zoom: zoom, size: size, scale: scale)
        let alpha = Renderer.incrementalBrushAlpha(stroke)
        let cameraChanged = camera.map { $0.offset != cam.offset || $0.zoom != cam.zoom || $0.size != cam.size || $0.scale != cam.scale } ?? true
        if key != strokeKey || bitmap == nil || cameraChanged || b.path.segments.count < drawnSegments || (alpha != nil) != incremental {
            reset(key: key, cam: cam, incremental: alpha != nil)
        }
        guard let ctx = bitmap else { return }
        opacity = Float(alpha ?? 1)
        let count = b.path.segments.count
        var dirty: CGRect?
        if count > drawnSegments || !started {
            if alpha != nil {
                dirty = Renderer.drawBrushSegments(b, from: drawnSegments, in: ctx)
            } else {
                // Fallback: whole stroke again, clipped to the area the new segments touch.
                let from = max(drawnSegments - 1, 0)
                var pts = [from > 0 ? b.path.segments[from - 1].end.pos : b.path.start.pos]
                for s in b.path.segments[from...] { pts.append(s.end.pos) }
                let pad = Self.width(of: b.style) * 2 + 4
                let area = pts.dropFirst().reduce(CGRect(origin: pts[0], size: .zero)) { $0.union(CGRect(origin: $1, size: .zero)) }.insetBy(dx: -pad, dy: -pad)
                ctx.saveGState()
                ctx.clip(to: area)
                ctx.clear(area)
                Renderer.draw(stroke, in: ctx)
                ctx.restoreGState()
                dirty = area
            }
        }
        started = true
        drawnSegments = count
        if let d = dirty { setNeedsDisplay(viewRect(d)) }
    }


    private static func width(of s: Style) -> Double {
        switch s {
        case .smooth(let o): o.strokeWidth
        case .rough(let o): o.strokeWidth
        case .textured(let o): o.strokeWidth
        }
    }

    func clear() {
        guard strokeKey != nil || bitmap != nil else { return }
        strokeKey = nil
        drawnSegments = 0
        started = false
        camera = nil
        bitmap = nil
        setNeedsDisplay()
    }

    private func reset(key: StrokeKey, cam: (offset: CGPoint, zoom: Double, size: CGSize, scale: Double), incremental inc: Bool) {
        let w = Int((cam.size.width * cam.scale).rounded(.up)), h = Int((cam.size.height * cam.scale).rounded(.up))
        let rowBytes = w * 4, total = rowBytes * h
        if total != bufferSize {
            buffer?.deallocate()
            buffer = UnsafeMutableRawPointer.allocate(byteCount: total, alignment: 16)
            bufferSize = total
        }
        buffer?.initializeMemory(as: UInt8.self, repeating: 0, count: total)
        bitmap = CGContext(data: buffer, width: w, height: h, bitsPerComponent: 8, bytesPerRow: rowBytes,
                           space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        // Document -> bitmap pixels: y-down view coordinates scaled to the backing store.
        bitmap?.translateBy(x: 0, y: Double(h))
        bitmap?.scaleBy(x: cam.scale, y: -cam.scale)
        bitmap?.translateBy(x: -cam.offset.x, y: -cam.offset.y)
        bitmap?.scaleBy(x: cam.zoom, y: cam.zoom)
        strokeKey = key
        drawnSegments = 0
        started = false
        camera = cam
        incremental = inc
        contentsScale = cam.scale
        bounds = CGRect(origin: .zero, size: cam.size)
        position = .zero
        anchorPoint = .zero
        setNeedsDisplay()
    }

    /// Document rect -> layer-coordinate dirty rect (padded; the layer's contents are y-flipped unless `contentsAreFlipped`).
    private func viewRect(_ d: CGRect) -> CGRect {
        guard let c = camera else { return bounds }
        var r = CGRect(x: d.minX * c.zoom - c.offset.x, y: d.minY * c.zoom - c.offset.y, width: d.width * c.zoom, height: d.height * c.zoom).insetBy(dx: -2, dy: -2)
        if !contentsAreFlipped() { r.origin.y = bounds.height - r.maxY }
        return r.intersection(bounds)
    }

    override func draw(in ctx: CGContext) {
        guard let bm = bitmap, let buffer else { return ctx.clear(bounds) }
        let w = bm.width, h = bm.height
        // The CGImage reads the live buffer directly (no copy); it only exists for the duration of this synchronous draw.
        guard let provider = CGDataProvider(dataInfo: nil, data: buffer, size: bufferSize, releaseData: { _, _, _ in }),
              let image = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                                  decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return }
        ctx.setBlendMode(.copy)
        if contentsAreFlipped() {
            ctx.translateBy(x: 0, y: bounds.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        ctx.draw(image, in: bounds)
    }
}
