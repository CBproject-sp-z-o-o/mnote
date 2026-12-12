// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import ImageIO
import MnoteCore
import PDFKit
import Testing
@testable import MnoteIO

@Suite struct ExportTests {
    @Test func pageEnumerationOrder() {
        let b = CGRect(x: 0, y: 0, width: 250, height: 150)
        let size = CGSize(width: 100, height: 100)
        let row = Exporter.splitPages(b, size: size, order: .rowMajor).map { [$0.minX, $0.minY] }
        let col = Exporter.splitPages(b, size: size, order: .columnMajor).map { [$0.minX, $0.minY] }
        #expect(row == [[0, 0], [100, 0], [200, 0], [0, 100], [100, 100], [200, 100]])
        #expect(col == [[0, 0], [0, 100], [100, 0], [100, 100], [200, 0], [200, 100]])
        #expect(Exporter.pageFileName(stem: "doc", index: 2, count: 12, format: .jpeg) == "doc - page 03.jpg")
    }

    @Test func pagesWithContentSkipEmptyPages() {
        let s = Make.store() // content on page 0 and page 1 (y 1587..3174)
        let pages = Exporter.pagesBoundsWithContent(s)
        #expect(pages.map(\.minY) == [0, 1587])
        #expect(Exporter.pagesBoundsWithContent(Store()).count == 1)
    }

    @Test func synthesizedDocumentExportsEveryFormat() throws {
        let s = Make.store()
        var p = DocExportPrefs()
        p.format = .pdf
        let pdf = try Exporter.exportDocument(s, title: "x.pdf", prefs: p)
        let doc = try #require(PDFDocument(data: pdf))
        #expect(doc.pageCount == 2)
        let box = try #require(doc.page(at: 0)).bounds(for: .mediaBox)
        #expect(abs(box.width - 1123 * 0.75) < 0.01 && abs(box.height - 1587 * 0.75) < 0.01)
        #expect(doc.string?.contains("hello") == true) // text stays vector in the PDF

        p.format = .svg
        let svg = try Exporter.exportDocument(s, prefs: p)
        #expect(Make.wellFormedXML(svg))
        let text = String(decoding: svg, as: UTF8.self)
        #expect(text.contains("viewBox=\"0 0 1123 3174\""))
        #expect(text.contains("mix-blend-mode:multiply") && text.contains("<pattern"))
        #expect(text.contains("data:image/png;base64"))
        p.withBackground = false
        #expect(!String(decoding: try Exporter.exportDocument(s, prefs: p), as: UTF8.self).contains("<pattern"))
    }

    @Test(arguments: Fixtures.all) func fixtureExports(_ url: URL) throws {
        let store = try RnoteFile.decode(Data(contentsOf: url))
        let pages = Exporter.pagesBoundsWithContent(store)

        var p = DocExportPrefs()
        p.format = .pdf
        let pdf = try #require(PDFDocument(data: try Exporter.exportDocument(store, prefs: p)))
        #expect(pdf.pageCount == pages.count)

        p.format = .svg
        #expect(Make.wellFormedXML(try Exporter.exportDocument(store, prefs: p)))

        p.format = .xopp
        let back = try XoppImport.store(from: try Exporter.exportDocument(store, title: "f", prefs: p))
        let exportable = store.all.filter { st in
            guard case .brush(let b) = st else { return false }
            let color: RGBA?
            switch b.style { case .smooth(let o): color = o.strokeColor; case .rough(let o): color = o.strokeColor; case .textured(let o): color = o.strokeColor }
            return color != nil && !b.path.segments.isEmpty
        }.count
        #expect(back.brushCount >= exportable) // strokes crossing a page border appear on every page they touch

        var pp = DocPagesExportPrefs()
        pp.format = .png
        pp.bitmapScaleFactor = 0.5
        let pngs = try Exporter.exportPages(store, prefs: pp)
        #expect(pngs.count == pages.count)
        let size = try #require(Make.imageSize(pngs[0]))
        #expect(size.0 == Int((pages[0].width * 0.5).rounded(.up)) && size.1 == Int((pages[0].height * 0.5).rounded(.up)))
        pp.format = .svg
        #expect(try Exporter.exportPages(store, prefs: pp).allSatisfy(Make.wellFormedXML))
        #expect(Exporter.thumbnail(of: store, maxSize: CGSize(width: 128, height: 128)) != nil)
    }

