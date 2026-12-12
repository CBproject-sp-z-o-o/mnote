// mnote — GPL-3.0-or-later.
// Document background, page borders and origin indicator (rnote-engine document/background.rs, engine/rendering.rs).
import CoreGraphics
import Foundation
import MnoteCore

extension Renderer {
    private static let lineWidth = 0.5, dotsWidth = 1.5, hexagonHeight = 2.0
    /// Skip patterns that would need more cells than this (zoomed far out); the plain colour remains.
    private static let maxCells = 400_000.0

    /// Fills `rect` with the background colour and, if `withPattern`, the pattern aligned to the document origin.
    public static func drawBackground(_ doc: Document, in rect: CGRect, ctx: CGContext, withPattern: Bool = true, optimizePrinting: Bool = false) {
        let bg = doc.config.background
        var color = bg.color, pattern = bg.patternColor
        if optimizePrinting {
            color = .white
            if bg.color.luma <= 0.5 { pattern = invertedBrightness(pattern) }
        }
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setFillColor(color.cg)
        ctx.fill(rect)
        guard withPattern, bg.pattern != .none else { return }
        let (sx, sy) = (bg.patternSize.width, bg.patternSize.height)
        ctx.clip(to: rect)
        ctx.setFillColor(pattern.cg)
        let path = CGMutablePath()
        func cols(_ step: Double) -> StrideThrough<Double> { stride(from: (rect.minX / step).rounded(.down) * step, through: rect.maxX, by: step) }
        func rows(_ step: Double) -> StrideThrough<Double> { stride(from: (rect.minY / step).rounded(.down) * step, through: rect.maxY, by: step) }
        switch bg.pattern {
        case .none: break
        case .lines:
            guard sy > 0, rect.height / sy < maxCells else { return }
            for y in rows(sy) { path.addRect(CGRect(x: rect.minX, y: y, width: rect.width, height: lineWidth)) }
        case .grid:
            guard sx > 0, sy > 0, rect.width / sx * (rect.height / sy) < maxCells else { return }
            for y in rows(sy) { path.addRect(CGRect(x: rect.minX, y: y, width: rect.width, height: lineWidth)) }
            for x in cols(sx) { path.addRect(CGRect(x: x, y: rect.minY, width: lineWidth, height: rect.height)) }
        case .dots:
            guard sx > 0, sy > 0, rect.width / sx * (rect.height / sy) < maxCells else { return }
            for y in rows(sy) { for x in cols(sx) {
                path.addRoundedRect(in: CGRect(x: x, y: y, width: dotsWidth, height: dotsWidth), cornerWidth: dotsWidth / 3, cornerHeight: dotsWidth / 3)
            } }
        case .isometricGrid, .isometricDots:
            let w = sy * 3.0.squareRoot()
            guard sy > 0, rect.width / w * (rect.height / sy) < maxCells else { return }
            for y in rows(sy) { for x in cols(w) {
                if bg.pattern == .isometricGrid {
                    let o = lineWidth / 2
                    path.addLines(between: [CGPoint(x: x + o, y: y), CGPoint(x: x + o + w, y: y + sy)])
                    path.addLines(between: [CGPoint(x: x + o, y: y + sy), CGPoint(x: x + o + w, y: y)])
                    path.addLines(between: [CGPoint(x: x + o + w / 2, y: y), CGPoint(x: x + o + w / 2, y: y + sy)])
                    path.addLines(between: [CGPoint(x: x + o, y: y), CGPoint(x: x + o, y: y + sy)])
                } else {
                    hexagon(path, x, y); hexagon(path, x + w / 2, y + sy / 2)
                }
            } }
            if bg.pattern == .isometricGrid {
                ctx.setStrokeColor(pattern.cg)
                ctx.setLineWidth(lineWidth)
                ctx.addPath(path)
                ctx.strokePath()
                return
            }
        }
        ctx.addPath(path)
        ctx.fillPath()
    }

    private static func hexagon(_ p: CGMutablePath, _ x: Double, _ y: Double) {
        let h = hexagonHeight, q = 3.0.squareRoot() / 4, hh = 3.0.squareRoot() / 2
        p.addLines(between: [CGPoint(x: x + q * h, y: y + h), CGPoint(x: x + hh * h, y: y + 0.75 * h), CGPoint(x: x + hh * h, y: y + 0.25 * h),
                             CGPoint(x: x + q * h, y: y), CGPoint(x: x, y: y + 0.25 * h), CGPoint(x: x, y: y + 0.75 * h)])
        p.closeSubpath()
    }

    /// Rnote swaps Okhwb whiteness and blackness; an RGB lightness flip around the hue is a close stand-in.
    private static func invertedBrightness(_ c: RGBA) -> RGBA {
        let mx = max(c.r, c.g, c.b), mn = min(c.r, c.g, c.b), s = mx + mn
        return RGBA(r: s - c.r, g: s - c.g, b: s - c.b, a: c.a)
    }

    /// Format borders for every page (format size, tiled from the origin across the document bounds) that meets `rect`.
    /// `zoom` sets the 1-screen-pixel border width; default derives it from the CTM.
    public static func drawPageBorders(_ doc: Document, in rect: CGRect, ctx: CGContext, zoom: Double? = nil) {
        let f = doc.config.format
        guard f.showBorders, f.width > 0, f.height > 0 else { return }
        let bw = 1 / (zoom ?? max(ctx.ctm.scaleFactor, 1e-6))
        let b = doc.bounds
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.clip(to: b.insetBy(dx: -2, dy: -2))
        ctx.setStrokeColor(f.borderColor.cg)
        ctx.setLineWidth(bw)
        for i in Int((b.minX / f.width).rounded(.down))..<max(Int((b.minX / f.width).rounded(.down)) + 1, Int((b.maxX / f.width).rounded(.up))) {
            for j in Int((b.minY / f.height).rounded(.down))..<max(Int((b.minY / f.height).rounded(.down)) + 1, Int((b.maxY / f.height).rounded(.up))) {
                let page = CGRect(x: Double(i) * f.width, y: Double(j) * f.height, width: f.width, height: f.height)
                if page.insetBy(dx: -bw, dy: -bw).intersects(rect) { ctx.stroke(page.insetBy(dx: bw / 2, dy: bw / 2)) }
            }
        }
    }

    /// The origin cross (17 screen px, GNOME green). `zoom` converts screen px to document units; default derives it from the CTM.
    public static func drawOriginIndicator(ctx: CGContext, zoom: Double? = nil) {
        let z = zoom ?? max(ctx.ctm.scaleFactor, 1e-6)
        let half = 8.5 / z, w = 1.5 / z
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setStrokeColor(CGColor(srgbRed: 0x26 / 255.0, green: 0xa2 / 255.0, blue: 0x69 / 255.0, alpha: 1))
        ctx.setLineWidth(w)
        ctx.setLineCap(.round)
        let m = half - w / 2
        ctx.addLines(between: [CGPoint(x: -m, y: -m), CGPoint(x: m, y: m)])
        ctx.addLines(between: [CGPoint(x: -m, y: m), CGPoint(x: m, y: -m)])
        ctx.strokePath()
    }
}
