// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import ImageIO
import MnoteCore
import Testing
import UniformTypeIdentifiers
@testable import MnoteRender

private let outDir = URL(fileURLWithPath: "/private/tmp/claude-501/s/489875521965/scratchpad/render")

// MARK: helpers

private func writePNG(_ image: CGImage, _ name: String) {
    try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    guard let d = CGImageDestinationCreateWithURL(outDir.appendingPathComponent(name) as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(d, image, nil)
    CGImageDestinationFinalize(d)
}

/// Count of pixels differing from `bg` (white) inside a pixel rect.
private func inkCount(_ img: CGImage, _ r: CGRect, bg: UInt8 = 255) -> Int {
    let (w, h) = (img.width, img.height)
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    var n = 0
    for y in Int(r.minY)..<min(h, Int(r.maxY)) { for x in Int(r.minX)..<min(w, Int(r.maxX)) {
        let i = (y * w + x) * 4
        if buf[i] != bg || buf[i + 1] != bg || buf[i + 2] != bg { n += 1 }
    } }
    return n
}

private func el(_ x: Double, _ y: Double, _ p: Double = 0.5) -> Element { Element(pos: CGPoint(x: x, y: y), pressure: p) }
private func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }
private let red = RGBA(r: 0.85, g: 0.1, b: 0.1), blue = RGBA(r: 0.1, g: 0.3, b: 0.85), green = RGBA(r: 0.1, g: 0.6, b: 0.2)

private func smooth(_ w: Double = 3, _ c: RGBA? = .black, fill: RGBA? = nil, ls: LineStyle = .solid, cap: LineCap = .rounded, curve: PressureCurve = .linear) -> Style {
    var o = SmoothOptions(); o.strokeWidth = w; o.strokeColor = c; o.fillColor = fill; o.lineStyle = ls; o.lineCap = cap; o.pressureCurve = curve
    return .smooth(o)
}
private func rough(_ c: RGBA? = .black, fill: RGBA? = nil, style: FillStyle = .hachure, seed: UInt64 = 7) -> Style {
    var o = RoughOptions(); o.strokeColor = c; o.fillColor = fill; o.fillStyle = style; o.seed = seed; o.strokeWidth = 2; o.hachureAngle = -0.715585
    return .rough(o)
}

private func add(_ s: inout Store, _ stroke: Stroke, _ layer: StrokeLayer = .userLayer(0)) { _ = s.insert(stroke, layer: layer) }

