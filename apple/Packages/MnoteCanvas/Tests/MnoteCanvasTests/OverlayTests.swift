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
    private let source: any CanvasFrame

    init(_ source: any CanvasFrame) {
        self.source = source
        var v = MnoteFrameView()
        v.seq = source.view.seq
        v.page.doc_bounds = MnoteRect(x: -10_000, y: -10_000, width: 30_000, height: 30_000)
        v.page.background = MnoteColor(r: 1, g: 1, b: 1, a: 1)
        v.page.format_width = 1000
        v.page.format_height = 1000
        v.items = source.view.items
        v.item_count = source.view.item_count
        v.path = source.view.path
        v.path_count = source.view.path_count
        v.dashes = source.view.dashes
        v.dash_count = source.view.dash_count
        v.rasters = source.view.rasters
        v.raster_count = source.view.raster_count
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
            document.push([MnotePenSample(time: t, x: p.x, y: p.y, phase: i == 0 ? .down : .move, tool: .mouse)])
            _ = try await document.handle.flush()
        }
        let frame = try await settled(document)
        try compare(frame, camera: CanvasCamera(offset: [frame.view.camera.offset_x, frame.view.camera.offset_y], size: size, scale: 2), name: "selecting")
    }
}
#endif
