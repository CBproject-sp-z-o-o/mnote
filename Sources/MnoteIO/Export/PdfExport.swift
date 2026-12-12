// mnote — GPL-3.0-or-later.
// Vector PDF export: one PDF page per content page, drawn through the CoreGraphics renderer (72/dpi scale).
import CoreGraphics
import Foundation
import MnoteCore
import MnoteRender

enum PdfExport {
    static func data(_ store: Store, title: String, prefs: DocExportPrefs) throws -> Data {
        let pages = Exporter.pagesBoundsWithContent(store, order: prefs.pageOrder)
        let k = 72 / max(store.document.config.format.dpi, 1) // document px -> PDF points
        let out = NSMutableData()
        var first = CGRect(x: 0, y: 0, width: pages[0].width * k, height: pages[0].height * k)
        let aux: [CFString: Any] = [kCGPDFContextTitle: title, kCGPDFContextCreator: "mnote"]
        guard let consumer = CGDataConsumer(data: out), let ctx = CGContext(consumer: consumer, mediaBox: &first, aux as CFDictionary)
        else { throw IOError.encodeFailed("PDF context") }
        for page in pages {
            var box = CGRect(x: 0, y: 0, width: page.width * k, height: page.height * k)
            ctx.beginPDFPage([kCGPDFContextMediaBox: Data(bytes: &box, count: MemoryLayout<CGRect>.size)] as CFDictionary)
            ctx.saveGState()
            ctx.translateBy(x: 0, y: box.height) // y-down document coordinates
            ctx.scaleBy(x: k, y: -k)
            ctx.translateBy(x: -page.minX, y: -page.minY)
            ctx.clip(to: page)
            if prefs.withBackground {
                Renderer.drawBackground(store.document, in: page, ctx: ctx, withPattern: prefs.withPattern, optimizePrinting: prefs.optimizePrinting)
            }
            Renderer.drawStrokes(store, in: page, ctx: ctx)
            ctx.restoreGState()
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return out as Data
    }
}
