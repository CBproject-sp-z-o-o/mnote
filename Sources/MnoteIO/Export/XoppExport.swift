// mnote — GPL-3.0-or-later.
// Xournal++ export (rnote-engine engine/export.rs `export_doc_as_xopp_bytes`, strokes/stroke.rs `into_xopp`).
// Brush strokes become xopp strokes with per-point pressure widths; every other stroke is rendered to a PNG image
// (images go to their own bottom layer like in Rnote). Pages use the 72 dpi unit.
import CoreGraphics
import Foundation
import MnoteCore

enum XoppExport {
    static func data(_ store: Store, title: String, pages: [CGRect], withBackground: Bool) throws -> Data {
        let dpi = store.document.config.format.dpi
        func conv(_ v: Double) -> Double { v / dpi * XoppFile.dpi }
        var file = XoppFile()
        file.title = "Xournal++ document - see https://github.com/xournalpp/xournalpp (exported from Rnote - see https://github.com/flxzt/rnote)"
        for page in pages {
            var strokesLayer = XoppFile.Layer(), imagesLayer = XoppFile.Layer()
            for key in store.drawOrder {
                guard var stroke = store.strokes[key], stroke.bounds.intersects(page) else { continue }
                stroke.translate(by: CGVector(dx: -page.minX, dy: -page.minY))
                if case .brush(let b) = stroke {
                    if let s = brush(b, conv: conv) { strokesLayer.strokes.append(s) }
                } else if let (png, r) = Exporter.strokeImage(stroke) {
                    imagesLayer.images.append(.init(left: conv(r.minX), top: conv(r.minY), right: conv(r.maxX), bottom: conv(r.maxY), data: png.base64EncodedString()))
                }
            }
            var p = XoppFile.Page(width: conv(page.width), height: conv(page.height), layers: [imagesLayer, strokesLayer])
            if withBackground { p.backgroundColor = XoppColor(store.document.config.background.color) }
            file.pages.append(p)
        }
        return try file.save()
    }

    private static func brush(_ b: BrushStroke, conv: (Double) -> Double) -> XoppFile.Stroke? {
        let (width, color, curve): (Double, RGBA?, PressureCurve)
        switch b.style {
        case .smooth(let o): (width, color, curve) = (o.strokeWidth, o.strokeColor, o.pressureCurve)
        case .rough(let o): (width, color, curve) = (o.strokeWidth, o.strokeColor, .linear)
        case .textured(let o): (width, color, curve) = (o.strokeWidth, o.strokeColor, .linear)
        }
        let elements = [b.path.start] + b.path.segments.map(\.end)
        guard let color, elements.count >= 2 else { return nil } // xopp needs at least 2 points
        let w = conv(width)
        return XoppFile.Stroke(tool: .pen, color: XoppColor(color), widths: [w] + elements.map { curve.apply(width: w, pressure: $0.pressure) },
                               coords: elements.map { CGPoint(x: conv($0.pos.x), y: conv($0.pos.y)) })
    }
}
