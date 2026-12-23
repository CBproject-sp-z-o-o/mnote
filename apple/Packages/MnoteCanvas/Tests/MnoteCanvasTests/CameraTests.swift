import MnoteEngine
import Testing
import simd

@testable import MnoteCanvas

private func close(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Bool { simd_distance(a, b) < 1e-9 }

@Suite struct CameraTests {
    @Test(arguments: [0.2, 1.0, 2.5, 6.0])
    func roundTrips(zoom: Double) {
        let camera = CanvasCamera(offset: [-96, 340.5], zoom: zoom, size: [800, 600], scale: 2)
        let p = SIMD2(123.25, -45.5)
        #expect(close(camera.documentPoint(camera.surfacePoint(p)), p))
        #expect(close(camera.surfacePoint(camera.documentPoint(p)), p))
    }

    @Test(arguments: [0.05, 0.5, 1.7, 100])
    func zoomKeepsTheAnchor(target: Double) {
        var camera = CanvasCamera(offset: [40, 70], zoom: 1.3, size: [800, 600], scale: 2)
        let anchor = SIMD2(300.0, 200.0)
        let before = camera.documentPoint(anchor)
        camera.zoom(to: target, anchor: anchor)
        #expect(CanvasCamera.zoomRange.contains(camera.zoom))
        #expect(close(camera.documentPoint(anchor), before))
    }

    @Test func limitsFollowTheEngineAtAnyZoom() {
        var view = MnoteFrameView()
        view.page.doc_bounds = MnoteRect(x: 0, y: 0, width: 1000, height: 3000)
        view.camera = MnoteCamera(offset_x: 0, offset_y: 0, zoom: 1, scale_factor: 2, width: 800, height: 600)
        // FixedSize: 96 points around the document, maximum without the view.
        (view.offset_min_x, view.offset_min_y) = (-96, -96)
        (view.offset_max_x, view.offset_max_y) = (1096 - 800, 3096 - 600)
        let limits = ScrollLimits(view: view)
        let at1 = limits.range(zoom: 1, size: [800, 600])
        #expect(at1.low == [-96, -96] && at1.high == [296, 2496])
        let at2 = limits.range(zoom: 2, size: [800, 600])
        // The overshoot stays 96 points.
        #expect(at2.low == [-96, -96] && at2.high == [1296, 5496])
        // Smaller than the view: pinned to the lower limit.
        let small = limits.range(zoom: 0.2, size: [800, 600])
        #expect(small.high.x == small.low.x)
        var camera = CanvasCamera(offset: [-500, 9999], zoom: 1, size: [800, 600])
        limits.clamp(&camera)
        #expect(camera.offset == [-96, 2496])
    }

    @Test func revisionRules() {
        var sync = CameraSync()
        var results: [Bool] = []
        func adopt(_ revision: UInt64, _ host: UInt64) { results.append(sync.shouldAdopt(revision: revision, hostSequence: host)) }
        // The first frame always.
        adopt(1, 0)
        sync.lastSet = 5
        adopt(1, 5)
        // The engine moved before it saw our latest camera.
        adopt(2, 4)
        adopt(2, 4)
        // It moved again since.
        adopt(3, 4)
        adopt(3, 5)
        adopt(4, 5)
        #expect(results == [true, false, false, false, true, false, true])
    }
}

@Suite struct ControllerCameraTests {
    static func frame(seq: UInt64, offset: SIMD2<Double>, revision: UInt64, hostSeq: UInt64) -> FakeFrame {
        var view = MnoteFrameView()
        view.seq = seq
        view.camera = MnoteCamera(
            offset_x: offset.x, offset_y: offset.y, zoom: 1, scale_factor: 2, width: 800, height: 600)
        view.camera_revision = revision
        view.host_camera_seq = hostSeq
        view.page.doc_bounds = MnoteRect(x: 0, y: 0, width: 1000, height: 3000)
        view.page.format_width = 1000
        view.page.format_height = 1500
        view.offset_min_x = -96
        view.offset_min_y = -96
        view.offset_max_x = 296
        view.offset_max_y = 2496
        return FakeFrame(view)
    }

    @Test func adoptsSetsBackScrollsAndFits() throws {
        let source = FakeSource()
        let controller = try CanvasController(source: source)
        controller.resize([800, 600], scale: 2)
        #expect(source.state.withLock { $0.cameras.isEmpty }, "nothing is set before a frame")
        source.state.withLock { $0.frame = Self.frame(seq: 1, offset: [-20, -30], revision: 1, hostSeq: 0) }
        _ = controller.render(into: { nil }, targetTime: 0)
        #expect(controller.camera.offset == [-20, -30])
        #expect(source.state.withLock { $0.cameras.last?.offset_x } == -20)

        controller.scroll(by: [10, 5000])
        #expect(controller.camera.offset == [-10, 2496])
        controller.setZoom(100)
        #expect(controller.camera.zoom == 6)
        controller.fitWidth()
        #expect(abs(controller.camera.zoom - (800.0 - 32) / 1000) < 1e-9)
        #expect(source.state.withLock { $0.cameras.last?.zoom } == controller.camera.zoom)
    }
}
