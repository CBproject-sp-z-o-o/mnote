// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import Testing
@testable import MnoteCore

/// Decompresses with the system gzip, independent of our own implementation.
private func systemGunzip(_ data: Data) throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
    p.arguments = ["-dc"]
    let inp = Pipe(), out = Pipe()
    p.standardInput = inp
    p.standardOutput = out
    try p.run()
    // Write on a thread so a full pipe cannot deadlock against our read.
    let writer = Thread { inp.fileHandleForWriting.write(data); try? inp.fileHandleForWriting.close() }
    writer.start()
    let result = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    #expect(p.terminationStatus == 0)
    return result
}

private func systemGzip(_ data: Data) throws -> Data {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
    p.arguments = ["-c"]
    let inp = Pipe(), out = Pipe()
    p.standardInput = inp
    p.standardOutput = out
    try p.run()
    let writer = Thread { inp.fileHandleForWriting.write(data); try? inp.fileHandleForWriting.close() }
    writer.start()
    let result = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return result
}

private func json(_ data: Data) throws -> [String: Any] { try #require(JSONSerialization.jsonObject(with: data) as? [String: Any]) }

/// Deep compare with numeric tolerance; returns the path of the first difference.
private func firstDiff(_ a: Any?, _ b: Any?, path: String = "$", tol: Double = 0.0005) -> String? {
    switch (a, b) {
    case (let x as [String: Any], let y as [String: Any]):
        guard Set(x.keys) == Set(y.keys) else { return "\(path) keys \(Set(x.keys).symmetricDifference(y.keys))" }
        for k in x.keys { if let d = firstDiff(x[k], y[k], path: path + "." + k, tol: tol) { return d } }
        return nil
    case (let x as [Any], let y as [Any]):
        guard x.count == y.count else { return "\(path) count \(x.count) vs \(y.count)" }
        for i in x.indices { if let d = firstDiff(x[i], y[i], path: path + "[\(i)]", tol: tol) { return d } }
        return nil
    case (let x as String, let y as String): return x == y ? nil : "\(path) string differs"
    case (is NSNull, is NSNull): return nil
    case (let x as NSNumber, let y as NSNumber):
        if x.uint64Value > UInt64(Int64.max) || y.uint64Value > UInt64(Int64.max) { return x.uint64Value == y.uint64Value ? nil : "\(path) big int" }
        return abs(x.doubleValue - y.doubleValue) <= tol ? nil : "\(path) \(x) vs \(y)"
    default: return "\(path) type \(String(describing: a)) vs \(String(describing: b))"
    }
}

// MARK: Store comparison (tolerance 0.0005 on numbers)

private func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= 0.0005 }
private func close(_ a: CGPoint, _ b: CGPoint) -> Bool { close(a.x, b.x) && close(a.y, b.y) }
private func close(_ a: CGAffineTransform, _ b: CGAffineTransform) -> Bool {
    close(a.a, b.a) && close(a.b, b.b) && close(a.c, b.c) && close(a.d, b.d) && close(a.tx, b.tx) && close(a.ty, b.ty)
}
private func close(_ a: RGBA?, _ b: RGBA?) -> Bool {
    switch (a, b) { case (nil, nil): true; case (let a?, let b?): close(a.r, b.r) && close(a.g, b.g) && close(a.b, b.b) && close(a.a, b.a); default: false }
}
private func close(_ a: TransformedRect, _ b: TransformedRect) -> Bool {
    close(a.halfExtents.width, b.halfExtents.width) && close(a.halfExtents.height, b.halfExtents.height) && close(a.affine, b.affine)
}
private func close(_ a: Element, _ b: Element) -> Bool { close(a.pos, b.pos) && close(a.pressure, b.pressure) }

private func close(_ a: Style, _ b: Style) -> Bool {
    switch (a, b) {
    case (.smooth(let x), .smooth(let y)):
        return close(x.strokeWidth, y.strokeWidth) && close(x.strokeColor, y.strokeColor) && close(x.fillColor, y.fillColor)
            && x.pressureCurve == y.pressureCurve && x.lineStyle == y.lineStyle && x.lineCap == y.lineCap
    case (.rough(let x), .rough(let y)):
        return close(x.strokeWidth, y.strokeWidth) && close(x.strokeColor, y.strokeColor) && close(x.fillColor, y.fillColor)
            && x.fillStyle == y.fillStyle && close(x.hachureAngle, y.hachureAngle) && x.seed == y.seed
    case (.textured(let x), .textured(let y)):
        return close(x.strokeWidth, y.strokeWidth) && close(x.strokeColor, y.strokeColor) && close(x.density, y.density)
            && x.seed == y.seed && x.distribution == y.distribution && x.pressureCurve == y.pressureCurve
    default: return false
    }
}

