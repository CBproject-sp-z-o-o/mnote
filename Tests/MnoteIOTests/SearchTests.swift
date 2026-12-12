// mnote — GPL-3.0-or-later.
import CoreGraphics
import CoreText
import Foundation
import MnoteCore
import Testing
@testable import MnoteIO

@Suite struct SearchTests {
    /// Black text on a transparent bitmap, as a bitmap stroke placed at `origin` (document px).
    static func textStroke(_ text: String, origin: CGPoint) throws -> Stroke {
        let (w, h) = (900, 160)
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 90, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: CGColor(gray: 0, alpha: 1)]))
        ctx.textPosition = CGPoint(x: 20, y: 45)
        CTLineDraw(line, ctx)
        return .bitmapImage(try ImageImport.bitmap(from: ctx.makeImage()!, at: origin))
    }

    // Vision text recognition is unavailable on GitHub-hosted VMs.
    @Test(.disabled(if: ProcessInfo.processInfo.environment["CI"] != nil)) func recognisesImageTextAndMapsRects() async throws {
        var s = Store()
        s.document.config.layout = .infinite
        let origin = CGPoint(x: 300, y: 500)
        _ = s.insert(try Self.textStroke("Hello Mnote", origin: origin), layer: .image)
        _ = s.insert(.text(TextStroke(text: "Typed Grocery list", affine: CGAffineTransform(translationX: 100, y: 100), textStyle: TextStyle())), layer: .userLayer(0))
        let dir = FileManager.default.temporaryDirectory.appending(path: "mnote-ocr-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let idx = try await OCRIndex.build(s, cacheDirectory: dir)
        let hits = idx.search("MNOTE")
        #expect(hits.count == 1)
        let box = CGRect(origin: origin, size: CGSize(width: 900, height: 160))
        #expect(box.contains(hits[0]), "hit \(hits[0]) outside the bitmap \(box)")
        // "Mnote" is the right-hand word.
        #expect(hits[0].minX > origin.x + 150 && hits[0].width < 500, "\(hits[0])")
        #expect(idx.search("hello").first.map { $0.maxX < hits[0].minX + 10 } == true)
        #expect(idx.search("grocery").count == 1)
        #expect(idx.search("absent").isEmpty)

        // Second build is served from the cache.
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
        let again = try await OCRIndex.build(s, cacheDirectory: dir)
        #expect(again.texts == idx.texts)
    }

    @Test func hashIgnoresCameraButNotContent() throws {
        var s = Make.store()
        let h = try OCRIndex.contentHash(s)
        #expect(try OCRIndex.contentHash(s) == h)
        var moved = s
        moved.camera.offset = CGPoint(x: 50, y: 50)
        #expect(try OCRIndex.contentHash(moved) == h)
        _ = s.insert(Make.brush([(0, 0, 0.5), (10, 10, 0.5)]), layer: .userLayer(0))
        #expect(try OCRIndex.contentHash(s) != h)
    }

    @Test func searchFoldsCaseAndDiacritics() {
        let w1 = RecognizedText(text: "Café", rect: CGRect(x: 0, y: 0, width: 40, height: 20))
        let w2 = RecognizedText(text: "Crème", rect: CGRect(x: 50, y: 0, width: 50, height: 20))
        let idx = OCRIndex(texts: [RecognizedText(text: "Café Crème", rect: CGRect(x: 0, y: 0, width: 100, height: 20), words: [w1, w2])])
        #expect(idx.search("cafe") == [w1.rect])
        #expect(idx.search("E CREM") == [w1.rect.union(w2.rect)])
        #expect(idx.search("zzz").isEmpty && idx.search("  ").isEmpty)
    }

    @Test func regionsGroupByProximity() {
        var s = Store()
        _ = s.insert(Make.brush([(0, 0, 0.5), (50, 0, 0.5)]), layer: .userLayer(0))
        _ = s.insert(Make.brush([(60, 0, 0.5), (100, 10, 0.5)]), layer: .userLayer(0))
        _ = s.insert(Make.brush([(2000, 2000, 0.5), (2050, 2000, 0.5)]), layer: .userLayer(0))
        #expect(OCRIndex.regions(s).count == 2)
    }
}
