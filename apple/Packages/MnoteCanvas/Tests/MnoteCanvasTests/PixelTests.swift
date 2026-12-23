import CoreGraphics
import Foundation
import ImageIO
import Metal
import MnoteEngine
import Testing
import UniformTypeIdentifiers

@testable import MnoteCanvas

#if os(macOS)
    /// The canvas against the engine's own PNG export of the same document.
    /// Needs `tools/imgdiff` built: `CARGO_TARGET_DIR=build/imgdiff-target cargo build --release --manifest-path tools/imgdiff/Cargo.toml`.
    @Suite(.serialized) struct PixelTests {
        static let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../../..")
            .standardized
        static let output = root.appending(path: "build/pixels")
        static let size = (width: 400, height: 300)

        /// Dots are small: closer together, so that a missing one would fail the comparison.
        /// The engine renders isometric tiles through librsvg, which resamples a tile of fractional width:
        /// spacings 97 (grid) and 15 (dots) give widths of 168.01 and 25.98, almost even whole numbers. With the default 32 and a high
        /// contrast color the grid differs in about 1.5% of the pixels at zoom 1, from that resampling alone.
        static let spacing = [
            "lines": "[32,32]", "grid": "[32,32]", "dots": "[12,12]", "isometric_grid": "[97,97]",
            "isometric_dots": "[15,15]", "none": "[32,32]",
        ]

        static func config(pattern: String) -> String {
            """
            {"document":{"layout":"fixed_size",
             "format":{"width":400,"height":300,"show_borders":false,"show_origin_indicator":false},
             "background":{"color":{"r":0.98,"g":0.97,"b":0.9,"a":1},"pattern":"\(pattern)",
              "pattern_size":\(spacing[pattern]!),"pattern_color":{"r":0.1,"g":0.25,"b":0.6,"a":1}}}}
            """
        }

        /// The frame once nothing is left to render.
        private func settled(_ document: EngineDocument, zoom: Double) async throws -> Frame {
            document.setCamera(
                MnoteCamera(
                    offset_x: 0, offset_y: 0, zoom: zoom, scale_factor: 1, width: Double(Self.size.width) * zoom,
                    height: Double(Self.size.height) * zoom))
            // Zooming renders again 0.4 s after the last change.
            try await Task.sleep(for: .seconds(1))
            _ = try await document.handle.flush()
            var frame = try #require(document.frame())
            for _ in 0..<100 where frame.view.placeholder_count > 0 {
                try await Task.sleep(for: .milliseconds(50))
                frame = try #require(document.frame())
            }
            return frame
        }

        private func render(_ frame: any CanvasFrame, camera: CanvasCamera, width: Int, height: Int) throws -> [UInt8] {
            let renderer = try CanvasRenderer()
            renderer.setFrame(frame, camera: camera)
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: CanvasRenderer.colorPixelFormat, width: width, height: height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .shared
            let target = try #require(renderer.device.makeTexture(descriptor: d))
            repeat {
                let commands = try #require(renderer.encode(camera: camera, target: target))
                commands.commit()
                commands.waitUntilCompleted()
            } while renderer.hasPendingUploads
            var bgra = [UInt8](repeating: 0, count: width * height * 4)
            target.getBytes(&bgra, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
            for i in stride(from: 0, to: bgra.count, by: 4) { bgra.swapAt(i, i + 2) }
            return bgra
        }

        private func write(_ rgba: [UInt8], width: Int, height: Int, to url: URL) throws {
            let provider = try #require(CGDataProvider(data: Data(rgba) as CFData))
            let image = try #require(
                CGImage(
                    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                    provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let destination = try #require(
                CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, image, nil)
            try #require(CGImageDestinationFinalize(destination))
        }

        private func imgdiff(_ a: URL, _ b: URL, diff: URL) throws -> (passed: Bool, text: String) {
            let tool = Self.root.appending(path: "build/imgdiff-target/release/imgdiff")
            try #require(FileManager.default.isExecutableFile(atPath: tool.path), "build tools/imgdiff first")
            let process = Process()
            process.executableURL = tool
            process.arguments = [a.path, b.path, "--threshold", "0.5", "--out", diff.path]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return (process.terminationStatus == 0, text.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        private func compare(_ document: EngineDocument, name: String, zoom: Double) async throws -> [UInt8] {
            let prefs = """
                {"with_background":true,"with_pattern":true,"optimize_printing":false,"export_format":"png",
                 "bitmap_scalefactor":\(zoom),"page_order":"row_major","jpg_quality":85}
                """
            let frame = try await settled(document, zoom: zoom)
            let pages = try await document.handle.export(spec: .pages(prefsJson: prefs))
            try FileManager.default.createDirectory(at: Self.output, withIntermediateDirectories: true)
            let base = "\(name)@\(zoom)"
            let reference = Self.output.appending(path: "\(base)-engine.png")
            try #require(pages.first).write(to: reference)

            let width = Int(Double(Self.size.width) * zoom), height = Int(Double(Self.size.height) * zoom)
            let camera = CanvasCamera(zoom: zoom, size: [Double(width), Double(height)], scale: 1)
            let pixels = try render(frame, camera: camera, width: width, height: height)
            let ours = Self.output.appending(path: "\(base)-canvas.png")
            try write(pixels, width: width, height: height, to: ours)
            let result = try imgdiff(reference, ours, diff: Self.output.appending(path: "\(base)-diff.png"))
            print("pixels \(base): \(result.text)")
            #expect(result.passed, "\(base): \(result.text)")
            return pixels
        }

        @Test(arguments: ["none", "lines", "grid", "dots", "isometric_grid", "isometric_dots"], [1.0, 2.0])
        func pattern(_ pattern: String, zoom: Double) async throws {
            let document = try EngineDocument(configJSON: Self.config(pattern: pattern))
            let pixels = try await compare(document, name: "pattern-\(pattern)", zoom: zoom)
            // The comparison would be worthless if the pattern were invisible to it.
            let background = Array(pixels[(pixels.count / 2)..<(pixels.count / 2 + 4)])
            var marked = 0
            for i in stride(from: 0, to: pixels.count, by: 4) where abs(Int(pixels[i]) - 250) > 32 { marked += 1 }
            if pattern != "none" {
                #expect(Double(marked) > 0.005 * Double(pixels.count / 4), "\(marked) pixels, \(background)")
            }
        }

        /// `points` are document coordinates.
        private func stroke(
            _ document: EngineDocument, through points: [SIMD2<Double>], zoom: Double, steps: Int = 60, lift: Bool = true
        ) {
            var t = CanvasClock.now()
            var samples: [MnotePenSample] = []
            for (a, b) in zip(points, points.dropFirst()) {
                for i in 0..<steps {
                    let p = (a + (b - a) * (Double(i) / Double(steps))) * zoom
                    samples.append(
                        MnotePenSample(
                            time: t, x: p.x, y: p.y, pressure: 0.7, phase: samples.isEmpty ? .down : .move))
                    t += 0.008
                }
            }
            let last = points.last! * zoom
            if lift { samples.append(MnotePenSample(time: t, x: last.x, y: last.y, pressure: 0.7, phase: .up)) }
            document.push(samples)
        }

        private func brush(_ document: EngineDocument, style: String, color: String, width: Double) async throws {
            let json = try await document.handle.pensConfigJson()
            var pens = try #require(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            var brush = try #require(pens["brush_config"] as? [String: Any])
            brush["style"] = style
            var options = try #require(brush["\(style)_options"] as? [String: Any])
            options["stroke_width"] = width
            options["stroke_color"] = try JSONSerialization.jsonObject(with: Data(color.utf8))
            brush["\(style)_options"] = options
            pens["brush_config"] = brush
            let data = try JSONSerialization.data(withJSONObject: pens)
            _ = try document.handle.setPensConfigJson(json: String(decoding: data, as: UTF8.self))
        }

        /// Black ink, then a highlighter stroke crossing itself which is still being drawn: only then
        /// does a stroke consist of several overlapping images.
        private func highlighted(zoom: Double, steps: Int) async throws -> EngineDocument {
            let document = try EngineDocument(configJSON: Self.config(pattern: "grid"))
            document.setCamera(
                MnoteCamera(
                    offset_x: 0, offset_y: 0, zoom: zoom, scale_factor: 1, width: 400 * zoom, height: 300 * zoom))
            _ = document.handle.setPenStyle(style: .brush)
            try await brush(document, style: "solid", color: #"{"r":0,"g":0,"b":0,"a":1}"#, width: 6)
            stroke(document, through: [[40, 150], [360, 150]], zoom: zoom)
            try await brush(document, style: "marker", color: #"{"r":1,"g":0.8,"b":0,"a":1}"#, width: 30)
            stroke(
                document, through: [[60, 80], [340, 230], [340, 80], [60, 230]], zoom: zoom, steps: steps,
                lift: false)
            return document
        }

        private func checkGroup(_ document: EngineDocument, zoom: Double, name: String) async throws {
            let pixels = try await compare(document, name: name, zoom: zoom)
            let frame = try await settled(document, zoom: zoom)
            let multiplying = frame.images.filter { $0.blend == MnoteBlend_Multiply.rawValue }
            print("\(name)@\(zoom): \(multiplying.count) images in \(Set(multiplying.map(\.group)).count) group")
            #expect(multiplying.count > 1 && Set(multiplying.map(\.group)).count == 1)
            // Black ink stays black under the highlighter.
            let w = Int(400 * zoom)
            let at = (Int(150 * zoom) * w + Int(200 * zoom)) * 4
            #expect(pixels[at] < 40 && pixels[at + 1] < 40)
        }

        @Test(arguments: [1.0, 2.0])
        func highlighterMultipliesOnce(zoom: Double) async throws {
            // Few samples: the engine keeps one image per sample.
            let document = try await highlighted(zoom: zoom, steps: 6)
            try await checkGroup(document, zoom: zoom, name: "highlighter")
        }

        /// The engine merges every 32 live images with `Operator::Multiply`
        /// (`brushstroke.rs`, `gen_image_for_segment_chunks`), so a long highlighter stroke darkens
        /// towards red where its own segments overlap. The canvas shows what it is given.
        @Test func longLiveHighlighterStrokeKeepsItsColor() async throws {
            let document = try await highlighted(zoom: 1, steps: 60)
            let frame = try await settled(document, zoom: 1)
            var darkened = 0
            for image in frame.images where image.blend == MnoteBlend_Multiply.rawValue {
                let d = UnsafeBufferPointer(start: image.data, count: image.len)
                for i in stride(from: 0, to: d.count, by: 4) where d[i + 3] == 255 && d[i + 1] < 180 { darkened += 1 }
            }
            withKnownIssue("engine merges highlighter chunks with multiply") {
                #expect(darkened == 0, "\(darkened) pixels of the stroke images are darker than its color")
            }
        }
    }

    /// The overlay has no engine export to compare with, its geometry is checked directly.
    @Suite struct OverlayPixelTests {
        private nonisolated final class Buffers: @unchecked Sendable {
            let items: UnsafeMutableBufferPointer<MnoteOverlayItem>
            let path: UnsafeMutableBufferPointer<MnotePathElement>
            let dashes: UnsafeMutableBufferPointer<Double>
            init(_ items: [MnoteOverlayItem], _ path: [MnotePathElement], _ dashes: [Double]) {
                self.items = .allocate(capacity: items.count)
                _ = self.items.initialize(from: items)
                self.path = .allocate(capacity: path.count)
                _ = self.path.initialize(from: path)
                self.dashes = .allocate(capacity: dashes.count)
                _ = self.dashes.initialize(from: dashes)
            }
        }

        private func element(_ verb: UInt32, _ x: Double = 0, _ y: Double = 0) -> MnotePathElement {
            var e = MnotePathElement()
            e.verb = verb
            e.points.0 = x
            e.points.1 = y
            return e
        }

        private func rectangle(_ x: Double, _ y: Double, _ w: Double, _ h: Double) -> [MnotePathElement] {
            [
                element(MnotePathVerb_Move.rawValue, x, y), element(MnotePathVerb_Line.rawValue, x + w, y),
                element(MnotePathVerb_Line.rawValue, x + w, y + h), element(MnotePathVerb_Line.rawValue, x, y + h),
                element(MnotePathVerb_Close.rawValue),
            ]
        }

        @Test(arguments: [1.0, 2.0])
        func clipsAndDashes(zoom: Double) throws {
            var clip = MnoteOverlayItem()
            clip.kind = MnoteOverlayKind_ClipPush.rawValue
            (clip.path_start, clip.path_len) = (0, 5)
            var fill = MnoteOverlayItem()
            fill.kind = MnoteOverlayKind_Fill.rawValue
            fill.color = MnoteColor(r: 1, g: 0, b: 0, a: 1)
            (fill.path_start, fill.path_len) = (5, 5)
            var pop = MnoteOverlayItem()
            pop.kind = MnoteOverlayKind_ClipPop.rawValue
            var dashed = MnoteOverlayItem()
            dashed.kind = MnoteOverlayKind_Stroke.rawValue
            dashed.color = MnoteColor(r: 0, g: 0, b: 1, a: 1)
            dashed.stroke_width = 4
            (dashed.path_start, dashed.path_len) = (10, 2)
            (dashed.dash_start, dashed.dash_len) = (0, 2)
            dashed.miter_limit = 10
            let line = [element(MnotePathVerb_Move.rawValue, 10, 80), element(MnotePathVerb_Line.rawValue, 90, 80)]
            let buffers = Buffers(
                [clip, fill, pop, dashed], rectangle(20, 20, 30, 30) + rectangle(10, 10, 80, 50) + line, [10, 10])

            var view = MnoteFrameView()
            view.seq = 1
            view.page.doc_bounds = MnoteRect(x: 0, y: 0, width: 100, height: 100)
            view.page.background = MnoteColor(r: 1, g: 1, b: 1, a: 1)
            view.items = UnsafePointer(buffers.items.baseAddress)
            view.item_count = buffers.items.count
            view.path = UnsafePointer(buffers.path.baseAddress)
            view.path_count = buffers.path.count
            view.dashes = UnsafePointer(buffers.dashes.baseAddress)
            view.dash_count = 2

            let side = Int(100 * zoom)
            let camera = CanvasCamera(zoom: zoom, size: [Double(side), Double(side)], scale: 1)
            let renderer = try CanvasRenderer()
            renderer.setFrame(FakeFrame(view), camera: camera)
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: CanvasRenderer.colorPixelFormat, width: side, height: side, mipmapped: false)
            d.usage = .renderTarget
            d.storageMode = .shared
            let target = try #require(renderer.device.makeTexture(descriptor: d))
            let commands = try #require(renderer.encode(camera: camera, target: target))
            commands.commit()
            commands.waitUntilCompleted()
            var bgra = [UInt8](repeating: 0, count: side * side * 4)
            target.getBytes(&bgra, bytesPerRow: side * 4, from: MTLRegionMake2D(0, 0, side, side), mipmapLevel: 0)
            func rgb(_ x: Double, _ y: Double) -> [UInt8] {
                let i = (Int(y * zoom) * side + Int(x * zoom)) * 4
                return [bgra[i + 2], bgra[i + 1], bgra[i]]
            }
            #expect(rgb(35, 35) == [255, 0, 0], "inside the clip")
            #expect(rgb(15, 15) == [255, 255, 255], "clipped away")
            #expect(rgb(60, 35) == [255, 255, 255], "clipped away")
            #expect(rgb(15, 80) == [0, 0, 255], "dash")
            #expect(rgb(25, 80) == [255, 255, 255], "gap")
            #expect(rgb(35, 80) == [0, 0, 255], "dash")
            #expect(rgb(15, 84) == [255, 255, 255], "beside the line")
        }
    }
#endif