private func close(_ a: Shape, _ b: Shape) -> Bool {
    switch (a, b) {
    case (.line(let a1, let a2), .line(let b1, let b2)): close(a1, b1) && close(a2, b2)
    case (.arrow(let a1, let a2), .arrow(let b1, let b2)): close(a1, b1) && close(a2, b2)
    case (.rect(let x), .rect(let y)): close(x, y)
    case (.ellipse(let r1, let t1), .ellipse(let r2, let t2)): close(r1.width, r2.width) && close(r1.height, r2.height) && close(t1, t2)
    case (.quadBez(let a1, let a2, let a3), .quadBez(let b1, let b2, let b3)): close(a1, b1) && close(a2, b2) && close(a3, b3)
    case (.cubBez(let a1, let a2, let a3, let a4), .cubBez(let b1, let b2, let b3, let b4)): close(a1, b1) && close(a2, b2) && close(a3, b3) && close(a4, b4)
    case (.polyline(let s1, let p1), .polyline(let s2, let p2)), (.polygon(let s1, let p1), .polygon(let s2, let p2)):
        close(s1, s2) && p1.count == p2.count && zip(p1, p2).allSatisfy { close($0, $1) }
    default: false
    }
}

private func close(_ a: Segment, _ b: Segment) -> Bool {
    switch (a, b) {
    case (.lineTo(let x), .lineTo(let y)): close(x, y)
    case (.quadBezTo(let c1, let x), .quadBezTo(let c2, let y)): close(c1, c2) && close(x, y)
    case (.cubBezTo(let a1, let a2, let x), .cubBezTo(let b1, let b2, let y)): close(a1, b1) && close(a2, b2) && close(x, y)
    default: false
    }
}

private func close(_ a: Stroke, _ b: Stroke) -> Bool {
    switch (a, b) {
    case (.brush(let x), .brush(let y)):
        return close(x.path.start, y.path.start) && x.path.segments.count == y.path.segments.count
            && zip(x.path.segments, y.path.segments).allSatisfy { close($0, $1) } && close(x.style, y.style)
    case (.shape(let x), .shape(let y)): return close(x.shape, y.shape) && close(x.style, y.style)
    case (.text(let x), .text(let y)):
        return x.text == y.text && close(x.affine, y.affine) && x.textStyle.fontFamily == y.textStyle.fontFamily
            && x.textStyle.fontSize == y.textStyle.fontSize && x.textStyle.fontWeight == y.textStyle.fontWeight
            && x.textStyle.fontStyle == y.textStyle.fontStyle && close(x.textStyle.color, y.textStyle.color)
            && x.textStyle.maxWidth == y.textStyle.maxWidth && x.textStyle.alignment == y.textStyle.alignment
            && x.textStyle.rangedTextAttributes.count == y.textStyle.rangedTextAttributes.count
            && zip(x.textStyle.rangedTextAttributes, y.textStyle.rangedTextAttributes).allSatisfy { $0.range == $1.range && $0.attribute == $1.attribute }
    case (.vectorImage(let x), .vectorImage(let y)):
        return x.svgData == y.svgData && close(x.intrinsicSize.width, y.intrinsicSize.width) && close(x.intrinsicSize.height, y.intrinsicSize.height) && close(x.rectangle, y.rectangle)
    case (.bitmapImage(let x), .bitmapImage(let y)):
        return x.pixels == y.pixels && x.pixelWidth == y.pixelWidth && x.pixelHeight == y.pixelHeight
            && close(x.innerRectangle, y.innerRectangle) && close(x.rectangle, y.rectangle)
    default: return false
    }
}