    @Test func pagesAsPngJpegSvgAndSelection() throws {
        let s = Make.store()
        var pp = DocPagesExportPrefs()
        pp.bitmapScaleFactor = 1
        pp.format = .jpeg
        pp.jpegQuality = 50
        let jpegs = try Exporter.exportPages(s, prefs: pp)
        #expect(jpegs.count == 2 && jpegs[0].starts(with: [0xFF, 0xD8]))
        pp.format = .png
        let pngs = try Exporter.exportPages(s, prefs: pp)
        #expect(Make.imageSize(pngs[1]).map { $0 == (1123, 1587) } == true)

        let keys = Exporter.keys(in: s, rect: CGRect(x: 0, y: 0, width: 700, height: 500), collision: .contains)
        #expect(keys.count == 4) // two brushes, rect, text - not the content on page 2
        let hit = Exporter.keys(in: s, rect: CGRect(x: 90, y: 90, width: 20, height: 20), collision: .intersects)
        #expect(hit.count == 1)
        #expect(Exporter.keys(in: s, rect: CGRect(x: 90, y: 90, width: 20, height: 20), collision: .contains).isEmpty)

        var sp = SelectionExportPrefs()
        sp.format = .png
        sp.bitmapScaleFactor = 1
        let png = try #require(try Exporter.exportSelection(s, keys: hit, prefs: sp))
        let brushBounds = try #require(s.strokes[hit[0]]).bounds
        let dim = try #require(Make.imageSize(png))
        #expect(dim.0 == Int((brushBounds.width + 24).rounded(.up)) && dim.1 == Int((brushBounds.height + 24).rounded(.up)))
        sp.format = .svg
        #expect(Make.wellFormedXML(try #require(try Exporter.exportSelection(s, keys: hit, prefs: sp))))
        #expect(try Exporter.exportSelection(s, keys: [], prefs: sp) == nil)
    }

    @Test func optimizePrintingDarkensColors() throws {
        var s = Store()
        _ = s.insert(Make.brush([(10, 10, 0.5), (50, 50, 0.5)], color: RGBA(r: 1, g: 1, b: 1, a: 1)), layer: .userLayer(0))
        var p = DocExportPrefs()
        p.format = .svg
        p.withBackground = false
        let plain = String(decoding: try Exporter.exportDocument(s, prefs: p), as: UTF8.self)
        p.optimizePrinting = true
        let opt = String(decoding: try Exporter.exportDocument(s, prefs: p), as: UTF8.self)
        #expect(plain.contains("stroke=\"#ffffff\"") && opt.contains("stroke=\"#000000\""))
    }

    @Test func thumbnailFitsMaxSize() throws {
        let img = try #require(Exporter.thumbnail(of: Make.store(), maxSize: CGSize(width: 200, height: 100)))
        #expect(img.width <= 200 && img.height <= 100 && (img.width == 200 || img.height == 100))
        #expect(Exporter.thumbnail(of: Store(), maxSize: CGSize(width: 64, height: 64)) != nil) // empty doc: the page
    }

    @Test func conflictResolution() throws {
        let dir = Make.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.pdf")
        var r = ConflictResolver(policy: .suffix)
        #expect(try r.resolve(f) == f)
        try Data().write(to: f)
        #expect(try r.resolve(f)?.lastPathComponent == "a_1.pdf")
        try Data().write(to: dir.appendingPathComponent("a_1.pdf"))
        #expect(try r.resolve(f)?.lastPathComponent == "a_2.pdf")
        var skip = ConflictResolver(policy: .skip)
        #expect(try skip.resolve(f) == nil)
        var over = ConflictResolver(policy: .overwrite)
        #expect(try over.resolve(f) == f)
        var ask = ConflictResolver(policy: .ask)
        #expect(throws: IOError.self) { try ask.resolve(f) }
        var answered = ConflictResolver(policy: .ask, prompt: { _ in (.skip, true) })
        #expect(try answered.resolve(f) == nil && answered.resolve(f) == nil)
    }
}
