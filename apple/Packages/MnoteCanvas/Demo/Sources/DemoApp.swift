import MnoteCanvas
import MnoteEngine
import SwiftUI
import UniformTypeIdentifiers

/// Driven by launch arguments only:
///   --file PATH     open a .rnote file
///   --zoom Z        zoom after opening
///   --replay N      replay N synthetic strokes
///   --bench         measure inking, then panning and zooming
///   --select        select everything, to show the overlay
///   --manipulate    select everything, then measure dragging, rotating and resizing it
///   --hud           debug overlay
///   --snapshot PATH write a PNG of the canvas
///   --out PATH      write the report there too
///   --quit          exit when done
///   --harness       (iOS) for the gesture tests, see `Harness.swift`
///   --quick         replay 8 strokes, report, leave full screen
///   --pan           with --quick: move a page edge quickly left and right instead
///   --fullscreen    (macOS) measure in a full screen window
struct Arguments {
    let all = CommandLine.arguments

    func value(_ name: String) -> String? {
        guard let i = all.firstIndex(of: name), i + 1 < all.count else { return nil }
        return all[i + 1]
    }
    func has(_ name: String) -> Bool { all.contains(name) }
}

@main
struct DemoApp: App {
    @State private var model = DemoModel()

    init() { EngineDocument.prewarm() }

    var body: some Scene {
        WindowGroup {
            Group {
                if let controller = model.controller {
                    #if os(iOS)
                        if Arguments().has("--harness"), let document = model.document {
                            Harness(controller: controller, document: document)
                        } else {
                            CanvasView(controller: controller).ignoresSafeArea()
                        }
                    #else
                        CanvasView(controller: controller).ignoresSafeArea()
                    #endif
                } else {
                    Text(model.status)
                }
            }
            .task { await model.run() }
            #if os(macOS)
                .frame(minWidth: 1200, maxWidth: .infinity, minHeight: 780, maxHeight: .infinity)
            #endif
        }
    }
}

@Observable
final class DemoModel {
    var controller: CanvasController?
    var status = "Opening"
    private(set) var document: EngineDocument?
    private var report = ""
    private let arguments = Arguments()

    private func log(_ line: String) {
        print(line)
        fflush(stdout)
        report += line + "\n"
        if let out = arguments.value("--out") {
            try? report.write(toFile: out, atomically: true, encoding: .utf8)
        }
    }