private func assertEqual(_ a: Store, _ b: Store, _ name: String) {
    #expect(a.strokes.slots.count == b.strokes.slots.count, "\(name) slot count")
    #expect(a.chrono.slots.count == b.chrono.slots.count, "\(name) chrono count")
    var bad = 0
    for (x, y) in zip(a.strokes.slots, b.strokes.slots) {
        if x.version != y.version { bad += 1; continue }
        switch (x.value, y.value) {
        case (nil, nil): break
        case (let s?, let t?): if !close(s, t) { bad += 1 }
        default: bad += 1
        }
    }
    #expect(bad == 0, "\(name): \(bad) differing stroke slots")
    #expect(zip(a.chrono.slots, b.chrono.slots).allSatisfy { $0.version == $1.version && $0.value == $1.value }, "\(name) chrono")
    #expect(a.chronoCounter == b.chronoCounter)
    let (d, e) = (a.document, b.document)
    #expect(close(d.x, e.x) && close(d.y, e.y) && close(d.width, e.width) && close(d.height, e.height), "\(name) doc bounds")
    #expect(d.config.layout == e.config.layout && d.config.background.pattern == e.config.background.pattern)
    #expect(close(d.config.format.width, e.config.format.width) && close(d.config.format.height, e.config.format.height))
    #expect(close(d.config.format.borderColor, e.config.format.borderColor) && close(d.config.background.color, e.config.background.color))
    #expect(close(a.camera.offset, b.camera.offset) && close(a.camera.zoom, b.camera.zoom) && a.camera.size == b.camera.size)
}

// MARK: Tests

@Suite struct RnoteFileTests {
    @Test func fixturesDecode() throws {
        #expect(Fixtures.all.count >= 6)
        for url in Fixtures.all {
            let raw = try Data(contentsOf: url)
            let store = try RnoteFile.decode(raw)
            let root = try json(systemGunzip(raw))
            let data = try #require(root["data"] as? [String: Any])
            let snap = (data["engine_snapshot"] ?? data["store_snapshot"]) as? [String: Any]
            let comps = try #require(snap?["stroke_components"] as? [[String: Any]])
            var expected: [String: Int] = [:]
            for c in comps { if let v = c["value"] as? [String: Any], let k = v.keys.first { expected[k, default: 0] += 1 } }

            var got: [String: Int] = [:]
            for k in store.strokes.keys {
                let name = switch store.strokes[k]! {
                case .brush: "brushstroke"
                case .shape: "shapestroke"
                case .text: "textstroke"
                case .vectorImage: "vectorimage"
                case .bitmapImage: "bitmapimage"
                }
                got[name, default: 0] += 1
            }
            #expect(got == expected, "\(url.lastPathComponent)")
            #expect(store.strokes.keys.count == expected.values.reduce(0, +))
            #expect(store.strokes.keys.count > 100)
            #expect(store.chrono.slots.count >= store.strokes.slots.count)
            #expect(store.drawOrder.count == store.strokes.keys.count)
        }
    }

