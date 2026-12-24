import CoreGraphics
import Foundation
import Metal
@testable import MnoteCanvas
import MnoteEngine
import Testing

/// Overlay strokes built in Swift, one item each.
nonisolated final class StrokeFrame: @unchecked Sendable {
    struct Stroke {
        var points: [SIMD2<Double>]
        var width = 1.0
        /// 0 miter, 1 round, 2 bevel.
        var join: UInt32 = 0
        /// 0 butt, 1 round, 2 square.
        var cap: UInt32 = 0
        var miterLimit = 10.0
        var dashes: [Double] = []
        var dashOffset = 0.0
        var color = MnoteColor(r: 0, g: 0, b: 0, a: 1)
        var closed = false
    }

    let frame: FakeFrame
    private let items: UnsafeMutableBufferPointer<MnoteOverlayItem>
    private let path: UnsafeMutableBufferPointer<MnotePathElement>
    private let dashes: UnsafeMutableBufferPointer<Double>

    init(_ strokes: [Stroke], groups: Int = 0) {
        var items: [MnoteOverlayItem] = []
        var path: [MnotePathElement] = []
        var dashes: [Double] = []
        for stroke in strokes {
            var item = MnoteOverlayItem()
            item.kind = MnoteOverlayKind_Stroke.rawValue
            item.color = stroke.color
            item.stroke_width = stroke.width
            item.join = stroke.join
            item.cap = stroke.cap
            item.miter_limit = stroke.miterLimit
            item.dash_offset = stroke.dashOffset
            item.dash_start = dashes.count
            item.dash_len = stroke.dashes.count
            dashes += stroke.dashes
            item.path_start = path.count
            for (i, p) in stroke.points.enumerated() {
                var e = MnotePathElement()
                e.verb = (i == 0 ? MnotePathVerb_Move : MnotePathVerb_Line).rawValue
                e.points = (p.x, p.y, 0, 0, 0, 0)
                path.append(e)
            }
            if stroke.closed {
                var e = MnotePathElement()
                e.verb = MnotePathVerb_Close.rawValue
                path.append(e)
            }
            item.path_len = path.count - item.path_start
            items.append(item)
        }
        self.items = .allocate(capacity: items.count)
        _ = self.items.initialize(from: items)
        self.path = .allocate(capacity: path.count)
        _ = self.path.initialize(from: path)
        self.dashes = .allocate(capacity: max(dashes.count, 1))
        _ = self.dashes.initialize(from: dashes)
        var view = MnoteFrameView()
        view.seq = 1
        view.items = UnsafePointer(self.items.baseAddress)
        view.item_count = items.count
        view.path = UnsafePointer(self.path.baseAddress)
        view.path_count = path.count
        view.dashes = UnsafePointer(self.dashes.baseAddress)
        view.dash_count = dashes.count
        view.group_count = groups
        view.camera.zoom = 1
        frame = FakeFrame(view)
    }
}

/// The GPU strokes against CoreGraphics on shapes which real selections rarely have.
@Suite(.serialized) struct StrokeGeometryTests {
    static let size = SIMD2<Double>(400, 300)

