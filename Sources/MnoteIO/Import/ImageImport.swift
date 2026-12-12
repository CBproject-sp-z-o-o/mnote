// mnote — GPL-3.0-or-later.
// Bitmap (ImageIO) and SVG image import, with Rnote's resize options (rnote-engine strokes/resize.rs, bitmapimage.rs, vectorimage.rs).
import CoreGraphics
import Foundation
import MnoteCore

/// Rnote `Resize`: how an imported image is scaled down to fit.
public struct ResizeOptions: Sendable {
    public var pageWidth: Double, pageHeight: Double
    /// The layout has a fixed width (fixed size / continuous vertical): do not leave the page on the right.
    public var layoutFixedWidth: Bool
    public var maxViewpoint: CGPoint?
    public var restrainToViewport: Bool
    /// Do not cross the next page border.
    public var respectBorders: Bool
    public init(pageWidth: Double, pageHeight: Double, layoutFixedWidth: Bool, maxViewpoint: CGPoint? = nil,
                restrainToViewport: Bool = false, respectBorders: Bool = false) {
        self.pageWidth = pageWidth; self.pageHeight = pageHeight; self.layoutFixedWidth = layoutFixedWidth
        self.maxViewpoint = maxViewpoint; self.restrainToViewport = restrainToViewport; self.respectBorders = respectBorders
    }
    /// "Fit to page": options derived from the document's format and layout.
    public init(document: Document, maxViewpoint: CGPoint? = nil, restrainToViewport: Bool = false, respectBorders: Bool = false) {
        let c = document.config
        self.init(pageWidth: c.format.width, pageHeight: c.format.height, layoutFixedWidth: c.layout == .fixedSize || c.layout == .continuousVertical,
                  maxViewpoint: maxViewpoint, restrainToViewport: restrainToViewport, respectBorders: respectBorders)
    }

    /// `calculate_resize_ratio`: the scale (<= 1) that keeps an image of `size` placed at `pos` inside the constraints.
    public func ratio(imageSize size: CGSize, at pos: CGPoint) -> Double {
        func fit(_ maxPos: Double, _ cur: Double, _ len: Double) -> Double { (maxPos - cur) / len }
        let nextX = ((pos.x / pageWidth).rounded(.down) + 1) * pageWidth, nextY = ((pos.y / pageHeight).rounded(.down) + 1) * pageHeight
        let vp = maxViewpoint ?? CGPoint(x: 1, y: 1), useVp = maxViewpoint != nil && restrainToViewport
        let candidates: [(Double, Bool)] = [
            (fit(vp.x, pos.x, size.width), useVp), (fit(vp.y, pos.y, size.height), useVp),
            (fit(pageWidth, pos.x, size.width), layoutFixedWidth),
            (fit(nextY, pos.y, size.height), respectBorders), (fit(nextX, pos.x, size.width), respectBorders),
        ]
        return max(candidates.filter(\.1).reduce(1.0) { min($0, $1.0) }, 1e-15)
    }
}

/// Rnote `ImageSizeOption`.
public enum ImageSizeOption: Sendable {
    case respectOriginalSize
    case imposeSize(CGSize)
    case resize(ResizeOptions)

    /// Placement rectangle for an image of intrinsic `size` with its top-left at `pos` (Rnote keeps the scale in the affine).
    func rectangle(intrinsic size: CGSize, at pos: CGPoint) -> TransformedRect {
        let (base, ratio): (CGSize, Double)
        switch self {
        case .respectOriginalSize: (base, ratio) = (size, 1)
        case .imposeSize(let s): (base, ratio) = (s, 1)
        case .resize(let r): (base, ratio) = (size, r.ratio(imageSize: size, at: pos))
        }
        let t = CGAffineTransform(scaleX: ratio, y: ratio)
            .concatenating(CGAffineTransform(translationX: pos.x + base.width * ratio / 2, y: pos.y + base.height * ratio / 2))
        return TransformedRect(halfExtents: CGSize(width: base.width / 2, height: base.height / 2), affine: t)
    }
}

