#if os(macOS)
import CoreGraphics
import Foundation
import MnoteEngine

/// The overlay drawn by CoreGraphics, the reference for the GPU drawing.
/// `grouped`: items of one colour are drawn opaque into one layer, which then gets the colour's alpha.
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

    private static func transform(_ r: MnoteRaster) -> CGAffineTransform {
        let t = r.transform
        return CGAffineTransform(a: t.0, b: t.1, c: t.2, d: t.3, tx: t.4, ty: t.5)
    }

    private static func color(_ c: MnoteColor) -> CGColor {
        CGColor(srgbRed: CGFloat(c.r), green: CGFloat(c.g), blue: CGFloat(c.b), alpha: CGFloat(c.a))
    }

    static let space = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Draw into `context`, whose user space is document coordinates with y down.
    static func draw(_ view: MnoteFrameView, in context: CGContext, grouped: Bool) {
        var clips = 0
        var layer: MnoteColor?
        func close() {
            guard layer != nil else { return }
            context.endTransparencyLayer()
            context.restoreGState()
            layer = nil
        }
        func opaque(_ c: MnoteColor) -> CGColor {
            guard grouped else { return color(c) }
            if layer.map({ $0.r != c.r || $0.g != c.g || $0.b != c.b || $0.a != c.a }) ?? true {
                close()
                context.saveGState()
                context.setAlpha(CGFloat(c.a))
                context.beginTransparencyLayer(auxiliaryInfo: nil)
                layer = c
            }
            return color(MnoteColor(r: c.r, g: c.g, b: c.b, a: 1))
        }
        for item in UnsafeBufferPointer(start: view.items, count: view.item_count) {
            if item.kind != MnoteOverlayKind_Fill.rawValue && item.kind != MnoteOverlayKind_Stroke.rawValue { close() }
            let shape = { path(slice(view.path, view.path_count, item.path_start, item.path_len)) }
            switch item.kind {
            case MnoteOverlayKind_Fill.rawValue:
                let c = opaque(item.color)
                context.addPath(shape())
                context.setFillColor(c)
                context.fillPath(using: item.even_odd == 1 ? .evenOdd : .winding)
            case MnoteOverlayKind_Stroke.rawValue:
                let c = opaque(item.color)
                context.addPath(shape())
                context.setStrokeColor(c)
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
        close()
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
#endif
