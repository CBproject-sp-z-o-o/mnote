// mnote — GPL-3.0-or-later.
// Hand-built SVG export. Vector where it is cheap and faithful:
//   - background colour; lines/grid/dots patterns (SVG <pattern>)
//   - smooth brush strokes (stroked bezier paths; variable pressure = one round-capped path per segment)
//   - solid smooth shapes (line, arrow, rect, ellipse, beziers, polyline, polygon)
//   - bitmap and SVG images (embedded as data URIs)
// Embedded as PNG (like Rnote does for xopp): text, textured/rough styles, dashed shapes, isometric patterns.
import CoreGraphics
import Foundation
import MnoteCore
import MnoteRender

enum SvgExport {
    static func svg(_ store: Store, bounds: CGRect, withBackground: Bool, withPattern: Bool, optimizePrinting: Bool) -> String {
        var out = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        out += "<svg xmlns=\"http://www.w3.org/2000/svg\" xmlns:xlink=\"http://www.w3.org/1999/xlink\" width=\"\(n(bounds.width))\" height=\"\(n(bounds.height))\" "
        out += "viewBox=\"\(n(bounds.minX)) \(n(bounds.minY)) \(n(bounds.width)) \(n(bounds.height))\">\n"
        if withBackground { out += background(store.document, bounds, withPattern, optimizePrinting) }
        for key in store.drawOrder {
            guard let s = store.strokes[key], s.bounds.intersects(bounds) else { continue }
            let el = element(s)
            guard !el.isEmpty else { continue }
            out += store.chrono.slots[key.index].value?.layer == .highlighter ? "<g style=\"mix-blend-mode:multiply\">\(el)</g>\n" : el + "\n"
        }
        return out + "</svg>\n"
    }

    // MARK: Formatting

