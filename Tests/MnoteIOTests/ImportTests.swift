// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore
import Testing
@testable import MnoteIO

@Suite struct ImportTests {
    @Test func pdfTwoPagesBecomeStackedBitmaps() throws {
        let data = Make.pdf(pages: [CGSize(width: 200, height: 300), CGSize(width: 200, height: 400)])
        var store = Store()
        let keys = try PdfImport.importPDF(data, into: &store)
        #expect(keys.count == 2)
        let imgs = keys.compactMap { k -> (BitmapImage, StrokeLayer?)? in
            if case .bitmapImage(let b) = store.strokes[k] { return (b, store.chrono.slots[k.index].value?.layer) }
            return nil
        }
        #expect(imgs.count == 2)
        #expect(imgs.allSatisfy { $0.1 == .document })
        let w = 1123.0 * 0.5, zoom = w / 200
        let (a, b) = (imgs[0].0.rectangle.bounds, imgs[1].0.rectangle.bounds)
        #expect(abs(a.width - w) < 1e-6 && abs(a.height - 300 * zoom) < 1e-6)
        #expect(abs(b.height - 400 * zoom) < 1e-6)
        #expect(a.minX == 32 && a.minY == 32)
        #expect(abs(b.minY - (32 + a.height + 16)) < 1e-6) // continuous spacing: height + half the import offset
        #expect(imgs[0].0.pixelWidth == Int((200 * 1.8 * zoom).rounded(.up)))
        #expect(imgs[0].0.pixels.count == imgs[0].0.pixelWidth * imgs[0].0.pixelHeight * 4)
        // black square in the lower-left quadrant: dark there, white in the top-right corner
        let px = imgs[0].0.pixels, bw = imgs[0].0.pixelWidth, bh = imgs[0].0.pixelHeight
        func red(_ x: Int, _ y: Int) -> UInt8 { px[(y * bw + x) * 4] }
        #expect(red(bw / 4, bh - bh / 4) < 20)
        #expect(red(bw - 5, 5) > 235)
    }

    @Test func pdfOnePerDocumentPageAndAdjustDocument() throws {
        let data = Make.pdf(pages: [CGSize(width: 200, height: 300), CGSize(width: 100, height: 100)])
        var prefs = PdfImportPrefs()
        prefs.pageSpacing = .onePerDocumentPage
        let fmt = Format()
        let one = try PdfImport.pages(from: data, format: fmt, prefs: prefs)
        #expect(abs(one[1].rectangle.bounds.minY - (32 + fmt.height)) < 1e-6)
        #expect(abs(one[1].rectangle.bounds.width - 1123 * 0.5 / 2) < 1e-6) // uniform zoom keeps relative size

        prefs = PdfImportPrefs()
        prefs.adjustDocument = true
        prefs.pageRange = 0..<1
        var store = Store()
        try PdfImport.importPDF(data, into: &store, prefs: prefs)
        #expect(store.document.config.layout == .fixedSize)
        #expect(abs(store.document.config.format.width - 1123) < 1e-6)
        #expect(abs(store.document.config.format.height - 300 * 1123 / 200) < 1e-6)
        #expect(store.bitmapCount == 1)
    }

    @Test func pdfPasswordHandling() throws {
        let data = Make.pdf(pages: [CGSize(width: 100, height: 100)], userPassword: "secret")
        #expect(throws: IOError.passwordRequired) { try PdfImport.pages(from: data, format: Format()) }
        var prefs = PdfImportPrefs()
        prefs.password = "nope"
        #expect(throws: IOError.wrongPassword) { try PdfImport.pages(from: data, format: Format(), prefs: prefs) }
        prefs.password = "secret"
        #expect(try PdfImport.pages(from: data, format: Format(), prefs: prefs).count == 1)
        #expect(throws: IOError.self) { try PdfImport.pages(from: Data("nope".utf8), format: Format()) }
    }

    @Test func imageImportAndResize() throws {
        let png = Make.png(width: 40, height: 20)
        let b = try ImageImport.bitmap(from: png, at: CGPoint(x: 10, y: 20))
        #expect((b.pixelWidth, b.pixelHeight) == (40, 20) && b.pixels.count == 3200)
        #expect(b.rectangle.bounds == CGRect(x: 10, y: 20, width: 40, height: 20))
        #expect(b.pixels[0] == 255 && b.pixels[1] == 0 && b.pixels[3] == 255) // premultiplied RGBA red

        var doc = Document()
        doc.config.format.width = 30
        doc.config.layout = .fixedSize
        let r = try ImageImport.bitmap(from: png, at: CGPoint(x: 10, y: 20), size: .resize(ResizeOptions(document: doc)))
        #expect(abs(r.rectangle.bounds.width - 20) < 1e-9) // (30 - 10) / 40
        let o = try ImageImport.bitmap(from: png, at: .zero, size: .resize(ResizeOptions(document: Document()))) // wide page: unchanged
        #expect(o.rectangle.bounds.width == 40)
        #expect(throws: IOError.self) { try ImageImport.bitmap(from: Data([1, 2, 3]), at: .zero) }
    }

