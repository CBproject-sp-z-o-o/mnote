// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import ImageIO
import MnoteCore
import UniformTypeIdentifiers
@testable import MnoteIO

enum Make {
    /// PDF with the given page sizes; each page has a black rectangle in its lower-left. `userPassword` encrypts it.
    static func pdf(pages: [CGSize], userPassword: String? = nil) -> Data {
        let data = NSMutableData()
        var box = CGRect(origin: .zero, size: pages[0])
        var aux: [CFString: Any] = [:]
        if let userPassword { aux[kCGPDFContextUserPassword] = userPassword; aux[kCGPDFContextOwnerPassword] = userPassword }
        let ctx = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, aux as CFDictionary)!
        for size in pages {
            var b = CGRect(origin: .zero, size: size)
            ctx.beginPDFPage([kCGPDFContextMediaBox: Data(bytes: &b, count: MemoryLayout<CGRect>.size)] as CFDictionary)
            ctx.setFillColor(CGColor(gray: 0, alpha: 1))
            ctx.fill(CGRect(x: 0, y: 0, width: size.width / 2, height: size.height / 2))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return data as Data
    }

    static func png(width: Int, height: Int) -> Data {
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try! Raster.encode(ctx.makeImage()!, .png)
    }

    static func brush(_ pts: [(Double, Double, Double)], width: Double = 4, color: RGBA = .black) -> Stroke {
        var o = SmoothOptions()
        o.strokeWidth = width
        o.strokeColor = color
        let e = pts.map { Element(pos: CGPoint(x: $0.0, y: $0.1), pressure: $0.2) }
        return .brush(BrushStroke(path: PenPath(start: e[0], segments: e.dropFirst().map { .lineTo(end: $0) }), style: .smooth(o)))
    }

    /// Two content pages: brushes + shape + text on page 1, a brush and an image on page 2.
    static func store() -> Store {
        var s = Store()
        s.document.config.layout = .infinite
        s.document.height = 2 * 1587
        _ = s.insert(brush([(100, 100, 0.2), (200, 150, 0.8), (300, 100, 0.5)]), layer: .userLayer(0))
        _ = s.insert(brush([(100, 300, 0.5), (400, 320, 0.5)], color: RGBA(r: 1, g: 0.8, b: 0, a: 0.5)), layer: .highlighter)
        var so = SmoothOptions()
        so.fillColor = RGBA(r: 0, g: 0, b: 1, a: 0.3)
        _ = s.insert(.shape(ShapeStroke(shape: .rect(TransformedRect(CGRect(x: 500, y: 100, width: 100, height: 60))), style: .smooth(so))), layer: .userLayer(0))
        _ = s.insert(.text(TextStroke(text: "hello", affine: CGAffineTransform(translationX: 600, y: 400), textStyle: TextStyle())), layer: .userLayer(0))
        _ = s.insert(brush([(100, 1800, 0.5), (300, 1900, 0.5), (500, 1800, 0.5)]), layer: .userLayer(0))
        let img = try! ImageImport.bitmap(from: png(width: 20, height: 10), at: CGPoint(x: 700, y: 1700), size: .imposeSize(CGSize(width: 80, height: 40)))
        _ = s.insert(.bitmapImage(img), layer: .image)
        return s
    }

    static func tempDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("mnote-io-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    static func wellFormedXML(_ d: Data) -> Bool { XMLParser(data: d).parse() }

    static func imageSize(_ d: Data) -> (Int, Int)? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil), let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return (w, h)
    }
}

extension Store {
    var all: [Stroke] { strokes.keys.compactMap { strokes[$0] } }
    var brushCount: Int { all.filter { if case .brush = $0 { true } else { false } }.count }
    var bitmapCount: Int { all.filter { if case .bitmapImage = $0 { true } else { false } }.count }
}
