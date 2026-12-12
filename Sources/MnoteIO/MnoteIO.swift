// mnote — GPL-3.0-or-later.
// Shared types and raster helpers of the import/export layer. Everything here works on value types and is safe off the main thread.
import CoreGraphics
import Foundation
import ImageIO
import MnoteCore
import UniformTypeIdentifiers

public enum IOError: Error, Sendable, Equatable {
    case unreadable(String)
    /// The PDF is encrypted and no password was given.
    case passwordRequired
    case wrongPassword
    case unsupported(String)
    case invalid(String)
    case encodeFailed(String)
}

/// Order of the pages when infinite layouts are cut into format-sized pages (rnote_compose::SplitOrder).
public enum SplitOrder: String, Sendable, CaseIterable { case rowMajor = "row-major", columnMajor = "column-major" }

/// Pixel/vector formats shared by page and selection export (Rnote: DocPagesExportFormat / SelectionExportFormat).
public enum ExportImageFormat: String, Sendable, CaseIterable {
    case svg, png, jpeg
    public var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
}

public typealias DocPagesExportFormat = ExportImageFormat
public typealias SelectionExportFormat = ExportImageFormat

public enum DocExportFormat: String, Sendable, CaseIterable {
    case svg, pdf, xopp
    public var fileExtension: String { rawValue }
}

public enum SelectionCollision: String, Sendable, CaseIterable { case contains, intersects }

enum Raster {
    static let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Renders `rect` (document coordinates) at `scale` px per document px with a y-down CTM; nil if empty or > 16384 px.
    static func render(_ rect: CGRect, scale: Double, _ draw: (CGContext) -> Void) -> CGImage? {
        let (w, h) = (Int((rect.width * scale).rounded(.up)), Int((rect.height * scale).rounded(.up)))
        guard w > 0, h > 0, w <= 16384, h <= 16384,
              let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: Double(h))
        ctx.scaleBy(x: scale, y: -scale)
        ctx.translateBy(x: -rect.minX, y: -rect.minY)
        draw(ctx)
        return ctx.makeImage()
    }

    static func encode(_ image: CGImage, _ format: ExportImageFormat, jpegQuality: Int = 85) throws -> Data {
        var image = image
        var options: [CFString: Any] = [:]
        if format == .jpeg { // JPEG has no alpha: flatten onto white
            let (w, h) = (image.width, image.height)
            guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw IOError.encodeFailed("jpeg context") }
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            image = ctx.makeImage() ?? image
            options[kCGImageDestinationLossyCompressionQuality] = Double(min(max(jpegQuality, 0), 100)) / 100
        }
        let type: UTType = format == .jpeg ? .jpeg : .png
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else { throw IOError.encodeFailed(type.identifier) }
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw IOError.encodeFailed(type.identifier) }
        return data as Data
    }

    /// Premultiplied RGBA8 (sRGB) pixels of `image`.
    static func pixels(of image: CGImage) throws -> (data: Data, width: Int, height: Int) {
        let (w, h) = (image.width, image.height)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: srgb,
                                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw IOError.unreadable("empty image") }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let p = ctx.data else { throw IOError.unreadable("no pixel data") }
        return (Data(bytes: p, count: w * h * 4), w, h)
    }

    static func decode(_ data: Data) throws -> CGImage {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0,
              let img = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw IOError.unreadable("not a supported image") }
        return img
    }
}

extension RGBA {
    var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    var luma: Double { 0.2126 * r + 0.7152 * g + 0.0722 * b }
    /// Rnote's `to_darkest_color`: the darker of the colour and its brightness-inverted twin. The inversion swaps HWB whiteness and
    /// blackness (as Rnote does, there in Oklab), which keeps the hue: every channel shifts by `1 - (max + min)`.
    var darkest: RGBA {
        let k = 1 - (max(r, g, b) + min(r, g, b))
        func c(_ v: Double) -> Double { max(0, min(1, v + k)) }
        let inv = RGBA(r: c(r), g: c(g), b: c(b), a: a)
        return inv.luma > luma ? self : inv
    }
}

extension TransformedRect {
    var localRect: CGRect { CGRect(x: -halfExtents.width, y: -halfExtents.height, width: 2 * halfExtents.width, height: 2 * halfExtents.height) }
}
