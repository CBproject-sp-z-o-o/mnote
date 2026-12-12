// mnote — GPL-3.0-or-later.
// Export preferences and page/selection/thumbnail extraction (rnote-engine engine/export.rs).
// All functions take a `Store` value and are safe to call off the main thread.
import CoreGraphics
import Foundation
import MnoteCore
import MnoteRender

public struct DocExportPrefs: Sendable {
    public var withBackground = true
    public var withPattern = true
    public var optimizePrinting = false
    public var format: DocExportFormat = .pdf
    public var pageOrder: SplitOrder = .rowMajor
    public init() {}
}

public struct DocPagesExportPrefs: Sendable {
    public var withBackground = true
    public var withPattern = true
    public var optimizePrinting = false
    public var format: DocPagesExportFormat = .svg
    public var pageOrder: SplitOrder = .rowMajor
    public var bitmapScaleFactor = 1.8
    public var jpegQuality = 85
    public init() {}
}

public struct SelectionExportPrefs: Sendable {
    public var withBackground = true
    public var withPattern = false
    public var optimizePrinting = false
    public var format: SelectionExportFormat = .svg
    public var bitmapScaleFactor = 1.8
    public var jpegQuality = 85
    public var margin = 12.0
    public init() {}
}

public enum Exporter {
    /// Scale used when a stroke has to be rasterised on export (Rnote `Engine::STROKE_EXPORT_IMAGE_SCALE`).
    static let strokeImageScale = 1.8

    // MARK: Page geometry

    /// Rnote `split_extended_origin_aligned`: format-sized boxes aligned to the origin that cover `bounds`.
    public static func splitPages(_ bounds: CGRect, size: CGSize, order: SplitOrder) -> [CGRect] {
        guard size.width > 0, size.height > 0 else { return [] }
        var out: [CGRect] = []
        let rowMajor = order == .rowMajor
        let (outerSize, innerSize) = rowMajor ? (size.height, size.width) : (size.width, size.height)
        let (outerMin, outerMax) = rowMajor ? (bounds.minY, bounds.maxY) : (bounds.minX, bounds.maxX)
        let (innerMin, innerMax) = rowMajor ? (bounds.minX, bounds.maxX) : (bounds.minY, bounds.maxY)
        var outer = (outerMin / outerSize).rounded(.down) * outerSize
        while outer < outerMax {
            var inner = (innerMin / innerSize).rounded(.down) * innerSize
            while inner < innerMax {
                out.append(CGRect(origin: rowMajor ? CGPoint(x: inner, y: outer) : CGPoint(x: outer, y: inner), size: size))
                inner += innerSize
            }
            outer += outerSize
        }
        return out
    }

    /// Pages of the document that hold content (a page with no strokes is dropped; an empty document yields the origin page).
    public static func pagesBoundsWithContent(_ store: Store, order: SplitOrder = .rowMajor) -> [CGRect] {
        let f = store.document.config.format
        let strokeBounds = store.strokes.keys.compactMap { store.strokes[$0]?.bounds }
        let pages = splitPages(store.document.bounds, size: CGSize(width: f.width, height: f.height), order: order).filter { page in
            strokeBounds.contains { b in
                let i = b.intersection(page)
                return !i.isNull && i.width > 1e-3 && i.height > 1e-3
            }
        }
        return pages.isEmpty ? [CGRect(x: 0, y: 0, width: f.width, height: f.height)] : pages
    }

    /// Union of `pagesBoundsWithContent` (the area exported by the single-file SVG export).
    public static func boundsWithContentExtended(_ store: Store) -> CGRect {
        pagesBoundsWithContent(store).reduce(CGRect.null) { $0.union($1) }
    }

    // MARK: Selection helpers

    /// Keys of strokes selected by a rectangle (the CLI `selection rect` semantics).
    public static func keys(in store: Store, rect: CGRect, collision: SelectionCollision) -> [StrokeKey] {
        store.drawOrder.filter { k in
            guard let s = store.strokes[k] else { return false }
            return collision == .contains ? rect.encloses(s.bounds) : s.intersects(rect: rect)
        }
    }

    /// A copy of `store` that only holds `keys` (draw order preserved).
    public static func subset(_ store: Store, keys: [StrokeKey]) -> Store {
        var s = store
        let keep = Set(keys)
        for k in store.strokes.keys where !keep.contains(k) { s.remove(k) }
        return s
    }

    // MARK: Document

    /// Whole-document export: SVG (one image over all content pages), PDF (one page per content page) or Xopp.
    public static func exportDocument(_ store: Store, title: String = "", prefs: DocExportPrefs = DocExportPrefs()) throws -> Data {
        let s = prefs.optimizePrinting ? store.optimizedForPrinting() : store
        switch prefs.format {
        case .svg:
            let b = boundsWithContentExtended(s)
            return Data(SvgExport.svg(s, bounds: b, withBackground: prefs.withBackground, withPattern: prefs.withPattern, optimizePrinting: prefs.optimizePrinting).utf8)
        case .pdf:
            return try PdfExport.data(s, title: title, prefs: prefs)
        case .xopp:
            return try XoppExport.data(s, title: title, pages: pagesBoundsWithContent(s, order: prefs.pageOrder), withBackground: prefs.withBackground)
        }
    }

    // MARK: Pages