    static func n(_ v: Double) -> String {
        var s = String(format: "%.3f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s == "-0" ? "0" : s
    }
    static func pt(_ p: CGPoint) -> String { "\(n(p.x)) \(n(p.y))" }
    static func matrix(_ t: CGAffineTransform) -> String { "matrix(\(n(t.a)) \(n(t.b)) \(n(t.c)) \(n(t.d)) \(n(t.tx)) \(n(t.ty)))" }
    static func hex(_ c: RGBA) -> String {
        func b(_ v: Double) -> Int { Int((max(0, min(1, v)) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", b(c.r), b(c.g), b(c.b))
    }
    /// `prefix="#rrggbb" prefix-opacity="a"` (opacity omitted when opaque); `none` for nil.
    static func paint(_ attr: String, _ c: RGBA?) -> String {
        guard let c else { return "\(attr)=\"none\"" }
        return "\(attr)=\"\(hex(c))\"" + (c.a < 1 ? " \(attr)-opacity=\"\(n(c.a))\"" : "")
    }
    static func dataURI(_ mime: String, _ d: Data) -> String { "data:\(mime);base64,\(d.base64EncodedString())" }

    // MARK: Background

    private static func background(_ doc: Document, _ r: CGRect, _ withPattern: Bool, _ optimize: Bool) -> String {
        let bg = doc.config.background
        var color = bg.color, pattern = bg.patternColor
        if optimize {
            color = .white
            if bg.color.luma <= 0.5 {
                let s = max(pattern.r, pattern.g, pattern.b) + min(pattern.r, pattern.g, pattern.b)
                pattern = RGBA(r: s - pattern.r, g: s - pattern.g, b: s - pattern.b, a: pattern.a)
            }
        }
        let box = "x=\"\(n(r.minX))\" y=\"\(n(r.minY))\" width=\"\(n(r.width))\" height=\"\(n(r.height))\""
        var out = "<rect \(box) \(paint("fill", color))/>\n"
        let (sx, sy) = (bg.patternSize.width, bg.patternSize.height)
        guard withPattern, bg.pattern != .none, sx > 0, sy > 0 else { return out }
        let fill = paint("fill", pattern)
        let tile: String
        switch bg.pattern {
        case .none: return out
        case .lines: tile = "<rect width=\"\(n(sx))\" height=\"0.5\" \(fill)/>"
        case .grid: tile = "<rect width=\"\(n(sx))\" height=\"0.5\" \(fill)/><rect width=\"0.5\" height=\"\(n(sy))\" \(fill)/>"
        case .dots: tile = "<rect width=\"1.5\" height=\"1.5\" rx=\"0.5\" \(fill)/>"
        case .isometricGrid, .isometricDots: // not expressible as a simple tile: embed the rendered pattern
            let img = Raster.render(r, scale: 1) { Renderer.drawBackground(doc, in: r, ctx: $0, withPattern: true, optimizePrinting: optimize) }
            guard let img, let png = try? Raster.encode(img, .png) else { return out }
            return out + "<image \(box) preserveAspectRatio=\"none\" xlink:href=\"\(dataURI("image/png", png))\"/>\n"
        }
        out += "<defs><pattern id=\"bgpattern\" x=\"0\" y=\"0\" width=\"\(n(sx))\" height=\"\(n(sy))\" patternUnits=\"userSpaceOnUse\">\(tile)</pattern></defs>\n"
        return out + "<rect \(box) fill=\"url(#bgpattern)\"/>\n"
    }

    // MARK: Strokes

    private static func element(_ s: Stroke) -> String {
        switch s {
        case .brush(let b):
            switch b.style {
            case .smooth(let o): return brush(b.path, o)
            case .rough(let r):
                var o = SmoothOptions()
                (o.strokeWidth, o.strokeColor, o.fillColor) = (r.strokeWidth, r.strokeColor, r.fillColor)
                return brush(b.path, o)
            case .textured: return raster(s)
            }
        case .shape(let sh):
            if case .smooth(let o) = sh.style, o.lineStyle == .solid { return shape(sh.shape, o) }
            return raster(s)
        case .text: return raster(s)
        case .bitmapImage(let b):
            guard let img = cgImage(b), let png = try? Raster.encode(img, .png) else { return "" }
            return image(b.rectangle, dataURI("image/png", png))
        case .vectorImage(let v): return image(v.rectangle, dataURI("image/svg+xml", Data(v.svgData.utf8)))
        }
    }

    private static func image(_ r: TransformedRect, _ uri: String) -> String {
        let l = r.localRect
        return "<image x=\"\(n(l.minX))\" y=\"\(n(l.minY))\" width=\"\(n(l.width))\" height=\"\(n(l.height))\" transform=\"\(matrix(r.affine))\" preserveAspectRatio=\"none\" xlink:href=\"\(uri)\"/>"
    }

    private static func raster(_ s: Stroke) -> String {
        guard let (png, r) = Exporter.strokeImage(s) else { return "" }
        return "<image x=\"\(n(r.minX))\" y=\"\(n(r.minY))\" width=\"\(n(r.width))\" height=\"\(n(r.height))\" xlink:href=\"\(dataURI("image/png", png))\"/>"
    }

    static func cgImage(_ b: BitmapImage) -> CGImage? {
        guard b.pixelWidth > 0, b.pixelHeight > 0, b.pixels.count >= b.pixelWidth * b.pixelHeight * 4,
              let provider = CGDataProvider(data: b.pixels as CFData) else { return nil }
        return CGImage(width: b.pixelWidth, height: b.pixelHeight, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: b.pixelWidth * 4, space: Raster.srgb,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil,
                       shouldInterpolate: true, intent: .defaultIntent)
    }

    private static func segmentPath(from p0: CGPoint, _ seg: Segment) -> String {
        switch seg {
        case .lineTo(let e): "L\(pt(e.pos))"
        case .quadBezTo(let c, let e): "Q\(pt(c)) \(pt(e.pos))"
        case .cubBezTo(let c1, let c2, let e): "C\(pt(c1)) \(pt(c2)) \(pt(e.pos))"
        }
    }

    private static func brush(_ path: PenPath, _ o: SmoothOptions) -> String {
        guard let color = o.strokeColor else { return "" }
        let attrs = "fill=\"none\" \(paint("stroke", color)) stroke-linecap=\"round\" stroke-linejoin=\"round\""
        func w(_ p: Double) -> Double { o.pressureCurve.apply(width: o.strokeWidth, pressure: p) }
        let segs = path.segments.filter { $0.end.pos != path.start.pos }
        guard !segs.isEmpty else { // single point: a disc
            return "<circle cx=\"\(n(path.start.pos.x))\" cy=\"\(n(path.start.pos.y))\" r=\"\(n(w(path.start.pressure) / 2))\" \(paint("fill", color))/>"
        }
        let widths = [path.start.pressure] + segs.map(\.end.pressure)
        if o.pressureCurve == .const || Set(widths).count == 1 { // one path of constant width
            var d = "M\(pt(path.start.pos))", prev = path.start.pos
            for s in segs { d += segmentPath(from: prev, s); prev = s.end.pos }
            return "<path d=\"\(d)\" stroke-width=\"\(n(w(widths[0])))\" \(attrs)/>"
        }
        var out = "<g \(attrs)>", prev = path.start
        for s in segs {
            out += "<path d=\"M\(pt(prev.pos))\(segmentPath(from: prev.pos, s))\" stroke-width=\"\(n((w(prev.pressure) + w(s.end.pressure)) / 2))\"/>"
            prev = s.end
        }
        return out + "</g>"
    }

    private static func shape(_ sh: Shape, _ o: SmoothOptions) -> String {
        let cap = o.lineCap == .rounded ? "round" : "butt"
        var attrs = "stroke-width=\"\(n(o.strokeWidth))\" stroke-linecap=\"\(cap)\" \(paint("stroke", o.strokeColor))"
        func fill(_ closed: Bool) -> String { paint("fill", closed ? o.fillColor : nil) }
        switch sh {
        case .line(let s, let e): return "<path d=\"M\(pt(s)) L\(pt(e))\" fill=\"none\" \(attrs)/>"
        case .arrow(let s, let tip):
            let (l, r) = Shape.arrowHead(start: s, tip: tip, strokeWidth: o.strokeWidth)
            return "<path d=\"M\(pt(s)) L\(pt(tip)) M\(pt(l)) L\(pt(tip)) L\(pt(r))\" fill=\"none\" \(attrs)/>"
        case .rect(let r):
            let l = r.localRect
            return "<rect x=\"\(n(l.minX))\" y=\"\(n(l.minY))\" width=\"\(n(l.width))\" height=\"\(n(l.height))\" transform=\"\(matrix(r.affine))\" \(fill(true)) \(attrs)/>"
        case .ellipse(let radii, let aff):
            return "<ellipse rx=\"\(n(radii.width))\" ry=\"\(n(radii.height))\" transform=\"\(matrix(aff))\" \(fill(true)) \(attrs)/>"
        case .quadBez(let s, let c, let e): return "<path d=\"M\(pt(s)) Q\(pt(c)) \(pt(e))\" \(fill(true)) \(attrs)/>"
        case .cubBez(let s, let c1, let c2, let e): return "<path d=\"M\(pt(s)) C\(pt(c1)) \(pt(c2)) \(pt(e))\" \(fill(true)) \(attrs)/>"
        case .polyline(let s, let pts), .polygon(let s, let pts):
            var closed = false
            if case .polygon = sh { closed = true }
            attrs = "stroke-width=\"\(n(o.strokeWidth))\" stroke-linecap=\"butt\" stroke-linejoin=\"bevel\" \(paint("stroke", o.strokeColor))"
            return "<path d=\"M\(pt(s))" + pts.map { " L\(pt($0))" }.joined() + (closed ? " Z" : "") + "\" \(fill(closed)) \(attrs)/>"
        }
    }
}