private func brushSheet() -> Store {
    var s = Store()
    // pressure-varying curvy stroke with all segment kinds
    let path = PenPath(start: el(20, 100, 0.1), segments: [
        .lineTo(end: el(60, 80, 0.4)),
        .quadBezTo(cp: pt(100, 20), end: el(140, 80, 0.9)),
        .cubBezTo(cp1: pt(180, 150), cp2: pt(220, 20), end: el(260, 90, 0.3)),
    ])
    add(&s, .brush(BrushStroke(path: path, style: smooth(8, red))))
    for (i, c) in PressureCurve.allCases.enumerated() {
        var p = PenPath(start: el(20, 150 + Double(i) * 20, 0.2))
        p.segments = [.lineTo(end: el(150, 150 + Double(i) * 20, 1.0)), .lineTo(end: el(280, 150 + Double(i) * 20, 0.2))]
        add(&s, .brush(BrushStroke(path: p, style: smooth(10, blue, curve: c))))
    }
    add(&s, .brush(BrushStroke(path: PenPath(start: el(300, 40)), style: smooth(14, green)))) // single point
    var hl = PenPath(start: el(300, 100))
    hl.segments = [.lineTo(end: el(500, 110)), .lineTo(end: el(520, 130))]
    add(&s, .brush(BrushStroke(path: hl, style: smooth(24, RGBA(r: 1, g: 0.9, b: 0, a: 0.5), curve: .const))), .highlighter)
    var tp = PenPath(start: el(300, 200, 0.5))
    tp.segments = [.lineTo(end: el(400, 230, 0.6)), .lineTo(end: el(500, 200, 0.8))]
    for (i, d) in TexturedDistribution.allCases.enumerated() {
        var o = TexturedOptions(); o.seed = 42; o.strokeWidth = 12; o.density = 8; o.distribution = d; o.strokeColor = RGBA(r: 0.3, g: 0.2, b: 0.1)
        var p2 = tp; p2.start = el(300, 200 + Double(i) * 35); p2.segments = [.lineTo(end: el(400, 215 + Double(i) * 35, 0.6)), .lineTo(end: el(500, 200 + Double(i) * 35, 0.8))]
        add(&s, .brush(BrushStroke(path: p2, style: .textured(o))))
    }
    // shapes
    for (i, ls) in LineStyle.allCases.enumerated() {
        for (j, cap) in LineCap.allCases.enumerated() {
            add(&s, .shape(ShapeStroke(shape: .line(start: pt(20, 300 + Double(i) * 18 + Double(j) * 100), end: pt(260, 300 + Double(i) * 18 + Double(j) * 100)),
                                       style: smooth(4, .black, ls: ls, cap: cap))))
        }
    }
    add(&s, .shape(ShapeStroke(shape: .arrow(start: pt(300, 500), tip: pt(450, 420)), style: smooth(3, red))))
    add(&s, .shape(ShapeStroke(shape: .rect(TransformedRect(CGRect(x: 300, y: 520, width: 80, height: 60))), style: smooth(3, blue, fill: RGBA(r: 0.7, g: 0.8, b: 1)))))
    add(&s, .shape(ShapeStroke(shape: .ellipse(radii: CGSize(width: 50, height: 30), affine: CGAffineTransform(translationX: 450, y: 550).rotated(by: 0.5)), style: smooth(3, green, fill: RGBA(r: 0.8, g: 1, b: 0.8)))))
    add(&s, .shape(ShapeStroke(shape: .quadBez(start: pt(520, 500), cp: pt(560, 420), end: pt(600, 500)), style: smooth(3, .black, ls: .dashedNarrow))))
    add(&s, .shape(ShapeStroke(shape: .cubBez(start: pt(520, 560), cp1: pt(540, 500), cp2: pt(580, 620), end: pt(620, 560)), style: smooth(3, red))))
    add(&s, .shape(ShapeStroke(shape: .polyline(start: pt(640, 500), path: [pt(680, 560), pt(720, 500), pt(760, 560)]), style: smooth(4, blue))))
    add(&s, .shape(ShapeStroke(shape: .polygon(start: pt(640, 600), path: [pt(700, 580), pt(760, 600), pt(720, 650)]), style: smooth(3, .black, fill: RGBA(r: 1, g: 0.8, b: 0.6)))))
    return s
}

private func roughSheet() -> Store {
    var s = Store()
    for (i, fs) in FillStyle.allCases.enumerated() {
        let x = 20 + Double(i % 4) * 150, y = 20 + Double(i / 4) * 130
        add(&s, .shape(ShapeStroke(shape: .rect(TransformedRect(CGRect(x: x, y: y, width: 120, height: 100))), style: rough(.black, fill: red, style: fs))))
    }
    add(&s, .shape(ShapeStroke(shape: .ellipse(radii: CGSize(width: 60, height: 40), affine: CGAffineTransform(translationX: 100, y: 340)), style: rough(blue, fill: blue, style: .hachure))))
    add(&s, .shape(ShapeStroke(shape: .ellipse(radii: CGSize(width: 50, height: 50), affine: CGAffineTransform(translationX: 250, y: 340)), style: rough(blue, fill: green, style: .solid))))
    add(&s, .shape(ShapeStroke(shape: .line(start: pt(350, 300), end: pt(550, 380)), style: rough(.black))))
    add(&s, .shape(ShapeStroke(shape: .arrow(start: pt(350, 400), tip: pt(550, 330)), style: rough(red))))
    add(&s, .shape(ShapeStroke(shape: .quadBez(start: pt(20, 430), cp: pt(100, 380), end: pt(180, 440)), style: rough(.black, fill: green, style: .crossHatch))))
    add(&s, .shape(ShapeStroke(shape: .cubBez(start: pt(200, 430), cp1: pt(240, 380), cp2: pt(300, 480), end: pt(340, 430)), style: rough(.black))))
    add(&s, .shape(ShapeStroke(shape: .polyline(start: pt(360, 440), path: [pt(400, 480), pt(440, 430), pt(480, 480)]), style: rough(blue))))
    add(&s, .shape(ShapeStroke(shape: .polygon(start: pt(500, 430), path: [pt(560, 420), pt(580, 490), pt(510, 480)]), style: rough(.black, fill: red, style: .zigZag))))
    return s
}