    func run() async {
        guard document == nil else { return }
        do {
            let started = CanvasClock.now()
            let document: EngineDocument
            if let path = arguments.value("--file") {
                document = try await EngineDocument.open(data: Data(contentsOf: URL(filePath: path)))
            } else {
                document = try EngineDocument()
            }
            self.document = document
            let controller = try CanvasController(source: document)
            controller.showsScrollIndicators = true
            controller.showsDebugOverlay = arguments.has("--hud")
            controller.onShortcut = { [weak document] key in _ = document?.handle.shortcut(key: key) }
            self.controller = controller
            Task {
                for await event in document.events {
                    switch event {
                    case .frameReady: controller.frameReady()
                    case .error(let message), .poisoned(let message): self.log("engine: \(message)")
                    case .stateChanged: break
                    }
                }
            }
            #if os(macOS)
                // Visible without taking the focus, else the display link is throttled.
                for window in NSApplication.shared.windows {
                    window.level = .floating
                    window.orderFrontRegardless()
                }
            #endif
            while !controller.isReady { try await Task.sleep(for: .milliseconds(5)) }
            #if os(macOS)
                if arguments.has("--fullscreen"), let window = NSApplication.shared.windows.first {
                    window.level = .normal
                    window.collectionBehavior.insert(.fullScreenPrimary)
                    NSApplication.shared.activate()
                    window.makeKeyAndOrderFront(nil)
                    window.toggleFullScreen(nil)
                    try await Task.sleep(for: .seconds(1.5))
                    log("full screen \(window.styleMask.contains(.fullScreen)) size \(window.frame.size)")
                }
            #endif
            log(String(format: "first frame %.0f ms after start", (CanvasClock.now() - started) * 1000))
            if let zoom = arguments.value("--zoom").flatMap(Double.init) {
                controller.setZoom(zoom, anchor: .zero)
            }
            try await Task.sleep(for: .seconds(1.5))
            log("camera offset \(controller.camera.offset) zoom \(controller.camera.zoom) size \(controller.camera.size)")

            if let strokes = arguments.value("--replay").flatMap(Int.init) {
                await EventReplayer.replay(.synthetic(strokes: strokes), into: controller)
                try await Task.sleep(for: .seconds(1))
                log("replayed \(strokes) strokes")
                log(controller.statistics.summary)
            }
            if arguments.has("--select") {
                _ = document.handle.selectAll()
                try await Task.sleep(for: .seconds(1))
            }
            if arguments.has("--manipulate") { try await manipulate(controller, document) }
            if arguments.has("--quick") {
                if arguments.has("--pan") {
                    controller.setZoom(3, anchor: .zero)
                    controller.resetStatistics()
                    for i in 0..<300 {
                        controller.scroll(by: [i / 20 % 2 == 0 ? 40 : -40, 0])
                        try await Task.sleep(for: .seconds(1.0 / 60))
                    }
                    log("== panning sideways\n" + controller.statistics.summary)
                } else {
                    controller.resetStatistics()
                    await EventReplayer.replay(.synthetic(strokes: 8), into: controller)
                    try await Task.sleep(for: .seconds(0.3))
                    log("== inking\n" + controller.statistics.summary)
                }
                #if os(macOS)
                    if let window = NSApplication.shared.windows.first, window.styleMask.contains(.fullScreen) {
                        window.toggleFullScreen(nil)
                        try await Task.sleep(for: .seconds(1))
                    }
                #endif
            }
            if arguments.has("--bench") { try await bench(controller) }
            if let path = arguments.value("--snapshot") {
                try snapshot(controller, to: URL(filePath: path))
                log("snapshot \(path)")
            }
            log("done")
            if arguments.has("--quit") { exit(0) }
        } catch {
            status = "\(error)"
            log("failed: \(error)")
            if arguments.has("--quit") { exit(1) }
        }
    }

    /// Drag, rotate and resize all strokes with the pen, as a user would with the selector.
    private func manipulate(_ controller: CanvasController, _ document: EngineDocument) async throws {
        _ = document.handle.setPenStyle(style: .selector)
        let started = CanvasClock.now()
        _ = document.handle.selectAll()
        _ = try await document.handle.flush()
        log(String(format: "select all %.0f ms", (CanvasClock.now() - started) * 1000))
        try await Task.sleep(for: .seconds(2))

        for name in ["drag", "rotate", "resize"] {
            func handles() -> SelectionHandles? {
                document.frame()?.withView { SelectionHandles($0, camera: controller.camera) }
            }
            // Bring the handle into view: the engine scrolls by itself when the pen leaves it.
            let middle = controller.camera.size / 2
            if name != "drag", let h = handles() {
                controller.scroll(by: (name == "rotate" ? h.rotate : h.bottomRight) - middle - [100, 0])
                try await Task.sleep(for: .seconds(2))
            }
            guard let h = handles() else {
                log("\(name): no selection handles")
                return
            }
            let from =
                name == "drag" ? SIMD2(h.inside.x - 100, middle.y) : name == "rotate" ? h.rotate : h.bottomRight
            var recording = PenRecording()
            let samples = 960
            for i in 0...samples + 1 {
                // Around a circle, twice.
                let a = Double(min(i, samples)) / Double(samples) * 4 * .pi
                let p = from + [sin(a) * 60, (cos(a) - 1) * 60]
                let phase =
                    i == 0 ? MnotePenPhase_Down : i > samples ? MnotePenPhase_Up : MnotePenPhase_Move
                recording.record(
                    [MnotePenSample(time_s: Double(i) / 240, x: p.x, y: p.y, pressure: 0.5, tilt_x: 0, tilt_y: 0,
                        phase: phase.rawValue, tool: MnoteTool_Mouse.rawValue, modifiers: 0)],
                    start: 0)
            }
            log("\(name): from \(from), \(Self.selection(document)) offset \(controller.camera.offset)")
            controller.resetStatistics()
            let begin = CanvasClock.now()
            // Where the selection is in the middle of the gesture.
            let probe = Task {
                try await Task.sleep(for: .seconds(1))
                log("\(name) midway: \(Self.selection(document))")
            }
            await EventReplayer.replay(recording, into: controller)
            _ = await probe.result
            _ = try await document.handle.flush()
            try await Task.sleep(for: .seconds(0.3))
            log(String(format: "== %@ (%.1f s)\n", name, CanvasClock.now() - begin) + controller.statistics.summary)
            try await Task.sleep(for: .seconds(2))
            log("\(name) done: \(Self.selection(document)) offset \(controller.camera.offset)")
        }
    }