    @Test func svgIntrinsicSize() throws {
        func size(_ svg: String) throws -> CGSize { try ImageImport.vector(fromSVG: svg, at: .zero).intrinsicSize }
        #expect(try size("<svg xmlns='http://www.w3.org/2000/svg' width='200' height='100'/>") == CGSize(width: 200, height: 100))
        #expect(try size("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 50 25'/>") == CGSize(width: 50, height: 25))
        #expect(try size("<svg xmlns='http://www.w3.org/2000/svg' width='1in' height='72pt'/>") == CGSize(width: 96, height: 96))
        #expect(try size("<svg xmlns='http://www.w3.org/2000/svg' width='100' viewBox='0 0 50 25'/>") == CGSize(width: 100, height: 50))
        let v = try ImageImport.vector(fromSVG: "<svg xmlns='http://www.w3.org/2000/svg' width='200' height='100'/>", at: CGPoint(x: 5, y: 6),
                                       size: .imposeSize(CGSize(width: 20, height: 10)))
        #expect(v.rectangle.bounds == CGRect(x: 5, y: 6, width: 20, height: 10))
        #expect(throws: IOError.self) { try size("<html/>") }
        if case .vectorImage = try ImageImport.stroke(from: Data("<svg width='1' height='1'/>".utf8), at: .zero) {} else { Issue.record("expected vector image") }
    }

    @Test func xoppImportFromHandWrittenFile() throws {
        let png = Make.png(width: 2, height: 2).base64EncodedString()
        let xml = """
        <?xml version="1.0" standalone="no"?>
        <xournal creator="test" fileversion="4"><title>t</title>
        <page width="300" height="400"><background type="solid" color="#ffffffff" style="lined"/>
        <layer>
        <stroke tool="pen" color="#ff0000ff" width="2 1 2 3">0 0 10 0 20 0</stroke>
        <stroke tool="highlighter" color="blue" width="8">0 10 30 10</stroke>
        <stroke tool="eraser" color="#ffffffff" width="8">0 10 30 10</stroke>
        <text font="Sans" size="12" x="36" y="72" color="#00ff00ff">hi &amp; bye</text>
        <image left="72" top="72" right="144" bottom="108">\(png)</image>
        </layer></page>
        <page width="200" height="100"><background type="solid" color="#ffffffff" style="plain"/><layer>
        <stroke tool="pen" color="black" width="1">5 5 6 6</stroke></layer></page></xournal>
        """
        let store = try XoppImport.store(from: try XoppGzip.compress(Data(xml.utf8)), dpi: 144) // factor 2
        #expect(store.document.config.format.dpi == 144)
        #expect(store.document.width == 600 && store.document.height == 1000)
        #expect(store.document.config.format.width == 600 && store.document.config.format.height == 500)
        #expect(store.document.config.background.pattern == PatternStyle.none)
        #expect(store.brushCount == 3 && store.bitmapCount == 1) // eraser skipped
        let brushes = store.all.compactMap { s -> BrushStroke? in if case .brush(let b) = s { b } else { nil } }
        guard case .smooth(let o0) = brushes[0].style, case .smooth(let o1) = brushes[1].style else { Issue.record("styles"); return }
        #expect(o0.strokeWidth == 6) // max of per-point widths (3), doubled by dpi
        #expect(brushes[0].path.start.pressure == 1.0 / 3 && brushes[0].path.segments.last?.end.pressure == 1)
        #expect(brushes[0].path.segments.last?.end.pos == CGPoint(x: 40, y: 0))
        #expect(o0.strokeColor == RGBA(r: 1, g: 0, b: 0, a: 1))
        #expect(o1.strokeColor?.a == 0.5 && brushes[1].path.start.pressure == 1)
        #expect(store.drawOrder.contains { store.chrono.slots[$0.index].value?.layer == .highlighter })
        // second page strokes are offset by the first page height (400 pt -> 800 px)
        #expect(brushes[2].path.start.pos == CGPoint(x: 10, y: 810))
        let texts = store.all.compactMap { s -> TextStroke? in if case .text(let t) = s { t } else { nil } }
        #expect(texts.count == 1)
        #expect(texts[0].text == "hi & bye" && texts[0].textStyle.fontSize == 24 && texts[0].textStyle.fontFamily == "Sans")
        #expect(texts[0].affine.tx == 72 && texts[0].affine.ty == 144)
        let img = store.all.compactMap { s -> BitmapImage? in if case .bitmapImage(let b) = s { b } else { nil } }[0]
        #expect(img.rectangle.bounds == CGRect(x: 144, y: 144, width: 144, height: 72))
        #expect(throws: IOError.self) { try XoppImport.store(from: Data("junk".utf8)) }
    }

    @Test func xoppExportImportRoundTripKeepsBrushStrokes() throws {
        let store = Make.store()
        var prefs = DocExportPrefs()
        prefs.format = .xopp
        let xopp = try Exporter.exportDocument(store, title: "t.xopp", prefs: prefs)
        let back = try XoppImport.store(from: xopp, dpi: store.document.config.format.dpi)
        #expect(back.brushCount == store.brushCount)
        #expect(back.bitmapCount == 3) // rect shape + text + bitmap image are rendered to images
        #expect(abs(back.document.config.format.width - 1123) < 0.01 && abs(back.document.height - 2 * 1587) < 0.01)
        let first = back.all.compactMap { s -> BrushStroke? in if case .brush(let b) = s { b } else { nil } }.first!
        guard case .smooth(let o) = first.style else { Issue.record("style"); return }
        #expect(abs(o.strokeWidth - 4 * 0.8) < 0.01) // widest point: width * pressure(0.8)
        #expect(abs(first.path.start.pos.x - 100) < 0.01 && abs(first.path.start.pos.y - 100) < 0.01)
        #expect(abs(first.path.start.pressure - 0.2 / 0.8) < 0.01)
    }
}