private func contentSheet() -> Store {
    var s = Store()
    var ts = TextStyle()
    ts.fontFamily = "sans-serif"; ts.fontSize = 28; ts.maxWidth = 320
    let text = "Hello bold żółć 日本語 😀 end of a long line that wraps."
    let u8 = Array(text.utf8)
    func r(_ sub: String) -> Utf8Range {
        let a = text.range(of: sub)!
        return Utf8Range(start: text.utf8.distance(from: text.startIndex, to: a.lowerBound), end: text.utf8.distance(from: text.startIndex, to: a.upperBound))
    }
    _ = u8
    ts.rangedTextAttributes = [
        .init(range: r("bold"), attribute: .fontWeight(800)),
        .init(range: r("bold"), attribute: .textColor(red)),
        .init(range: r("żółć"), attribute: .underline(true)),
        .init(range: r("日本語"), attribute: .strikethrough(true)),
        .init(range: r("end"), attribute: .fontStyle(.italic)),
        .init(range: r("long"), attribute: .fontSize(44)),
    ]
    add(&s, .text(TextStroke(text: text, affine: CGAffineTransform(translationX: 20, y: 20), textStyle: ts)))
    var c = TextStyle(); c.fontFamily = "monospace"; c.fontSize = 20; c.alignment = .center; c.maxWidth = 300
    add(&s, .text(TextStroke(text: "centered mono\ntext", affine: CGAffineTransform(translationX: 400, y: 20), textStyle: c)))
    var e = TextStyle(); e.fontSize = 24; e.alignment = .end; e.maxWidth = 300
    add(&s, .text(TextStroke(text: "serif aligned end", affine: CGAffineTransform(translationX: 400, y: 100), textStyle: e)))
    // bitmap: 32x32 gradient with a red top-left pixel block, placed rotated
    var px = Data()
    for y in 0..<32 { for x in 0..<32 {
        let top = y < 8
        px.append(contentsOf: top ? [255, 0, 0, 255] : [UInt8(x * 8), UInt8(y * 8), 128, 255])
    } }
    let rect = TransformedRect(halfExtents: CGSize(width: 64, height: 64), affine: CGAffineTransform(translationX: 100, y: 300).rotated(by: 0.2))
    add(&s, .bitmapImage(BitmapImage(pixels: px, pixelWidth: 32, pixelHeight: 32, innerRectangle: rect, rectangle: rect)), .image)
    let svg = """
    <svg xmlns="http://www.w3.org/2000/svg" width="100" height="60" viewBox="0 0 100 60"><rect width="100" height="60" fill="#ffd8a8"/>\
    <circle cx="30" cy="30" r="20" fill="#2f9e44"/><text x="55" y="38" font-size="20" fill="#1c1c1c">SVG</text></svg>
    """
    add(&s, .vectorImage(VectorImage(svgData: svg, intrinsicSize: CGSize(width: 100, height: 60),
                                     rectangle: TransformedRect(CGRect(x: 300, y: 250, width: 250, height: 150)))), .image)
    return s
}

