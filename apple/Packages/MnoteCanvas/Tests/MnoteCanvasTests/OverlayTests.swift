#if os(macOS)
import CoreGraphics
import Foundation
import Metal
import MnoteEngine
import Testing
@testable import MnoteCanvas

/// The overlay of a frame of the engine, on a white page without anything else.
nonisolated final class OverlayOnly: CanvasFrame, @unchecked Sendable {
    let view: MnoteFrameView
    func withView<R>(_ body: (MnoteFrameView) throws -> R) rethrows -> R { try withExtendedLifetime(self) { try body(view) } }
    private let source: any CanvasFrame

    init(_ source: any CanvasFrame) {
        self.source = source
        let o = source.withView { $0 }
        var v = MnoteFrameView()
        v.seq = o.seq
        v.page.doc_bounds = MnoteRect(x: -10_000, y: -10_000, width: 30_000, height: 30_000)
        v.page.background = MnoteColor(r: 1, g: 1, b: 1, a: 1)
        v.page.format_width = 1000
        v.page.format_height = 1000
        v.items = o.items
        v.item_count = o.item_count
        v.path = o.path
        v.path_count = o.path_count
        v.dashes = o.dashes
        v.dash_count = o.dash_count
        v.rasters = o.rasters
        v.raster_count = o.raster_count
        v.groups = o.groups
        v.group_count = o.group_count
        view = v
    }
}

/// The GPU overlay against CoreGraphics drawing the same display list, on real selections of the engine.
@Suite(.serialized) struct EngineOverlayPixelTests {
    static let output = PixelTests.root.appending(path: "build/pixels")