public enum ImageImport {
    /// Decodes PNG/JPEG/BMP/GIF/TIFF/HEIC (anything ImageIO reads) into a premultiplied RGBA8 `BitmapImage`.
    public static func bitmap(from data: Data, at pos: CGPoint, size: ImageSizeOption = .respectOriginalSize) throws -> BitmapImage {
        try bitmap(from: Raster.decode(data), at: pos, size: size)
    }

    public static func bitmap(from image: CGImage, at pos: CGPoint, size: ImageSizeOption = .respectOriginalSize) throws -> BitmapImage {
        let px = try Raster.pixels(of: image)
        let intrinsic = CGSize(width: px.width, height: px.height)
        return BitmapImage(pixels: px.data, pixelWidth: px.width, pixelHeight: px.height,
                           innerRectangle: TransformedRect(CGRect(origin: .zero, size: intrinsic)),
                           rectangle: size.rectangle(intrinsic: intrinsic, at: pos))
    }

    /// SVG source -> `VectorImage`; the intrinsic size comes from `width`/`height` (px, pt, in, cm, mm, pc) or else the `viewBox`.
    public static func vector(fromSVG svg: String, at pos: CGPoint, size: ImageSizeOption = .respectOriginalSize) throws -> VectorImage {
        let intrinsic = try SvgSize.intrinsicSize(of: Data(svg.utf8))
        return VectorImage(svgData: svg, intrinsicSize: intrinsic, rectangle: size.rectangle(intrinsic: intrinsic, at: pos))
    }

    /// Sniffs SVG vs bitmap and returns the matching stroke.
    public static func stroke(from data: Data, at pos: CGPoint, size: ImageSizeOption = .respectOriginalSize) throws -> Stroke {
        if let s = String(data: data.prefix(4096), encoding: .utf8), s.contains("<svg") || s.contains("<!DOCTYPE svg") {
            guard let full = String(data: data, encoding: .utf8) else { throw IOError.unreadable("SVG is not UTF-8") }
            return .vectorImage(try vector(fromSVG: full, at: pos, size: size))
        }
        return .bitmapImage(try bitmap(from: data, at: pos, size: size))
    }
}

/// Reads only the root `<svg>` element.
private final class SvgSize: NSObject, XMLParserDelegate {
    var attrs: [String: String]?
    func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
        if attrs == nil { attrs = a; p.abortParsing() }
    }

    static func intrinsicSize(of data: Data) throws -> CGSize {
        let d = SvgSize(), p = XMLParser(data: data)
        p.delegate = d
        p.shouldResolveExternalEntities = false
        _ = p.parse() // aborted on purpose after the root element
        guard let a = d.attrs else { throw IOError.invalid("not an SVG document") }
        var w = length(a["width"]), h = length(a["height"])
        if let vb = a["viewBox"]?.split(whereSeparator: { $0 == " " || $0 == "," }).compactMap({ Double($0) }), vb.count == 4 {
            if w == nil && h == nil { (w, h) = (vb[2], vb[3]) }
            else if w == nil, let h, vb[3] > 0 { w = h * vb[2] / vb[3] }
            else if h == nil, let w, vb[2] > 0 { h = w * vb[3] / vb[2] }
        }
        guard let w, let h, w > 0, h > 0 else { throw IOError.invalid("SVG has no usable size") }
        return CGSize(width: w, height: h)
    }

    /// CSS length -> px at 96 dpi; percentages are unusable.
    static func length(_ s: String?) -> Double? {
        guard let s = s?.trimmingCharacters(in: .whitespaces), !s.isEmpty, !s.hasSuffix("%") else { return nil }
        let units: [(String, Double)] = [("px", 1), ("pt", 96.0 / 72), ("pc", 16), ("in", 96), ("cm", 96 / 2.54), ("mm", 96 / 25.4), ("em", 16)]
        for (u, k) in units where s.hasSuffix(u) { return Double(s.dropLast(u.count)).map { $0 * k } }
        return Double(s)
    }
}