    /// One SVG/PNG/JPEG per content page (file naming is up to the caller: stem + page number).
    public static func exportPages(_ store: Store, prefs: DocPagesExportPrefs = DocPagesExportPrefs()) throws -> [Data] {
        let s = prefs.optimizePrinting ? store.optimizedForPrinting() : store
        return try pagesBoundsWithContent(s, order: prefs.pageOrder).map { page in
            try render(s, bounds: page, format: prefs.format, withBackground: prefs.withBackground, withPattern: prefs.withPattern,
                       optimizePrinting: prefs.optimizePrinting, scale: prefs.bitmapScaleFactor, jpegQuality: prefs.jpegQuality)
        }
    }

    /// File name of page `index` (zero-based) like rnote-cli: `"<stem> - page 01.<ext>"`, zero padded to the digits of `count`.
    public static func pageFileName(stem: String, index: Int, count: Int, format: ExportImageFormat) -> String {
        let width = String(count).count
        return "\(stem) - page \(String(format: "%0\(width)d", index + 1)).\(format.fileExtension)"
    }

    // MARK: Selection

    /// Exports the strokes `keys` with `prefs.margin` around their bounds; nil when `keys` is empty.
    public static func exportSelection(_ store: Store, keys: [StrokeKey], prefs: SelectionExportPrefs = SelectionExportPrefs()) throws -> Data? {
        var sub = subset(store, keys: keys)
        guard let content = sub.strokes.keys.compactMap({ sub.strokes[$0]?.bounds }).reduce(nil, { (acc: CGRect?, b) in acc.map { $0.union(b) } ?? b }) else { return nil }
        if prefs.optimizePrinting { sub = sub.optimizedForPrinting() }
        return try render(sub, bounds: content.loosened(by: prefs.margin), format: prefs.format, withBackground: prefs.withBackground, withPattern: prefs.withPattern,
                          optimizePrinting: prefs.optimizePrinting, scale: prefs.bitmapScaleFactor, jpegQuality: prefs.jpegQuality)
    }

    // MARK: Thumbnail

    /// Fits the content (or the document if empty) plus a 12 px margin into `maxSize`; background without pattern. For Quick Look.
    public static func thumbnail(of store: Store, maxSize: CGSize) -> CGImage? {
        let content = store.strokes.keys.compactMap { store.strokes[$0]?.bounds }.reduce(nil) { (acc: CGRect?, b) in acc.map { $0.union(b) } ?? b }
        let bounds = (content ?? store.document.bounds).loosened(by: content == nil ? 0 : 12)
        guard bounds.width > 0, bounds.height > 0, maxSize.width > 0, maxSize.height > 0 else { return nil }
        let scale = min(maxSize.width / bounds.width, maxSize.height / bounds.height)
        return Renderer.renderImage(store, rect: bounds, scale: scale, withBackground: true, withPattern: false, optimizePrinting: false)
    }

    /// PNG/JPEG data of a rendered image (JPEG is flattened onto white).
    public static func encode(_ image: CGImage, _ format: ExportImageFormat, jpegQuality: Int = 85) throws -> Data {
        guard format != .svg else { throw IOError.unsupported("cannot encode a bitmap as svg") }
        return try Raster.encode(image, format, jpegQuality: jpegQuality)
    }

    // MARK: Shared

    static func render(_ store: Store, bounds: CGRect, format: ExportImageFormat, withBackground: Bool, withPattern: Bool,
                       optimizePrinting: Bool, scale: Double, jpegQuality: Int) throws -> Data {
        switch format {
        case .svg:
            return Data(SvgExport.svg(store, bounds: bounds, withBackground: withBackground, withPattern: withPattern, optimizePrinting: optimizePrinting).utf8)
        case .png, .jpeg:
            guard let img = Renderer.renderImage(store, rect: bounds, scale: scale, withBackground: withBackground, withPattern: withPattern, optimizePrinting: optimizePrinting)
            else { throw IOError.encodeFailed("rendering \(Int(bounds.width))x\(Int(bounds.height)) at scale \(scale) failed or is too large") }
            return try Raster.encode(img, format, jpegQuality: jpegQuality)
        }
    }

    /// PNG of one stroke at `strokeImageScale` plus the document rect it covers.
    static func strokeImage(_ stroke: Stroke) -> (png: Data, rect: CGRect)? {
        let rect = stroke.bounds.insetBy(dx: -2, dy: -2)
        guard let img = Raster.render(rect, scale: strokeImageScale, { Renderer.draw(stroke, in: $0) }),
              let png = try? Raster.encode(img, .png) else { return nil }
        return (png, rect)
    }
}

// MARK: Printing optimisation (Rnote `Stroke::set_to_darkest_color`)

extension Store {
    func optimizedForPrinting() -> Store {
        var s = self
        for i in s.strokes.slots.indices { if let st = s.strokes.slots[i].value { s.strokes.slots[i].value = st.darkest } }
        return s
    }
}

extension Style {
    fileprivate var darkest: Style {
        switch self {
        case .smooth(var o): o.strokeColor = o.strokeColor?.darkest; o.fillColor = o.fillColor?.darkest; return .smooth(o)
        case .rough(var o): o.strokeColor = o.strokeColor?.darkest; o.fillColor = o.fillColor?.darkest; return .rough(o)
        case .textured(var o): o.strokeColor = o.strokeColor?.darkest; return .textured(o)
        }
    }
}

extension Stroke {
    fileprivate var darkest: Stroke {
        switch self {
        case .brush(var b): b.style = b.style.darkest; return .brush(b)
        case .shape(var s): s.style = s.style.darkest; return .shape(s)
        case .text(var t): t.textStyle.color = t.textStyle.color.darkest; return .text(t)
        case .vectorImage, .bitmapImage: return self
        }
    }
}
