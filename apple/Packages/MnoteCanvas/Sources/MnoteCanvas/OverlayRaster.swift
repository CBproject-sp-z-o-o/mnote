import CoreGraphics
import Foundation
import MnoteEngine
import simd

/// Rasterizes the overlay display list with CoreGraphics, into premultiplied sRGB.
///
/// Its ceiling: an overlay spanning the whole screen, redrawn every frame, costs a few
/// milliseconds of CPU. Only the bounds of the overlay are drawn.
nonisolated enum OverlayRaster {
    static func path(_ elements: UnsafeBufferPointer<MnotePathElement>) -> CGPath {
        let path = CGMutablePath()
        for e in elements {
            let p = e.points
            let a = CGPoint(x: p.0, y: p.1), b = CGPoint(x: p.2, y: p.3), c = CGPoint(x: p.4, y: p.5)
            switch e.verb {
            case MnotePathVerb_Move.rawValue: path.move(to: a)
            case MnotePathVerb_Line.rawValue: path.addLine(to: a)
            case MnotePathVerb_Quad.rawValue: path.addQuadCurve(to: b, control: a)
            case MnotePathVerb_Cubic.rawValue: path.addCurve(to: c, control1: a, control2: b)
            default: path.closeSubpath()
            }
        }
        return path
    }

    private static func slice<T>(_ base: UnsafePointer<T>?, _ count: Int, _ start: Int, _ length: Int)
        -> UnsafeBufferPointer<T>
    {
        guard let base, start >= 0, length >= 0, start + length <= count else { return .init(start: nil, count: 0) }
        return .init(start: base + start, count: length)
    }

    /// The document area the overlay covers, nil if it draws nothing.
    static func bounds(_ view: MnoteFrameView) -> DocumentRect? {
        var result: DocumentRect?
        func add(_ rect: DocumentRect) { result = result?.union(rect) ?? rect }
        for item in UnsafeBufferPointer(start: view.items, count: view.item_count) {
            switch item.kind {
            case MnoteOverlayKind_Fill.rawValue, MnoteOverlayKind_Stroke.rawValue:
                let box = path(slice(view.path, view.path_count, item.path_start, item.path_len)).boundingBox
                guard !box.isNull else { continue }
                let grow = item.kind == MnoteOverlayKind_Stroke.rawValue ? item.stroke_width * 2 : 0
                add(DocumentRect(min: [box.minX, box.minY], max: [box.maxX, box.maxY]).insetBy(-grow))
            case MnoteOverlayKind_Raster.rawValue:
                guard let rasters = view.rasters, item.raster < view.raster_count else { continue }
                let r = rasters[item.raster]
                let t = transform(r)
                let box = CGRect(x: 0, y: 0, width: Int(r.width), height: Int(r.height)).applying(t)
                add(DocumentRect(min: [box.minX, box.minY], max: [box.maxX, box.maxY]))
            default: break
            }
        }
        return result
    }

    private static func transform(_ r: MnoteRaster) -> CGAffineTransform {
        let t = r.transform
        return CGAffineTransform(a: t.0, b: t.1, c: t.2, d: t.3, tx: t.4, ty: t.5)
    }

    private static func color(_ c: MnoteColor) -> CGColor {
        CGColor(srgbRed: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: CGFloat(c.a))
    }

    static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Draw into `context`, whose user space is document coordinates with y down.
    static func draw(_ view: MnoteFrameView, in context: CGContext) {
        var clips = 0
        for item in UnsafeBufferPointer(start: view.items, count: view.item_count) {
            let shape = { path(slice(view.path, view.path_count, item.path_start, item.path_len)) }
            switch item.kind {
            case MnoteOverlayKind_Fill.rawValue:
                context.addPath(shape())
                context.setFillColor(color(item.color))
                context.fillPath(using: item.even_odd == 1 ? .evenOdd : .winding)
            case MnoteOverlayKind_Stroke.rawValue:
                context.addPath(shape())
                context.setStrokeColor(color(item.color))
                context.setLineWidth(item.stroke_width)
                context.setMiterLimit(item.miter_limit)
                context.setLineCap(item.cap == 1 ? .round : item.cap == 2 ? .square : .butt)
                context.setLineJoin(item.join == 1 ? .round : item.join == 2 ? .bevel : .miter)
                let dashes = slice(view.dashes, view.dash_count, item.dash_start, item.dash_len)
                context.setLineDash(phase: item.dash_offset, lengths: dashes.map { CGFloat($0) })
                context.strokePath()
            case MnoteOverlayKind_ClipPush.rawValue:
                context.saveGState()
                clips += 1
                let clip = shape()
                if clip.isEmpty {
                    context.clip(to: CGRect.zero)
                } else {
                    context.addPath(clip)
                    context.clip(using: .winding)
                }
            case MnoteOverlayKind_ClipPop.rawValue:
                if clips > 0 {
                    context.restoreGState()
                    clips -= 1
                }
            case MnoteOverlayKind_Raster.rawValue:
                guard let rasters = view.rasters, item.raster < view.raster_count else { continue }
                draw(rasters[item.raster], in: context)
            default: break
            }
        }
        while clips > 0 {
            context.restoreGState()
            clips -= 1
        }
    }

    private static func draw(_ r: MnoteRaster, in context: CGContext) {
        let (w, h) = (Int(r.width), Int(r.height))
        guard w > 0, h > 0, r.len >= w * h * 4, let data = r.data,
            let provider = CGDataProvider(data: Data(bytes: data, count: w * h * 4) as CFData),
            let image = CGImage(
                width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return }
        context.saveGState()
        context.concatenate(transform(r))
        // CoreGraphics draws images with y up.
        context.translateBy(x: 0, y: CGFloat(h))
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        context.restoreGState()
    }
}