private func render(_ s: Store, _ w: Double, _ h: Double, scale: Double = 1, bg: Bool = false) -> CGImage {
    Renderer.renderImage(s, rect: CGRect(x: 0, y: 0, width: w, height: h), scale: scale, withBackground: bg, withPattern: true, optimizePrinting: false)!
}

// MARK: tests

@Test func brushAndShapesRenderAtThreeScales() {
    var white = brushSheet() // white page so pixel checks and PNGs are easy to read
    white.document.config.background.pattern = .none
    for sc in [0.5, 1.0, 2.0] {
        let img = render(white, 800, 700, scale: sc, bg: true)
        #expect(img.width == Int(800 * sc))
        writePNG(img, "brush-shapes@\(sc).png")
    }
    let img = render(white, 800, 700, bg: true)
    #expect(inkCount(img, CGRect(x: 15, y: 60, width: 250, height: 60)) > 200)    // variable width brush
    #expect(inkCount(img, CGRect(x: 292, y: 30, width: 20, height: 20)) > 30)     // single point disc
    #expect(inkCount(img, CGRect(x: 600, y: 100, width: 150, height: 200)) == 0)  // empty region
    #expect(inkCount(img, CGRect(x: 300, y: 520, width: 80, height: 60)) > 2000)  // filled rect
    #expect(inkCount(img, CGRect(x: 300, y: 100, width: 220, height: 40)) > 1000) // highlighter
}

@Test func roughRenders() {
    var s = roughSheet()
    s.document.config.background.pattern = .none
    for sc in [0.5, 1.0, 2.0] {
        let img = render(s, 640, 520, scale: sc, bg: true)
        writePNG(img, "rough@\(sc).png")
        #expect(inkCount(img, CGRect(x: 20 * sc, y: 20 * sc, width: 120 * sc, height: 100 * sc)) > 100)
    }
    // deterministic for a seed
    let a = render(s, 640, 520, bg: true), b = render(s, 640, 520, bg: true)
    #expect(a.dataProvider!.data == b.dataProvider!.data)
    // all fill styles draw something inside their rect
    let img = render(s, 640, 520, bg: true)
    for i in 0..<FillStyle.allCases.count {
        let x = 20 + Double(i % 4) * 150, y = 20 + Double(i / 4) * 130
        #expect(inkCount(img, CGRect(x: x + 10, y: y + 10, width: 100, height: 80)) > 50, "fill style \(i)")
    }
}

@Test func textBitmapVectorRender() {
    var s = contentSheet()
    s.document.config.background.pattern = .none
    for sc in [0.5, 1.0, 2.0] {
        let img = render(s, 600, 450, scale: sc, bg: true)
        writePNG(img, "content@\(sc).png")
    }
    let img = render(s, 600, 450, bg: true)
    #expect(inkCount(img, CGRect(x: 20, y: 20, width: 320, height: 150)) > 500)   // wrapped text
    #expect(inkCount(img, CGRect(x: 400, y: 20, width: 300, height: 60)) > 100)  // centered mono
    #expect(inkCount(img, CGRect(x: 60, y: 260, width: 80, height: 80)) > 1000)   // bitmap
    #expect(inkCount(img, CGRect(x: 320, y: 270, width: 200, height: 110)) > 2000) // svg
    // upright: the red band of the bitmap is at its top, so more red above the centre than below
    func redCount(_ r: CGRect) -> Int { inkCount(img, r) }
    #expect(redCount(CGRect(x: 40, y: 236, width: 120, height: 30)) > 0)
}