    /// The selection rectangle in document coordinates, and the number of groups.
    private static func selection(_ document: EngineDocument) -> String {
        document.frame()?.withView { view in
            var best = "none"
            var area = 0.0
            for item in UnsafeBufferPointer(start: view.items, count: view.item_count)
            where item.kind == MnoteOverlayKind_Stroke.rawValue && item.path_len == 5 {
                let a = view.path[item.path_start].points, b = view.path[item.path_start + 2].points
                let (w, h) = (abs(b.0 - a.0), abs(b.1 - a.1))
                if w * h > area {
                    area = w * h
                    best = String(format: "selection %.0f,%.0f %.0fx%.0f", a.0, a.1, w, h)
                }
            }
            return "\(best), \(view.group_count) groups"
        } ?? "no frame"
    }

    private func bench(_ controller: CanvasController) async throws {
        // Drawing would drop the selection: with --select only the view moves.
        if !arguments.has("--select") {
            controller.resetStatistics()
            await EventReplayer.replay(.synthetic(strokes: 28), into: controller)
            try await Task.sleep(for: .seconds(0.5))
            log("== inking\n" + controller.statistics.summary)
        }

        controller.resetStatistics()
        var cpu = CanvasClock.now()
        // Pan like a trackpad, one step per display refresh.
        for i in 0..<600 {
            controller.scroll(by: [sin(Double(i) / 40) * 6, i < 300 ? 14 : -14])
            try await Task.sleep(for: .seconds(1.0 / 120))
        }
        log(String(format: "== panning (%.1f s)\n", CanvasClock.now() - cpu) + controller.statistics.summary)

        controller.resetStatistics()
        cpu = CanvasClock.now()
        for i in 0..<480 {
            controller.setZoom(1 + 0.6 * sin(Double(i) / 50))
            try await Task.sleep(for: .seconds(1.0 / 120))
        }
        log(String(format: "== zooming (%.1f s)\n", CanvasClock.now() - cpu) + controller.statistics.summary)

        controller.setZoom(1)
        try await Task.sleep(for: .seconds(2))
        controller.resetStatistics()
        let before = Self.processorTime()
        try await Task.sleep(for: .seconds(10))
        log(String(format: "== idle 10 s: process CPU %.1f ms, frames %d", (Self.processorTime() - before) * 1000,
            controller.statistics.frames))
    }

    private static func processorTime() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
        return seconds(usage.ru_utime) + seconds(usage.ru_stime)
    }

    private func snapshot(_ controller: CanvasController, to url: URL) throws {
        let camera = controller.camera
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: CanvasRenderer.colorPixelFormat, width: Int(camera.size.x * camera.scale),
            height: Int(camera.size.y * camera.scale), mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        guard let texture = controller.renderer.device.makeTexture(descriptor: descriptor) else { return }
        repeat {
            guard let commands = controller.renderer.encode(camera: camera, target: texture) else {
                usleep(1000)
                continue
            }
            commands.commit()
            commands.waitUntilCompleted()
        } while controller.renderer.hasPendingUploads
        let width = texture.width, height = texture.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        #if os(macOS)
            if texture.storageMode == .managed {
                let commands = controller.renderer.device.makeCommandQueue()!.makeCommandBuffer()!
                let blit = commands.makeBlitCommandEncoder()!
                blit.synchronize(resource: texture)
                blit.endEncoding()
                commands.commit()
                commands.waitUntilCompleted()
            }
        #endif
        texture.getBytes(&pixels, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard
            let context = CGContext(
                data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: info),
            let image = context.makeImage(),
            let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
    }
}