    private func reference(_ view: MnoteFrameView, camera: CanvasCamera, grouped: Bool) throws -> [UInt8] {
        let (w, h) = (Int(camera.size.x * camera.scale), Int(camera.size.y * camera.scale))
        var pixels = [UInt8](repeating: 255, count: w * h * 4)
        try pixels.withUnsafeMutableBytes { raw in
            let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let context = try #require(
                CGContext(
                    data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: OverlayRaster.space, bitmapInfo: info))
            context.translateBy(x: 0, y: CGFloat(h))
            context.scaleBy(x: camera.zoom * camera.scale, y: -camera.zoom * camera.scale)
            context.translateBy(x: -camera.offset.x / camera.zoom, y: -camera.offset.y / camera.zoom)
            OverlayRaster.draw(view, in: context, grouped: grouped)
        }
        return pixels
    }

    /// The share of pixels off by more than 32 levels in some channel.
    private func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var n = 0
        for i in stride(from: 0, to: a.count, by: 4)
        where (0..<3).contains(where: { abs(Int(a[i + $0]) - Int(b[i + $0])) > 32 }) {
            n += 1
        }
        return Double(n) / Double(a.count / 4)
    }

    private func compare(_ frame: any CanvasFrame, camera: CanvasCamera, name: String) throws {
        let only = OverlayOnly(frame)
        let renderer = try CanvasRenderer()
        renderer.backgroundColor = [1, 1, 1, 1]
        renderer.setFrame(only, camera: camera)
        // The page draws its own shadow and nothing else.
        let ours = try renderPixels(renderer, camera)
        let wanted = try reference(only.view, camera: camera, grouped: true)
        let old = try reference(only.view, camera: camera, grouped: false)
        let inked = stride(from: 0, to: wanted.count, by: 4).reduce(0) { $0 + (wanted[$1] != 255 ? 1 : 0) }
        print(
            String(
                format: "overlay %@: %.4f%% differ from CoreGraphics by colour layers, %.4f%% from item by item, %d items, %d pixels inked",
                name, difference(ours, wanted) * 100, difference(ours, old) * 100, only.view.item_count, inked))
        #expect(inked > 1000, "the scene draws something")
        #expect(difference(ours, wanted) <= 0.005)
        try write(ours, wanted, camera: camera, name: name)
    }

    private func write(_ ours: [UInt8], _ wanted: [UInt8], camera: CanvasCamera, name: String) throws {
        let width = Int(camera.size.x * camera.scale), height = Int(camera.size.y * camera.scale)
        try FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
        for (suffix, pixels) in [("gpu", ours), ("cg", wanted)] {
            var rgba = pixels
            for i in stride(from: 0, to: rgba.count, by: 4) { rgba.swapAt(i, i + 2) }
            try PixelTests.writePNG(
                rgba, width: width, height: height, to: Self.output.appending(path: "overlay-\(name)-\(suffix).png"))
        }
    }

    private func document(_ name: String) async throws -> EngineDocument {
        let data = try Data(contentsOf: PixelTests.root.appending(path: "misc/file-tests/\(name).rnote"))
        return try await EngineDocument.open(data: data)
    }

    private func settled(_ document: EngineDocument) async throws -> Frame {
        _ = try await document.handle.flush()
        try await Task.sleep(for: .seconds(1))
        return try #require(document.frame())
    }

    @Test(arguments: [1.0, 2.5])
    func selection(zoom: Double) async throws {
        let document = try await document("v0-15-0-test")
        let size = SIMD2<Double>(900, 700)
        document.setCamera(
            MnoteCamera(offset_x: 0, offset_y: 0, zoom: zoom, scale_factor: 2, width: size.x, height: size.y))
        _ = document.handle.setPenStyle(style: .selector)
        _ = document.handle.selectAll()
        let frame = try await settled(document)
        let view = frame.view
        let camera = CanvasCamera(
            offset: [view.camera.offset_x, view.camera.offset_y], zoom: view.camera.zoom, size: size, scale: 2)
        try compare(frame, camera: camera, name: "selection@\(zoom)")
    }

    /// The dashed lasso while selecting.
    @Test func selecting() async throws {
        let document = try await document("v0-15-0-test")
        let size = SIMD2<Double>(900, 700)
        document.setCamera(MnoteCamera(offset_x: 0, offset_y: 0, zoom: 1, scale_factor: 2, width: size.x, height: size.y))
        _ = document.handle.setPenStyle(style: .selector)
        var t = CanvasClock.now()
        for (i, p) in [SIMD2<Double>(100, 100), [600, 130], [700, 500], [250, 620], [120, 400]].enumerated() {
            t += 0.01
            document.push([MnotePenSample(time: t, x: p.x, y: p.y, phase: i == 0 ? MnotePenPhase_Down : MnotePenPhase_Move, tool: MnoteTool_Mouse)])
            _ = try await document.handle.flush()
        }
        let frame = try await settled(document)
        try compare(frame, camera: CanvasCamera(offset: [frame.view.camera.offset_x, frame.view.camera.offset_y], size: size, scale: 2), name: "selecting")
    }

    /// Highlight groups, built once and moved by the shaders, against CoreGraphics drawing the same
    /// state item by item: while dragging, rotating and resizing.
    @Test func groups() async throws {
        let document = try await document("v0-15-0-test")
        let size = SIMD2<Double>(900, 700)
        document.setCamera(
            MnoteCamera(offset_x: -200, offset_y: -100, zoom: 0.5, scale_factor: 2, width: size.x, height: size.y))
        _ = document.handle.setOverlayGroups(enabled: true)
        _ = document.handle.setPenStyle(style: .selector)
        _ = document.handle.selectAll()
        var frame = try await settled(document)
        let camera = CanvasCamera(
            offset: [frame.view.camera.offset_x, frame.view.camera.offset_y], zoom: frame.view.camera.zoom, size: size,
            scale: 2)
        let renderer = try CanvasRenderer()
        renderer.backgroundColor = [1, 1, 1, 1]
        var t = CanvasClock.now()

        func check(_ name: String) async throws {
            frame = try await settled(document)
            #expect(frame.view.group_count == 1, "the highlight is a group")
            let only = OverlayOnly(frame)
            renderer.setFrame(only, camera: camera)
            let ours = try renderPixels(renderer, camera)
            _ = document.handle.setOverlayGroups(enabled: false)
            let flat = try await settled(document)
            #expect(flat.view.group_count == 0)
            let wanted = try reference(flat.view, camera: camera, grouped: true)
            _ = document.handle.setOverlayGroups(enabled: true)
            let inked = stride(from: 0, to: wanted.count, by: 4).reduce(0) { $0 + (wanted[$1] != 255 ? 1 : 0) }
            let share = difference(ours, wanted)
            print(String(format: "overlay group %@: %.4f%% differ, %d pixels inked", name, share * 100, inked))
            #expect(inked > 1000)
            #expect(share <= 0.005)
            try write(ours, wanted, camera: camera, name: "group-\(name)")
        }

        func pen(_ points: [SIMD2<Double>], up: Bool) async throws {
            for (i, p) in points.enumerated() {
                t += 0.01
                document.push([
                    MnotePenSample(
                        time: t, x: p.x, y: p.y, phase: i == 0 ? MnotePenPhase_Down : MnotePenPhase_Move,
                        tool: MnoteTool_Mouse)
                ])
                _ = try await document.handle.flush()
            }
            if up {
                t += 0.01
                let p = points[points.count - 1]
                document.push([MnotePenSample(time: t, x: p.x, y: p.y, phase: MnotePenPhase_Up, tool: MnoteTool_Mouse)])
                _ = try await document.handle.flush()
            }
        }

        try await check("still")
        let first = frame.groups[0].id

        var handles = try #require(SelectionHandles(frame.view, camera: camera))
        let inside = handles.inside
        try await pen([inside, inside + [40, 25], inside + [90, 60]], up: false)
        try await check("dragging")
        #expect(frame.groups[0].id == first, "dragging keeps the content")
        try await pen([], up: false)
        document.push([
            MnotePenSample(
                time: t + 0.01, x: inside.x + 90, y: inside.y + 60, phase: MnotePenPhase_Up, tool: MnoteTool_Mouse)
        ])
        t += 0.02

        handles = try #require(SelectionHandles(try await settled(document).view, camera: camera))
        try await pen([handles.rotate, handles.rotate + [-20, 90], handles.rotate + [-50, 140]], up: false)
        try await check("rotating")
        let turned = handles.rotate + [-50, 140]
        document.push([MnotePenSample(time: t + 0.01, x: turned.x, y: turned.y, phase: MnotePenPhase_Up, tool: MnoteTool_Mouse)])
        t += 0.02

        handles = try #require(SelectionHandles(try await settled(document).view, camera: camera))
        try await pen([handles.bottomRight, handles.bottomRight + [30, 30], handles.bottomRight + [80, 90]], up: false)
        try await check("resizing")
    }

    /// Only the transform changes while dragging: the group is built once.
    @Test func aGroupIsBuiltOnce() throws {
        let renderer = try CanvasRenderer()
        let camera = CanvasCamera(size: [200, 100], scale: 1)
        for i in 0..<5 {
            renderer.setFrame(OverlayLine(seq: UInt64(i + 1), group: 7, shift: [Double(i), 0]), camera: camera)
            _ = try renderPixels(renderer, camera)
        }
        #expect(renderer.overlayGroupsBuilt == 1)
        renderer.setFrame(OverlayLine(seq: 9, group: 8), camera: camera)
        _ = try renderPixels(renderer, camera)
        #expect(renderer.overlayGroupsBuilt == 2)
        // The id is gone: so is its geometry.
        renderer.setFrame(ImagesFrame(seq: 10, ids: []), camera: camera)
        _ = try renderPixels(renderer, camera)
        #expect(renderer.textureBytes == 0)
    }

    /// The same overlay at the origin and a million units away, as a group and item by item.
    @Test(arguments: [SIMD2<Double>(1_000_000, 1_000_000), [-4_000_000, 250_000]], [false, true])
    func farFromTheOrigin(far: SIMD2<Double>, grouped: Bool) throws {
        func pixels(_ origin: SIMD2<Double>) throws -> [UInt8] {
            let renderer = try CanvasRenderer()
            renderer.backgroundColor = [1, 1, 1, 1]
            let zoom = 6.0
            let camera = CanvasCamera(offset: origin * zoom, zoom: zoom, size: [200, 100], scale: 2)
            let frame = OverlayLine(seq: 1, group: grouped ? 3 : nil, origin: origin)
            renderer.setFrame(frame, camera: camera)
            return try renderPixels(renderer, camera)
        }
        let near = try pixels(.zero), there = try pixels(far)
        #expect(near.contains { $0 != 255 })
        let differing = stride(from: 0, to: near.count, by: 4).reduce(0) {
            $0 + (abs(Int(near[$1]) - Int(there[$1])) > 2 ? 1 : 0)
        }
        #expect(differing == 0)
    }
}
#endif