    @Test func upgradedFixtureDetails() throws {
        let v5 = try RnoteFile.decode(Data(contentsOf: #require(Fixtures.all.first { $0.lastPathComponent.hasPrefix("v0-5-5") })))
        // nalgebra 3x3 transform -> 6-array: text stroke of the 0.5.x file sits at a sane position
        #expect(v5.camera.offset == CGPoint(x: -96, y: -96))
        // 0.5.8 flat path: first segment folded into start + lineTo
        if case .brush(let b) = v5.strokes[v5.strokes.keys[0]]! { #expect(!b.path.segments.isEmpty) }
        let v15 = try RnoteFile.decode(Data(contentsOf: #require(Fixtures.all.first { $0.lastPathComponent.hasPrefix("v0-15") })))
        let seeds = v15.strokes.keys.compactMap { k -> UInt64? in if case .shape(let s) = v15.strokes[k]!, case .rough(let r) = s.style { r.seed } else { nil } }
        #expect(seeds == [12126857806287394736])
    }

    @Test func roundTripStore() throws {
        for url in Fixtures.all {
            let a = try RnoteFile.decode(Data(contentsOf: url))
            let b = try RnoteFile.decode(RnoteFile.encode(a))
            assertEqual(a, b, url.lastPathComponent)
        }
    }

    @Test func jsonIdenticalToRnote() throws {
        let url = try #require(Fixtures.all.first { $0.lastPathComponent.hasPrefix("v0-15") })
        let raw = try Data(contentsOf: url)
        let original = try json(systemGunzip(raw))
        let reencoded = try json(systemGunzip(RnoteFile.encode(RnoteFile.decode(raw))))
        #expect(firstDiff(original, reencoded) == nil, "\(firstDiff(original, reencoded) ?? "")")
    }

    @Test func gzipInterop() throws {
        let payload = Data((0..<300_000).map { UInt8(truncatingIfNeeded: ($0 &* 31) ^ ($0 >> 7)) } + Array("hello hello hello".utf8))
        // ours -> system
        #expect(try systemGunzip(Gzip.compress(payload)) == payload)
        // system -> ours (with FNAME-less standard header), and empty input
        #expect(try Gzip.decompress(systemGzip(payload)) == payload)
        #expect(try Gzip.decompress(Gzip.compress(Data())) == Data())
        // multi-member
        let two = try systemGzip(Data("abc".utf8)) + systemGzip(Data("def".utf8))
        #expect(try Gzip.decompress(two) == Data("abcdef".utf8))
        #expect(throws: RnoteFileError.self) { try Gzip.decompress(Data("not gzip at all, really not".utf8)) }
    }

    @Test func gzipFnameHeader() throws {
        let payload = Data("named member".utf8)
        let ours = try Gzip.compress(payload)
        var named = Data(ours.prefix(10))
        named[3] = 8 // FNAME
        named.append(contentsOf: Array("file.json".utf8) + [0])
        named.append(ours.dropFirst(10))
        #expect(try Gzip.decompress(named) == payload)
    }

    @Test func syntheticStrokeKindsRoundTrip() throws {
        var s = Store()
        var rough = RoughOptions(); rough.seed = UInt64.max; rough.fillColor = RGBA(r: 1, g: 0, b: 0, a: 0.5)
        var tex = TexturedOptions(); tex.seed = 7
        var ts = TextStyle(); ts.maxWidth = 300
        ts.rangedTextAttributes = [.init(range: .init(start: 0, end: 2), attribute: .fontWeight(700)), .init(range: .init(start: 1, end: 2), attribute: .textColor(RGBA(r: 0, g: 1, b: 0)))]
        let shapes: [Shape] = [
            .line(start: CGPoint(x: 1, y: 2), end: CGPoint(x: 3, y: 4)), .arrow(start: .zero, tip: CGPoint(x: 9, y: 9)),
            .rect(TransformedRect(CGRect(x: 0, y: 0, width: 10, height: 20))),
            .ellipse(radii: CGSize(width: 4, height: 5), affine: CGAffineTransform(rotationAngle: 0.5)),
            .quadBez(start: .zero, cp: CGPoint(x: 1, y: 1), end: CGPoint(x: 2, y: 0)),
            .cubBez(start: .zero, cp1: CGPoint(x: 1, y: 1), cp2: CGPoint(x: 2, y: 1), end: CGPoint(x: 3, y: 0)),
            .polyline(start: .zero, path: [CGPoint(x: 1, y: 1), CGPoint(x: 2, y: 3)]), .polygon(start: .zero, path: [CGPoint(x: 5, y: 5)]),
        ]
        for (i, sh) in shapes.enumerated() { _ = s.insert(.shape(ShapeStroke(shape: sh, style: i % 2 == 0 ? .rough(rough) : .textured(tex))), layer: .document) }
        _ = s.insert(.text(TextStroke(text: "héllo", affine: CGAffineTransform(translationX: 5, y: 6), textStyle: ts)), layer: .highlighter)
        _ = s.insert(.brush(BrushStroke(path: PenPath(start: Element(pos: .zero), segments: [
            .quadBezTo(cp: CGPoint(x: 1, y: 1), end: Element(pos: CGPoint(x: 2, y: 2), pressure: 0.25)),
            .cubBezTo(cp1: CGPoint(x: 3, y: 3), cp2: CGPoint(x: 4, y: 4), end: Element(pos: CGPoint(x: 5, y: 5))),
        ]), style: .smooth(SmoothOptions()))), layer: .userLayer(3))
        _ = s.insert(.bitmapImage(BitmapImage(pixels: Data([1, 2, 3, 4]), pixelWidth: 1, pixelHeight: 1,
                                              innerRectangle: TransformedRect(CGRect(x: 0, y: 0, width: 2, height: 2)), rectangle: TransformedRect(CGRect(x: 5, y: 5, width: 2, height: 2)))), layer: .image)
        let back = try RnoteFile.decode(RnoteFile.encode(s))
        assertEqual(s, back, "synthetic")
        #expect(back.strokes.keys.count == shapes.count + 3)
    }
}
