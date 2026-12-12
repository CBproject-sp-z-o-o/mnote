// mnote — GPL-3.0-or-later.
// Xournal++ .xopp container: gzip + XML (rnote-engine fileformats/xoppformat.rs). Coordinates are 72 dpi units.
import Compression
import Foundation
import MnoteCore

struct XoppColor: Equatable {
    var r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, a: UInt8 = 0xff

    var hex: String { String(format: "#%02x%02x%02x%02x", r, g, b, a) }
    var rgba: RGBA { RGBA(r: Double(r) / 255, g: Double(g) / 255, b: Double(b) / 255, a: Double(a) / 255) }
    init(r: UInt8 = 0, g: UInt8 = 0, b: UInt8 = 0, a: UInt8 = 0xff) { (self.r, self.g, self.b, self.a) = (r, g, b, a) }
    init(_ c: RGBA) { // Rnote floors
        self.init(r: UInt8(max(0, min(255, (c.r * 255).rounded(.down)))), g: UInt8(max(0, min(255, (c.g * 255).rounded(.down)))),
                  b: UInt8(max(0, min(255, (c.b * 255).rounded(.down)))), a: UInt8(max(0, min(255, (c.a * 255).rounded(.down)))))
    }

    private static let named: [String: XoppColor] = [
        "black": .init(r: 0, g: 0, b: 0), "blue": .init(r: 0x33, g: 0x33, b: 0xcc), "red": .init(r: 0xff, g: 0, b: 0),
        "green": .init(r: 0, g: 0x80, b: 0), "gray": .init(r: 0x80, g: 0x80, b: 0x80), "lightblue": .init(r: 0x80, g: 0xc0, b: 0xff),
        "lightgreen": .init(r: 0, g: 0xff, b: 0), "magenta": .init(r: 0xff, g: 0, b: 0xff), "orange": .init(r: 0xff, g: 0x80, b: 0),
        "yellow": .init(r: 0xff, g: 0xff, b: 0xf0), "white": .init(r: 0xff, g: 0xff, b: 0xff),
    ]

    /// `black`/`blue`/... or `#RRGGBBAA` (`#RRGGBB` is accepted too).
    static func parse(_ s: String) -> XoppColor? {
        if let c = named[s] { return c }
        let h = s.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "#", with: "")
        guard let v = UInt32(h, radix: 16), h.count == 8 || h.count == 6 else { return nil }
        return h.count == 8 ? XoppColor(r: UInt8(v >> 24 & 0xff), g: UInt8(v >> 16 & 0xff), b: UInt8(v >> 8 & 0xff), a: UInt8(v & 0xff))
                             : XoppColor(r: UInt8(v >> 16 & 0xff), g: UInt8(v >> 8 & 0xff), b: UInt8(v & 0xff))
    }
}

struct XoppFile {
    enum Tool: String { case pen, highlighter, eraser }
    struct Stroke { var tool = Tool.pen; var color = XoppColor(); var widths: [Double] = []; var coords: [CGPoint] = [] }
    struct Text { var font = "", text = ""; var size = 0.0, x = 0.0, y = 0.0; var color = XoppColor() }
    struct Image { var left = 0.0, top = 0.0, right = 0.0, bottom = 0.0; var data = "" /* base64 */ }
    struct Layer { var strokes: [Stroke] = [], texts: [Text] = [], images: [Image] = [] }
    struct Page { var width = 0.0, height = 0.0; var backgroundColor = XoppColor(r: 255, g: 255, b: 255); var isSolidBackground = true; var layers: [Layer] = [] }

    static let dpi = 72.0
    var title = ""
    var fileversion = "4"
    var pages: [Page] = []

    // MARK: Load