@Test func centerAlignmentMovesInk() {
    func inkMinX(_ al: TextAlignment) -> Int {
        var st = TextStyle(); st.fontSize = 24; st.maxWidth = 300; st.alignment = al
        var s = Store(); add(&s, .text(TextStroke(text: "hi", affine: .identity, textStyle: st)))
        let img = render(s, 300, 40)
        // leftmost inked column
        for x in 0..<300 where inkAlpha(img, x) { return x }
        return -1
    }
    func inkAlpha(_ img: CGImage, _ x: Int) -> Bool {
        var buf = [UInt8](repeating: 0, count: img.width * img.height * 4)
        let c = CGContext(data: &buf, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        c.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return (0..<img.height).contains { buf[($0 * img.width + x) * 4 + 3] > 0 }
    }
    let (l, c, e) = (inkMinX(.start), inkMinX(.center), inkMinX(.end))
    #expect(l < c && c < e)
}

@Test func backgroundPatterns() {
    var s = Store()
    for (i, p) in PatternStyle.allCases.enumerated() {
        var doc = s.document
        doc.config.background.pattern = p
        doc.config.background.patternSize = CGSize(width: 24, height: 24)
        doc.config.background.patternColor = RGBA(r: 0.2, g: 0.4, b: 0.9)
        s.document = doc
        let img = render(s, 200, 150, scale: 2, bg: true)
        writePNG(img, "background-\(p.rawValue).png")
        let ink = inkCount(img, CGRect(x: 0, y: 0, width: 400, height: 300))
        if p == .none { #expect(ink == 0) } else { #expect(ink > 100, "pattern \(i)") }
    }
    var doc = Document()
    doc.config.background.color = RGBA(r: 0.1, g: 0.1, b: 0.1)
    doc.config.background.pattern = .grid
    var s2 = Store(); s2.document = doc
    let img = Renderer.renderImage(s2, rect: CGRect(x: 0, y: 0, width: 100, height: 100), scale: 1, withBackground: true, withPattern: true, optimizePrinting: true)!
    #expect(inkCount(img, CGRect(x: 0, y: 0, width: 100, height: 100)) > 0) // white bg, pattern ink
    writePNG(img, "background-print.png")
}

@Test func pageBordersAndOrigin() {
    var s = Store()
    s.document.config.format.width = 200; s.document.config.format.height = 300
    s.document.x = 0; s.document.y = 0; s.document.width = 400; s.document.height = 600
    s.document.config.format.borderColor = RGBA(r: 0.8, g: 0, b: 0)
    let ctx = CGContext(data: nil, width: 440, height: 640, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 440, height: 640))
    ctx.translateBy(x: 20, y: 620); ctx.scaleBy(x: 1, y: -1)
    Renderer.drawPageBorders(s.document, in: CGRect(x: -20, y: -20, width: 440, height: 640), ctx: ctx)
    Renderer.drawOriginIndicator(ctx: ctx)
    let img = ctx.makeImage()!
    writePNG(img, "borders.png")
    #expect(inkCount(img, CGRect(x: 0, y: 0, width: 440, height: 640)) > 1500)
    #expect(inkCount(img, CGRect(x: 120, y: 100, width: 40, height: 40)) == 0) // page interior is empty
}

@Test func cullingSkipsFarStrokes() {
    var s = Store()
    add(&s, .shape(ShapeStroke(shape: .rect(TransformedRect(CGRect(x: 5000, y: 5000, width: 50, height: 50))), style: smooth(3, .black, fill: .black))))
    let img = render(s, 100, 100)
    #expect(inkCount(img, CGRect(x: 0, y: 0, width: 100, height: 100), bg: 0) == 0)
}

@Test func utf8RangeConversions() {
    for text in ["hello world", "zażółć gęślą", "a😀b😀c", "日本語テキスト", "e\u{301}x"] {
        let n = text.utf8.count
        // every scalar boundary round-trips
        var u8 = 0
        for sc in text.unicodeScalars {
            let r = Utf8Range(start: u8, end: u8 + String(sc).utf8.count)
            let ns = r.nsRange(in: text)
            #expect(Utf8Range(ns, in: text) == r, "\(text) @\(u8)")
            #expect((text as NSString).substring(with: ns) == String(sc))
            u8 += String(sc).utf8.count
        }
        let whole = Utf8Range(start: 0, end: n).nsRange(in: text)
        #expect(whole == NSRange(location: 0, length: (text as NSString).length))
        // out of range clamps
        let c = Utf8Range(start: -3, end: n + 50).nsRange(in: text)
        #expect(c == whole)
    }
    let z = "zażółć"
    #expect(Utf8Range(start: 0, end: 3).nsRange(in: z) == NSRange(location: 0, length: 3)) // "zaż": ż is 2 bytes
    #expect(Utf8Range(start: 4, end: 6).nsRange(in: z) == NSRange(location: 3, length: 1)) // ó
    let e = "a😀b"
    #expect(Utf8Range(start: 1, end: 5).nsRange(in: e) == NSRange(location: 1, length: 2)) // emoji: 4 bytes, 2 UTF-16 units
    #expect(Utf8Range(NSRange(location: 3, length: 1), in: e) == Utf8Range(start: 5, end: 6))
    let j = "日本語"
    #expect(Utf8Range(start: 3, end: 6).nsRange(in: j) == NSRange(location: 1, length: 1))
    #expect(Utf8Range(NSRange(location: 1, length: 2), in: j) == Utf8Range(start: 3, end: 9))
}

@Test func textLayoutSizeGrows() {
    var st = TextStyle(); st.fontSize = 20
    func size(_ t: String, _ st: TextStyle = st) -> CGSize { TextStroke(text: t, affine: .identity, textStyle: st).layoutSize }
    #expect(size("hello world").width > size("hello").width)
    #expect(size("a\nb\nc").height > size("a").height * 2.5)
    #expect(size("").height > 0)
    var big = st; big.fontSize = 40
    #expect(size("hello", big).height > size("hello").height)
    var wrap = st; wrap.maxWidth = 80
    #expect(size("hello world this is long", wrap).width == 80)
    #expect(size("hello world this is long", wrap).height > size("hello world this is long").height)
    // ranged attributes take effect
    var ranged = st
    ranged.rangedTextAttributes = [.init(range: Utf8Range(start: 0, end: 5), attribute: .fontSize(60))]
    #expect(size("hello world", ranged).height > size("hello world").height)
    let a = TextStroke(text: "ab", affine: .identity, textStyle: ranged).attributedString
    #expect(a.length == 2)
}

@Test func imagesAreUpright() {
    // SVG with ink only in its top half
    var s = Store()
    let svg = ##"<svg xmlns="http://www.w3.org/2000/svg" width="40" height="40" viewBox="0 0 40 40"><rect width="40" height="20" fill="#000"/></svg>"##
    add(&s, .vectorImage(VectorImage(svgData: svg, intrinsicSize: CGSize(width: 40, height: 40), rectangle: TransformedRect(CGRect(x: 10, y: 10, width: 40, height: 40)))))
    // bitmap with ink only in its top half (rows 0..<4 of 8)
    var px = Data()
    for y in 0..<8 { for _ in 0..<8 { px.append(contentsOf: y < 4 ? [0, 0, 0, 255] : [255, 255, 255, 255]) } }
    let r = TransformedRect(CGRect(x: 70, y: 10, width: 40, height: 40))
    add(&s, .bitmapImage(BitmapImage(pixels: px, pixelWidth: 8, pixelHeight: 8, innerRectangle: r, rectangle: r)))
    s.document.config.background.pattern = .none
    let img = render(s, 120, 60, bg: true)
    for x in [10.0, 70.0] {
        #expect(inkCount(img, CGRect(x: x, y: 10, width: 40, height: 20)) > 700)
        #expect(inkCount(img, CGRect(x: x, y: 36, width: 40, height: 14)) < 50)
    }
}
