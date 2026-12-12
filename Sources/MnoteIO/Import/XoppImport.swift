// mnote — GPL-3.0-or-later.
// Xournal++ import (rnote-engine engine/snapshot.rs `load_from_xopp_bytes`, strokes/stroke.rs `from_xopp*`).
import CoreGraphics
import Foundation
import MnoteCore

public enum XoppImport {
    /// Builds a new document from a .xopp file: pages stacked vertically, values converted from xopp's 72 dpi to `dpi`
    /// (Rnote default 96). The format width is the widest page; the format height is the mean page height; the pattern is cleared.
    /// Eraser strokes are skipped.
    public static func store(from data: Data, dpi: Double = 96) throws -> Store {
        let xopp = try XoppFile.load(data)
        guard !xopp.pages.isEmpty else { throw IOError.invalid("Xournal++ document has no pages") }
        func conv(_ v: Double) -> Double { v / XoppFile.dpi * dpi }
        var store = Store()
        let docW = xopp.pages.map(\.width).max()!, docH = xopp.pages.reduce(0) { $0 + $1.height }
        store.document.config.format.dpi = dpi
        (store.document.x, store.document.y) = (0, 0)
        store.document.width = conv(docW)
        store.document.height = conv(docH)
        store.document.config.format.width = conv(docW)
        store.document.config.format.height = conv(docH / Double(xopp.pages.count))
        if xopp.pages[0].isSolidBackground { store.document.config.background.pattern = PatternStyle.none }

        var offsetY = 0.0
        for page in xopp.pages {
            for layer in page.layers {
                for s in layer.strokes {
                    if let (stroke, l) = brush(s, offsetY: offsetY, conv: conv) { _ = store.insert(stroke, layer: l) }
                }
                for i in layer.images {
                    if let b = try? image(i, offsetY: offsetY, conv: conv) { _ = store.insert(b, layer: .image) }
                }
                for t in layer.texts {
                    var style = TextStyle()
                    style.color = t.color.rgba
                    style.fontSize = conv(t.size)
                    style.fontFamily = t.font
                    _ = store.insert(.text(TextStroke(text: t.text, affine: CGAffineTransform(translationX: conv(t.x), y: conv(t.y) + offsetY), textStyle: style)),
                                     layer: .userLayer(0))
                }
            }
            offsetY += conv(page.height)
        }
        return store
    }

    private static func brush(_ s: XoppFile.Stroke, offsetY: Double, conv: (Double) -> Double) -> (Stroke, StrokeLayer)? {
        var widths = s.widths.map(conv)
        guard !widths.isEmpty, !s.coords.isEmpty else { return nil }
        var o = SmoothOptions()
        var color = s.color.rgba
        let layer: StrokeLayer
        switch s.tool {
        case .pen: layer = .userLayer(0)
        case .highlighter: color.a = 0.5; layer = .highlighter // the highlighter always has alpha 0.5
        case .eraser: return nil
        }
        o.strokeColor = color
        var strokeWidth = widths.removeFirst()
        if let mx = widths.max() { // xopp widths are absolute: Rnote keeps the max as stroke width and the rest as relative pressure
            strokeWidth = mx
            widths = widths.map { mx > 0 ? $0 / mx : 1 }
        } else {
            widths = Array(repeating: 1, count: s.coords.count)
        }
        o.strokeWidth = strokeWidth
        let elements = zip(s.coords, widths).map { Element(pos: CGPoint(x: conv($0.x), y: conv($0.y) + offsetY), pressure: $1) }
        let path = PenPath(start: elements[0], segments: elements.dropFirst().map { .lineTo(end: $0) })
        return (.brush(BrushStroke(path: path, style: .smooth(o))), layer)
    }

    private static func image(_ i: XoppFile.Image, offsetY: Double, conv: (Double) -> Double) throws -> Stroke {
        guard let bytes = Data(base64Encoded: i.data, options: .ignoreUnknownCharacters) else { throw IOError.invalid("bad base64 image") }
        let rect = CGRect(x: conv(i.left), y: conv(i.top) + offsetY, width: conv(i.right - i.left), height: conv(i.bottom - i.top))
        var b = try ImageImport.bitmap(from: bytes, at: rect.origin, size: .imposeSize(rect.size))
        b.innerRectangle = TransformedRect(halfExtents: CGSize(width: rect.width / 2, height: rect.height / 2), affine: CGAffineTransform(translationX: rect.midX, y: rect.midY))
        return .bitmapImage(b)
    }
}
