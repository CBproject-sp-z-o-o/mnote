// mnote — GPL-3.0-or-later.
// PDF import as bitmap page images (rnote-engine strokes/bitmapimage.rs `from_pdf_bytes`, engine/import.rs).
//
// Vector page import (Rnote's `PdfImportPagesType::Vector`) is intentionally NOT supported: macOS has no PDF -> SVG converter,
// and PDFKit pages can only be drawn into a CGContext. Pages are always rasterised at `bitmapScaleFactor`.
import CoreGraphics
import Foundation
import MnoteCore
import PDFKit

public struct PdfImportPrefs: Sendable {
    public enum PageSpacing: Sendable { case continuous, onePerDocumentPage }
    /// Zero-based pages to import; nil = all.
    public var pageRange: Range<Int>?
    /// Page width in percent of the format width.
    public var pageWidthPercent: Double = 50
    public var pageSpacing: PageSpacing = .continuous
    public var bitmapScaleFactor: Double = 1.8
    /// Set the document format to the page size (pages fill the width, no gaps).
    public var adjustDocument = false
    public var password: String?
    public init() {}
}

public enum PdfImport {
    /// Rnote's `Stroke::IMPORT_OFFSET_DEFAULT`.
    public static let importOffset = CGPoint(x: 32, y: 32)

    /// Renders the pages to `BitmapImage` strokes (to be inserted on the `.document` layer), stacked vertically from `insertPos`.
    /// `insertPos` is ignored (origin) when `prefs.adjustDocument` is set.
    /// Throws `IOError.passwordRequired` / `.wrongPassword` for encrypted files.
    public static func pages(from data: Data, at insertPos: CGPoint = importOffset, format: Format, prefs: PdfImportPrefs = PdfImportPrefs()) throws -> [BitmapImage] {
        guard let pdf = PDFDocument(data: data) else { throw IOError.unreadable("not a PDF") }
        if pdf.isLocked {
            guard let pw = prefs.password else { throw IOError.passwordRequired }
            guard pdf.unlock(withPassword: pw) else { throw IOError.wrongPassword }
        }
        let range = (prefs.pageRange ?? 0..<pdf.pageCount).clamped(to: 0..<pdf.pageCount)
        let pages = range.compactMap { pdf.page(at: $0) }
        guard !pages.isEmpty else { return [] }
        let boxes = pages.map { $0.bounds(for: .mediaBox) }

        let pageWidth = prefs.adjustDocument ? format.width : format.width * prefs.pageWidthPercent / 100
        let maxIntrinsicWidth = boxes.map(\.width).max()!
        guard maxIntrinsicWidth > 0 else { throw IOError.invalid("PDF pages have zero width") }
        let zoom = pageWidth / maxIntrinsicWidth // uniform: keeps relative page sizes
        let maxRenderedHeight = boxes.map { $0.height * zoom }.max()!

        let x = prefs.adjustDocument ? 0.0 : Double(insertPos.x)
        var y = prefs.adjustDocument ? 0.0 : Double(insertPos.y)
        var out: [BitmapImage] = []
        for (page, box) in zip(pages, boxes) {
            let (w, h) = (box.width * zoom, box.height * zoom)
            var scale = prefs.bitmapScaleFactor * zoom
            scale = min(scale, 16384 / max(box.width, box.height)) // keep the bitmap within the context limits
            let (pw, ph) = (max(1, Int((box.width * scale).rounded(.up))), max(1, Int((box.height * scale).rounded(.up))))
            guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0, space: Raster.srgb,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw IOError.encodeFailed("page bitmap") }
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: pw, height: ph))
            ctx.scaleBy(x: Double(pw) / box.width, y: Double(ph) / box.height)
            page.draw(with: .mediaBox, to: ctx)
            guard let img = ctx.makeImage() else { throw IOError.encodeFailed("page image") }
            let px = prefs.adjustDocument ? x + (pageWidth - w) / 2 : x
            out.append(try ImageImport.bitmap(from: img, at: CGPoint(x: px, y: y), size: .imposeSize(CGSize(width: w, height: h))))
            switch prefs.pageSpacing {
            case .continuous: y += prefs.adjustDocument ? h : h + importOffset.y / 2
            case .onePerDocumentPage: y += prefs.adjustDocument ? maxRenderedHeight : format.height
            }
        }
        return out
    }

    /// Imports into `store` like Rnote's `import_generated_content`: with `adjustDocument` the format becomes the largest page and the
    /// layout fixed-size; the document is grown to contain the pages. Returns the inserted keys.
    @discardableResult
    public static func importPDF(_ data: Data, into store: inout Store, at insertPos: CGPoint = importOffset, prefs: PdfImportPrefs = PdfImportPrefs()) throws -> [StrokeKey] {
        let imgs = try pages(from: data, at: insertPos, format: store.document.config.format, prefs: prefs)
        guard !imgs.isEmpty else { return [] }
        if prefs.adjustDocument {
            let m = imgs.reduce(CGSize.zero) { CGSize(width: max($0.width, $1.rectangle.bounds.width), height: max($0.height, $1.rectangle.bounds.height)) }
            store.document.config.format.width = m.width
            store.document.config.format.height = m.height
            store.document.config.layout = .fixedSize
        }
        let keys = imgs.map { store.insert(.bitmapImage($0), layer: .document) }
        let content = imgs.map(\.rectangle.bounds).reduce(CGRect.null) { $0.union($1) }
        let f = store.document.config.format, d = store.document
        if store.document.config.layout == .fixedSize || store.document.config.layout == .continuousVertical {
            store.document.width = f.width
            store.document.height = max(d.height, (content.maxY / f.height).rounded(.up) * f.height)
        } else {
            let u = d.bounds.union(content)
            (store.document.x, store.document.y, store.document.width, store.document.height) = (u.minX, u.minY, u.width, u.height)
        }
        return keys
    }
}
