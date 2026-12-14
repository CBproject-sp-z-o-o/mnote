// mnote — GPL-3.0-or-later.
// Text, bitmap and vector-image drawing. All assume a y-down CTM (see Renderer.swift).
#if canImport(AppKit)
import AppKit
#else
import UIKit
#endif
import CoreGraphics
import CoreText
import Foundation
import MnoteCore
import Synchronization

enum Content {
    // MARK: Text

    static func drawText(_ t: TextStroke, in ctx: CGContext) {
        let size = t.layoutSize
        guard size.width > 0, size.height > 0 else { return }
        let str = t.text.isEmpty ? NSAttributedString() : t.attributedString
        let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(str), CFRange(location: 0, length: 0),
                                             CGPath(rect: CGRect(origin: .zero, size: size), transform: nil), nil)
        ctx.saveGState()
        ctx.concatenate(t.affine)
        ctx.translateBy(x: 0, y: size.height) // CoreText is y-up: flip so text is upright under the y-down CTM
        ctx.scaleBy(x: 1, y: -1)
        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    // MARK: Bitmap

    private struct BitmapKey: Hashable { var w, h, count, sample: Int }
    private static let bitmaps = Mutex<[BitmapKey: CGImage]>([:])

    static func drawBitmap(_ b: BitmapImage, in ctx: CGContext) {
        guard b.pixelWidth > 0, b.pixelHeight > 0, b.pixels.count >= b.pixelWidth * b.pixelHeight * 4 else { return }
        // Hashing megabytes per draw is too slow: sample ~1k bytes plus the size.
        var h = Hasher()
        let step = max(1, b.pixels.count / 1024)
        for i in stride(from: 0, to: b.pixels.count, by: step) { h.combine(b.pixels[b.pixels.startIndex + i]) }
        let key = BitmapKey(w: b.pixelWidth, h: b.pixelHeight, count: b.pixels.count, sample: h.finalize())
        let image: CGImage? = bitmaps.withLock { cache in
            if let i = cache[key] { return i }
            guard let provider = CGDataProvider(data: b.pixels as CFData),
                  let i = CGImage(width: b.pixelWidth, height: b.pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: b.pixelWidth * 4,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
            if cache.count >= 16 { cache.removeAll() }
            cache[key] = i
            return i
        }
        guard let image else { return }
        let r = b.rectangle.localRect
        ctx.saveGState()
        ctx.concatenate(b.rectangle.affine)
        ctx.translateBy(x: r.minX, y: r.maxY) // CGContext.draw assumes y-up
        ctx.scaleBy(x: 1, y: -1)
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: r.width, height: r.height))
        ctx.restoreGState()
    }

    // MARK: Vector image (CoreSVG via NSImage / UIImage)

    #if canImport(AppKit)
    private static let svgs = Mutex<[String: NSImage]>([:])
    #else
    private static let svgs = Mutex<[String: UIImage]>([:])
    #endif

    static func drawVector(_ v: VectorImage, in ctx: CGContext) {
        // The image classes are not safe for concurrent drawing, so drawing happens under the cache lock.
        svgs.withLock { cache in
            var image = cache[v.svgData]
            if image == nil {
                #if canImport(AppKit)
                image = NSImage(data: Data(v.svgData.utf8))
                #else
                image = UIImage(data: Data(v.svgData.utf8))
                #endif
                if cache.count >= 32 { cache.removeAll() }
                cache[v.svgData] = image
            }
            guard let image else { return }
            ctx.saveGState()
            ctx.concatenate(v.rectangle.affine)
            let r = v.rectangle.localRect
            #if canImport(AppKit)
            // The SVG rep ignores a flipped graphics context, so flip the CTM and draw in an unflipped one.
            ctx.translateBy(x: r.minX, y: r.maxY)
            ctx.scaleBy(x: 1, y: -1)
            let gc = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = gc
            image.draw(in: CGRect(x: 0, y: 0, width: r.width, height: r.height), from: .zero, operation: .sourceOver, fraction: 1)
            NSGraphicsContext.restoreGraphicsState()
            #else
            // UIKit's drawing space is y-down, like the document CTM.
            UIGraphicsPushContext(ctx)
            image.draw(in: r)
            UIGraphicsPopContext()
            #endif
            ctx.restoreGState()
        }
    }
}