    static func load(_ data: Data) throws -> XoppFile {
        let parser = XMLParser(data: try XoppGzip.decompress(data))
        let d = Reader()
        parser.delegate = d
        parser.shouldResolveExternalEntities = false
        guard parser.parse(), d.sawRoot else { throw IOError.invalid("not a Xournal++ document: \(parser.parserError?.localizedDescription ?? "no <xournal> root")") }
        return d.file
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var file = XoppFile(), sawRoot = false
        private var text = ""
        private var stroke: Stroke?, textEl: Text?, image: Image?

        func parser(_ p: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            text = ""
            switch name {
            case "xournal": sawRoot = true; file.fileversion = a["fileversion"] ?? file.fileversion
            case "page":
                var pg = Page()
                pg.width = Double(a["width"] ?? "") ?? 0; pg.height = Double(a["height"] ?? "") ?? 0
                file.pages.append(pg)
            case "background": if !file.pages.isEmpty { file.pages[file.pages.count - 1].isSolidBackground = a["type"] == "solid" }
            case "layer": if !file.pages.isEmpty { file.pages[file.pages.count - 1].layers.append(Layer()) }
            case "stroke":
                var s = Stroke()
                s.tool = Tool(rawValue: a["tool"] ?? "") ?? .pen
                s.color = XoppColor.parse(a["color"] ?? "") ?? XoppColor()
                s.widths = (a["width"] ?? "").split(separator: " ").compactMap { Double($0) }
                stroke = s
            case "text":
                var t = Text()
                t.font = a["font"] ?? ""; t.size = Double(a["size"] ?? "") ?? 0; t.x = Double(a["x"] ?? "") ?? 0; t.y = Double(a["y"] ?? "") ?? 0
                t.color = XoppColor.parse(a["color"] ?? "") ?? XoppColor()
                textEl = t
            case "image":
                var i = Image()
                i.left = Double(a["left"] ?? "") ?? 0; i.top = Double(a["top"] ?? "") ?? 0
                i.right = Double(a["right"] ?? "") ?? 0; i.bottom = Double(a["bottom"] ?? "") ?? 0
                image = i
            default: break
            }
        }

        func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
        func parser(_ p: XMLParser, foundCDATA b: Data) { text += String(decoding: b, as: UTF8.self) }

        func parser(_ p: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            guard !file.pages.isEmpty, !file.pages[file.pages.count - 1].layers.isEmpty else {
                if name == "title" { file.title = text }
                return
            }
            let pi = file.pages.count - 1, li = file.pages[pi].layers.count - 1
            switch name {
            case "stroke":
                if var s = stroke {
                    let nums = text.split(whereSeparator: { $0.isWhitespace }).compactMap { Double($0) }
                    s.coords = stride(from: 0, to: nums.count - 1, by: 2).map { CGPoint(x: nums[$0], y: nums[$0 + 1]) }
                    file.pages[pi].layers[li].strokes.append(s)
                }
                stroke = nil
            case "text": if var t = textEl { t.text = text; file.pages[pi].layers[li].texts.append(t) }; textEl = nil
            case "image":
                if var i = image { i.data = text.filter { !$0.isWhitespace }; file.pages[pi].layers[li].images.append(i) }
                image = nil
            default: break
            }
        }
    }

    // MARK: Save

    func save() throws -> Data {
        func f(_ v: Double) -> String { String(format: "%.3f", v) }
        var x = "<?xml version=\"1.0\" standalone=\"no\"?>\n<xournal fileversion=\"\(Self.esc(fileversion))\"><title>\(Self.esc(title))</title>"
        for p in pages {
            x += "<page width=\"\(f(p.width))\" height=\"\(f(p.height))\"><background type=\"solid\" color=\"\(p.backgroundColor.hex)\" style=\"plain\"/>"
            for l in p.layers where !(l.strokes.isEmpty && l.texts.isEmpty && l.images.isEmpty) {
                x += "<layer>"
                for s in l.strokes {
                    x += "<stroke tool=\"\(s.tool.rawValue)\" color=\"\(s.color.hex)\" width=\"\(s.widths.map(f).joined(separator: " "))\">"
                    x += s.coords.map { "\(f($0.x)) \(f($0.y))" }.joined(separator: " ") + "</stroke>"
                }
                for t in l.texts {
                    x += "<text font=\"\(Self.esc(t.font))\" size=\"\(f(t.size))\" x=\"\(f(t.x))\" y=\"\(f(t.y))\" color=\"\(t.color.hex)\">\(Self.esc(t.text))</text>"
                }
                for i in l.images {
                    x += "<image left=\"\(f(i.left))\" top=\"\(f(i.top))\" right=\"\(f(i.right))\" bottom=\"\(f(i.bottom))\">\(i.data)</image>"
                }
                x += "</layer>"
            }
            x += "</page>"
        }
        x += "</xournal>"
        return try XoppGzip.compress(Data(x.utf8))
    }

    static func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

/// Single-member gzip on top of Compression's raw deflate (MnoteCore's `Gzip` is internal to that module).
enum XoppGzip {
    static func decompress(_ data: Data) throws -> Data {
        let b = [UInt8](data)
        guard b.count >= 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { throw IOError.invalid("not gzip") }
        var pos = 10
        let flags = b[3]
        if flags & 4 != 0 { pos += 2 + Int(b[pos]) + Int(b[pos + 1]) << 8 }
        for bit in [UInt8(8), 16] where flags & bit != 0 { while pos < b.count, b[pos] != 0 { pos += 1 }; pos += 1 }
        if flags & 2 != 0 { pos += 2 }
        guard pos < b.count - 8 else { throw IOError.invalid("truncated gzip") }
        do { return try (Data(b[pos..<(b.count - 8)]) as NSData).decompressed(using: .zlib) as Data } catch { throw IOError.invalid("deflate failed") }
    }

    static func compress(_ data: Data) throws -> Data {
        var out = Data([0x1f, 0x8b, 8, 0, 0, 0, 0, 0, 0, 0xff])
        do { out.append(try (data as NSData).compressed(using: .zlib) as Data) } catch { throw IOError.encodeFailed("deflate failed") }
        for v in [crc32(data), UInt32(truncatingIfNeeded: data.count)] {
            out.append(contentsOf: (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * UInt32($0))) })
        }
        return out
    }

    private static let table: [UInt32] = (0..<256).map { n in (0..<8).reduce(UInt32(n)) { c, _ in c & 1 != 0 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 } }

    static func crc32(_ d: Data) -> UInt32 {
        var c = ~UInt32(0)
        for byte in d { c = table[Int((c ^ UInt32(byte)) & 0xff)] ^ (c >> 8) }
        return ~c
    }
}