    private func compare(
        _ strokes: [StrokeFrame.Stroke], zoom: Double = 1, offset: SIMD2<Double> = .zero, scale: Double = 2,
        renderer: CanvasRenderer? = nil, name: String, allowed: Double = 0.001
    ) throws {
        let stroke = StrokeFrame(strokes)
        let only = OverlayOnly(stroke.frame)
        let renderer = try renderer ?? CanvasRenderer()
        renderer.backgroundColor = [1, 1, 1, 1]
        let camera = CanvasCamera(offset: offset, zoom: zoom, size: Self.size, scale: scale)
        renderer.setFrame(only, camera: camera)
        let ours = try renderPixels(renderer, camera)
        let (w, h) = (Int(Self.size.x * scale), Int(Self.size.y * scale))
        var wanted = [UInt8](repeating: 255, count: w * h * 4)
        try wanted.withUnsafeMutableBytes { raw in
            let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let context = try #require(
                CGContext(
                    data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: OverlayRaster.space, bitmapInfo: info))
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: zoom * scale, y: -zoom * scale)
            context.translateBy(x: -offset.x / zoom, y: -offset.y / zoom)
            OverlayRaster.draw(only.view, in: context, grouped: true)
        }
        var differing = 0, inked = 0
        for i in stride(from: 0, to: wanted.count, by: 4) {
            if wanted[i] != 255 { inked += 1 }
            if abs(Int(ours[i]) - Int(wanted[i])) > 96 { differing += 1 }
        }
        let share = Double(differing) / Double(max(inked, 1))
        print("geometry \(name): \(differing) of \(inked) inked pixels differ (\(share * 100)%)")
        #expect(inked > 100, "the scene draws something")
        #expect(share <= allowed, "\(name)")
        withExtendedLifetime(stroke) {}
    }

    /// A polyline turning by `turn` degrees between two long arms.
    private func corner(_ turn: Double, join: UInt32, width: Double = 24, limit: Double = 10) -> StrokeFrame.Stroke {
        let angle = turn * .pi / 180
        let tip = SIMD2<Double>(250, 150)
        return .init(
            points: [tip - [150, 0], tip, tip + SIMD2(cos(angle), sin(angle)) * 100], width: width, join: join,
            miterLimit: limit)
    }

    @Test(arguments: [45.0, 90, 135, 150, 165, -135, -165], [UInt32(0), 1, 2])
    func joins(turn: Double, join: UInt32) throws {
        try compare([corner(turn, join: join)], name: "join \(join) turn \(turn)", allowed: 0.004)
    }

    /// Beyond the miter limit the join is bevelled.
    @Test func miterLimit() throws {
        try compare([corner(160, join: 0, limit: 4)], name: "miter limit", allowed: 0.004)
    }

    @Test(arguments: [UInt32(0), 1, 2], [UInt32(0), 2])
    func selfIntersectingPolygon(cap: UInt32, join: UInt32) throws {
        // A pentagram, then a bow tie, translucent so that double coverage would show.
        let star = (0..<5).map { i -> SIMD2<Double> in
            let a = Double(i * 2) * 2 * .pi / 5 - .pi / 2
            return SIMD2(cos(a), sin(a)) * 90 + [110, 150]
        }
        try compare(
            [
                .init(points: star, width: 9, join: join, cap: cap, color: MnoteColor(r: 0, g: 0, b: 0, a: 1), closed: true),
                .init(
                    points: [[230, 80], [370, 220], [370, 80], [230, 220]], width: 14, join: join, cap: cap,
                    closed: true),
            ], name: "self intersecting cap \(cap) join \(join)", allowed: 0.01)
    }

    @Test(arguments: [UInt32(0), 1, 2])
    func dashes(cap: UInt32) throws {
        try compare(
            [
                .init(points: [[20, 40], [380, 60]], width: 6, cap: cap, dashes: [18, 10]),
                .init(points: [[20, 90], [200, 100], [210, 250], [380, 260]], width: 8, cap: cap, dashes: [30, 14, 4, 14], dashOffset: 11),
                // An odd pattern repeats twice.
                .init(points: [[20, 280], [380, 280]], width: 4, cap: cap, dashes: [9]),
            ], name: "dashes cap \(cap)", allowed: 0.02)
    }

    /// The ends of the zoom range, far into the document.
    @Test(arguments: [CanvasCamera.zoomRange.lowerBound, CanvasCamera.zoomRange.upperBound])
    func extremeZoom(zoom: Double) throws {
        let at = SIMD2<Double>(3000, 5000)
        func p(_ x: Double, _ y: Double) -> SIMD2<Double> { at + SIMD2(x, y) / zoom }
        try compare(
            [
                .init(points: [p(40, 60), p(300, 90), p(120, 240)], width: 10 / zoom),
                .init(points: [p(60, 270), p(350, 200)], width: 6 / zoom, cap: 1, dashes: [20 / zoom, 12 / zoom]),
            ], zoom: zoom, offset: at * zoom, name: "zoom \(zoom)", allowed: 0.02)
    }

    /// The window moves to a display with another scale: the same renderer draws again.
    @Test func changingDisplayScale() throws {
        let renderer = try CanvasRenderer()
        let strokes = [corner(150, join: 0), StrokeFrame.Stroke(points: [[30, 30], [380, 280]], width: 5, dashes: [12, 8])]
        for scale in [2.0, 1, 3, 2] {
            try compare(strokes, scale: scale, renderer: renderer, name: "scale \(scale)", allowed: 0.02)
        }
    }
}
