// mnote — GPL-3.0-or-later.
// Handwriting OCR: renders ink regions, recognises them with Vision and maps the text boxes back to document coordinates.
import CoreGraphics
import CryptoKit
import Foundation
import MnoteCore
import MnoteRender
import Vision

/// A recognised line (or typed text stroke) with its box in document coordinates. `words` are finer boxes for highlighting.
public struct RecognizedText: Codable, Sendable, Hashable {
    public var text: String
    public var rect: CGRect
    public var words: [RecognizedText] = []
    public init(text: String, rect: CGRect, words: [RecognizedText] = []) { self.text = text; self.rect = rect; self.words = words }
}

public struct OCRIndex: Sendable {
    public var texts: [RecognizedText]
    /// Content hash the index was built for (camera excluded).
    public var hash: String
    public init(texts: [RecognizedText] = [], hash: String = "") { self.texts = texts; self.hash = hash }

    /// All text, one line per entry (for Spotlight).
    public var plainText: String { texts.map(\.text).joined(separator: "\n") }

    public static var defaultCacheDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appending(path: "dev.borovas.mnote/ocr", directoryHint: .isDirectory)
    }

    /// Cache key: SHA-256 of the encoded document without the camera.
    public static func contentHash(_ store: Store) throws -> String {
        var s = store
        s.camera = Camera()
        return SHA256.hash(data: Data("v1".utf8) + (try RnoteFile.encode(s))).map { String(format: "%02x", $0) }.joined()
    }

    /// Recognises all ink and images plus typed text. Results are cached as JSON in `cacheDirectory` (nil disables the cache).
    @concurrent
    public static func build(_ store: Store, cacheDirectory: URL? = defaultCacheDirectory) async throws -> OCRIndex {
        let hash = try contentHash(store)
        let file = cacheDirectory?.appending(path: "\(hash).json")
        if let file, let data = try? Data(contentsOf: file), let texts = try? JSONDecoder().decode([RecognizedText].self, from: data) {
            return OCRIndex(texts: texts, hash: hash)
        }
        var texts: [RecognizedText] = []
        for key in store.strokes.keys {
            if case .text(let t)? = store.strokes[key], !t.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                texts.append(RecognizedText(text: t.text, rect: store.strokes[key]!.bounds))
            }
        }
        for region in regions(store) {
            try Task.checkCancellation()
            texts += try await recognize(store, region: region)
        }
        if let file, let data = try? JSONEncoder().encode(texts) {
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file, options: .atomic)
        }
        return OCRIndex(texts: texts, hash: hash)
    }

    // MARK: Regions

    /// Groups non-text strokes whose bounds are within `gap` of each other; oversized groups are cut into tiles.
    static func regions(_ store: Store, gap: Double = 30, maxSide: Double = 3200) -> [CGRect] {
        let rects = store.strokes.keys.compactMap { k -> CGRect? in
            guard let s = store.strokes[k] else { return nil }
            if case .text = s { return nil }
            return s.bounds
        }.sorted { $0.minX < $1.minX }
        var parent = Array(rects.indices)
        func find(_ i: Int) -> Int { var i = i; while parent[i] != i { parent[i] = parent[parent[i]]; i = parent[i] }; return i }
        let grown = rects.map { $0.insetBy(dx: -gap / 2, dy: -gap / 2) }
        for i in rects.indices {
            var j = i + 1
            while j < rects.count, grown[j].minX <= grown[i].maxX {
                if grown[i].intersects(grown[j]) { parent[find(i)] = find(j) }
                j += 1
            }
        }
        var groups: [Int: [CGRect]] = [:]
        for i in rects.indices { groups[find(i), default: []].append(rects[i]) }
        var out: [CGRect] = []
        for g in groups.values {
            let union = g.dropFirst().reduce(g[0]) { $0.union($1) }
            if union.width <= maxSide, union.height <= maxSide { out.append(union); continue }
            var tiles: [[Int]: CGRect] = [:]
            for r in g {
                let k = [Int((r.midX / (maxSide / 2)).rounded(.down)), Int((r.midY / (maxSide / 2)).rounded(.down))]
                tiles[k] = tiles[k].map { $0.union(r) } ?? r
            }
            out += tiles.values
        }
        return out.map { $0.insetBy(dx: -16, dy: -16) }.sorted { ($0.minY, $0.minX) < ($1.minY, $1.minX) }
    }

    // MARK: Recognition

    static func recognize(_ store: Store, region: CGRect) async throws -> [RecognizedText] {
        let scale = min(2, 8000 / max(region.width, region.height))
        guard let ink = Renderer.renderImage(store, rect: region, scale: scale, withBackground: false, withPattern: false, optimizePrinting: false),
              let ctx = CGContext(data: nil, width: ink.width, height: ink.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: ink.width, height: ink.height))
        ctx.draw(ink, in: CGRect(x: 0, y: 0, width: ink.width, height: ink.height))
        guard let image = ctx.makeImage() else { return [] }

        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.automaticallyDetectsLanguage = true
        let observations = try await request.perform(on: image)

        let size = CGSize(width: image.width, height: image.height)
        let (sx, sy) = (size.width / region.width, size.height / region.height)
        func toDocument(_ box: NormalizedRect) -> CGRect {
            let r = box.toImageCoordinates(size, origin: .upperLeft)
            return CGRect(x: region.minX + r.minX / sx, y: region.minY + r.minY / sy, width: r.width / sx, height: r.height / sy)
        }
        return observations.compactMap { o in
            guard let c = o.topCandidates(1).first, !c.string.isEmpty else { return nil }
            var words: [RecognizedText] = []
            c.string.enumerateSubstrings(in: c.string.startIndex..., options: .byWords) { word, range, _, _ in
                if let word, let box = c.boundingBox(for: range) { words.append(RecognizedText(text: word, rect: toDocument(box.boundingBox))) }
            }
            return RecognizedText(text: c.string, rect: toDocument(o.boundingBox), words: words)
        }
    }

    // MARK: Search

    static func normalize(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Boxes of every match of `query` (case/diacritic-insensitive, within one line); recognised lines highlight just the matching words.
    public func search(_ query: String) -> [CGRect] {
        let q = Self.normalize(query)
        guard !q.isEmpty else { return [] }
        var out: [CGRect] = []
        for t in texts {
            let words = (t.words.isEmpty ? [t] : t.words).map { (Self.normalize($0.text), $0.rect) }.filter { !$0.0.isEmpty }
            let line = words.map(\.0).joined(separator: " ")
            var starts: [Int] = [], at = 0
            for w in words { starts.append(at); at += w.0.count + 1 }
            var from = line.startIndex
            while let r = line.range(of: q, range: from..<line.endIndex) {
                let (a, b) = (line.distance(from: line.startIndex, to: r.lowerBound), line.distance(from: line.startIndex, to: r.upperBound))
                let hit = words.indices.filter { starts[$0] < b && starts[$0] + words[$0].0.count > a }.map { words[$0].1 }
                if let first = hit.first { out.append(hit.dropFirst().reduce(first) { $0.union($1) }) }
                from = r.upperBound
            }
        }
        return out
    }
}
