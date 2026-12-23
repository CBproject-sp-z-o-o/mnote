import CoreGraphics
public import Metal
import QuartzCore
import MnoteEngine
import Synchronization
import os
import simd

private struct CameraUniform {
    var scale: SIMD2<Float>
    var translate: SIMD2<Float>
    var viewport: SIMD2<Float>
}

private struct ImageInstance {
    var origin, right, down: SIMD2<Float>
    var uvMin, uvMax: SIMD2<Float>
}

private struct PageUniform {
    var rect, background, patternColor, borderColor: SIMD4<Float>
    var patternPhase, patternSize, borderPhase, format: SIMD2<Float>
    var pixel, borderWidth: Float
    var pattern: UInt32
}

private struct ShapeUniform {
    var rect, color, params: SIMD4<Float>
}

private extension MnoteColor {
    nonisolated var simd: SIMD4<Float> { [r, g, b, a] }
}

/// Counters shared with completion handlers.
private nonisolated final class Completed: Sendable {
    let submission = Mutex<UInt64>(0)
    let gpuTime = Mutex<Double>(0)
}

/// Draws frames of the engine for a camera. Independent of views, used by the pixel tests as well.
public final class CanvasRenderer {
    public nonisolated static let colorPixelFormat: MTLPixelFormat = .bgra8Unorm
    static let maxInFlight = 3

    private struct DrawImage {
        var id: UInt64
        var instance: ImageInstance
        var bounds: DocumentRect
        var texture: any MTLTexture
    }

    /// An image of a frame, kept to show a stroke until its new images are uploaded.
    private struct Placed {
        var id: UInt64
        var quad: [SIMD2<Double>]
    }

    private struct Batch {
        var texture: any MTLTexture
        var start: Int
        var count: Int
    }

    private enum Command {
        case images(Batch, multiply: Bool)
        /// A stroke of several highlighter images, composited among themselves first.
        case group([Batch], bounds: DocumentRect)
    }

    public let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let over, multiply, page, shape: any MTLRenderPipelineState
    let cache: TextureCache

    private var frame: (any CanvasFrame)?
    private var generation: UInt64 = 0
    private var uploads: [Int] = []
    private var drawListValid = false
    private var commands: [Command] = []
    private var instances: (any MTLBuffer)?
    private var anchor = SIMD2<Double>.zero
    private var shown: [UInt64: [Placed]] = [:]

    private var submitted: UInt64 = 0
    private let completed = Completed()
    private var staging: [(any MTLBuffer)?] = Array(repeating: nil, count: maxInFlight)
    private var scratch: [any MTLTexture] = []
    private var overlay = Overlay()

    /// The overlay on screen is from before the view moved: draw again.
    private(set) var overlayDeferred = false

    private struct Overlay {
        var cost = 0.0
        var cameraOffset = SIMD2<Double>.zero
        var cameraZoom = 0.0
        var cameraMoved = 0.0
        var textures: [(any MTLTexture)?] = Array(repeating: nil, count: maxInFlight)
        var index = 0
        var seq: UInt64 = 0
        var scale = 0.0
        var region: DocumentRect?
        var size = SIMD2<Int>.zero
        var bytes = 0
    }

    /// Shown around the document.
    public var backgroundColor = SIMD4<Double>(0.88, 0.88, 0.89, 1)
    public var showsScrollIndicators = false
    /// Bytes of textures uploaded per display frame.
    public var uploadBudget = 16 << 20
    var uploadSeconds = 0.003

    public private(set) var lastUploadedImages = 0
    public var textureBytes: Int { cache.usedBytes + overlay.bytes }
    public var evictions: Int { cache.evictions }
    public var hasPendingUploads: Bool { !uploads.isEmpty }
    public var lastGPUTime: Double { completed.gpuTime.withLock { $0 } }

    public static var defaultBudget: Int {
        #if os(macOS)
            768 << 20
        #else
            384 << 20
        #endif
    }

    public init(device: (any MTLDevice)? = nil, textureBudget: Int = CanvasRenderer.defaultBudget) throws {
        guard let device = device ?? MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw CanvasError.noMetal
        }
        self.device = device
        self.queue = queue
        cache = TextureCache(device: device, budget: textureBudget)

        let library = try device.makeLibrary(source: shaderSource, options: nil)
        func pipeline(_ vertex: String, _ fragment: String, source: MTLBlendFactor) throws
            -> any MTLRenderPipelineState
        {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = library.makeFunction(name: fragment)
            let c = d.colorAttachments[0]!
            c.pixelFormat = Self.colorPixelFormat
            c.isBlendingEnabled = true
            // Premultiplied. Multiply onto an opaque destination is src * dst + dst * (1 - src.a).
            c.sourceRGBBlendFactor = source
            c.destinationRGBBlendFactor = .oneMinusSourceAlpha
            c.sourceAlphaBlendFactor = .one
            c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            return try device.makeRenderPipelineState(descriptor: d)
        }
        over = try pipeline("imageVertex", "imageFragment", source: .one)
        multiply = try pipeline("imageVertex", "imageFragment", source: .destinationColor)
        page = try pipeline("pageVertex", "pageFragment", source: .one)
        shape = try pipeline("shapeVertex", "shapeFragment", source: .one)
    }

    // MARK: frames

    public func setFrame(_ frame: any CanvasFrame, camera: CanvasCamera) {
        self.frame = frame
        generation += 1
        drawListValid = false

        let view = frame.view
        let images = UnsafeBufferPointer(start: view.images, count: view.image_count)
        let viewport = camera.viewport
        var visible: [Int] = [], rest: [Int] = []
        for i in images.indices where !cache.contains(images[i].id) {
            let b = Self.bounds(images[i].quad)
            let inside = !b.intersection(viewport).isEmpty
            if inside { visible.append(i) } else { rest.append(i) }
        }
        // Taken from the end.
        uploads = rest.reversed() + visible.reversed()
    }

    public func removeAll() {
        frame = nil
        uploads = []
        commands = []
        shown = [:]
        instances = nil
        cache.removeAll()
    }

    private static func corners(_ q: (Double, Double, Double, Double, Double, Double, Double, Double)) -> [SIMD2<Double>]
    {
        [[q.0, q.1], [q.2, q.3], [q.4, q.5], [q.6, q.7]]
    }

    private static func bounds(_ quad: (Double, Double, Double, Double, Double, Double, Double, Double)) -> DocumentRect
    {
        let c = corners(quad)
        return DocumentRect(
            min: simd_min(simd_min(c[0], c[1]), simd_min(c[2], c[3])),
            max: simd_max(simd_max(c[0], c[1]), simd_max(c[2], c[3])))
    }

    private func draw(_ id: UInt64, quad: [SIMD2<Double>], entry: TextureCache.Entry) -> DrawImage {
        let size = SIMD2<Float>(Float(entry.texture.width), Float(entry.texture.height))
        let o = SIMD2<Float>(Float(entry.origin.x), Float(entry.origin.y))
        let s = SIMD2<Float>(Float(entry.size.x), Float(entry.size.y))
        let instance = ImageInstance(
            origin: SIMD2<Float>(quad[0] - anchor), right: SIMD2<Float>(quad[1] - quad[0]),
            down: SIMD2<Float>(quad[3] - quad[0]), uvMin: o / size, uvMax: (o + s) / size)
        let bounds = DocumentRect(
            min: simd_min(simd_min(quad[0], quad[1]), simd_min(quad[2], quad[3])),
            max: simd_max(simd_max(quad[0], quad[1]), simd_max(quad[2], quad[3])))
        return DrawImage(id: id, instance: instance, bounds: bounds, texture: entry.texture)
    }

    private func buildDrawList() {
        drawListValid = true
        commands = []
        instances = nil
        guard let view = frame?.view else { return }
        let images = UnsafeBufferPointer(start: view.images, count: view.image_count)
        anchor = [view.page.doc_bounds.x, view.page.doc_bounds.y]

        var data: [ImageInstance] = []
        data.reserveCapacity(images.count)
        var batch: Batch?
        var batchMultiplies = false
        var nowShown: [UInt64: [Placed]] = [:]
        nowShown.reserveCapacity(shown.count)

        func flush() {
            if let b = batch { commands.append(.images(b, multiply: batchMultiplies)) }
            batch = nil
        }

        var i = 0
        while i < images.count {
            var end = i + 1
            while end < images.count, images[end].group == images[i].group { end += 1 }
            let group = images[i].group
            let multiplies = images[i].blend == MnoteBlend_Multiply.rawValue

            var draws: [DrawImage] = []
            var placed: [Placed] = []
            var complete = true
            for k in i..<end {
                let quad = Self.corners(images[k].quad)
                if let entry = cache.use(images[k].id, generation: generation) {
                    draws.append(draw(images[k].id, quad: quad, entry: entry))
                    placed.append(Placed(id: images[k].id, quad: quad))
                } else {
                    complete = false
                }
            }
            // Keep showing what the stroke looked like until all its new images are there.
            if !complete, let old = shown[group] {
                let previous = old.compactMap { p in
                    cache.use(p.id, generation: generation).map { draw(p.id, quad: p.quad, entry: $0) }
                }
                if previous.count == old.count {
                    draws = previous
                    placed = old
                    complete = true
                }
            }
            if complete { nowShown[group] = placed }
            i = end
            guard !draws.isEmpty else { continue }

            if multiplies && draws.count > 1 {
                flush()
                var batches: [Batch] = []
                var bounds = draws[0].bounds
                for d in draws {
                    bounds = bounds.union(d.bounds)
                    if let last = batches.indices.last, batches[last].texture === d.texture {
                        batches[last].count += 1
                    } else {
                        batches.append(Batch(texture: d.texture, start: data.count, count: 1))
                    }
                    data.append(d.instance)
                }
                commands.append(.group(batches, bounds: bounds))
            } else {
                for d in draws {
                    if batch != nil, batch!.texture === d.texture, batchMultiplies == multiplies {
                        batch!.count += 1
                    } else {
                        flush()
                        batch = Batch(texture: d.texture, start: data.count, count: 1)
                        batchMultiplies = multiplies
                    }
                    data.append(d.instance)
                }
            }
        }
        flush()
        shown = nowShown
        if !data.isEmpty {
            instances = data.withUnsafeBytes {
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
        }
    }

    // MARK: uploads

    private func encodeUploads(_ commandBuffer: any MTLCommandBuffer) {
        lastUploadedImages = 0
        guard !uploads.isEmpty, let view = frame?.view else { return }
        let state = signposter.beginInterval("upload")
        defer { signposter.endInterval("upload", state) }

        let slot = Int(submitted % UInt64(Self.maxInFlight))
        let images = UnsafeBufferPointer(start: view.images, count: view.image_count)
        // At least one image per frame, whatever its size.
        let first = uploads.last.map { Int(images[$0].width) * Int(images[$0].height) * 4 } ?? 0
        let capacity = max(uploadBudget, first)
        if staging[slot].map({ $0.length < capacity }) ?? true {
            staging[slot] = device.makeBuffer(length: capacity, options: .storageModeShared)
        }
        guard let buffer = staging[slot], let blit = commandBuffer.makeBlitCommandEncoder() else { return }
        defer { blit.endEncoding() }

        var offset = 0
        let deadline = CanvasClock.now() + uploadSeconds
        while let i = uploads.last {
            let image = images[i]
            let bytes = Int(image.width) * Int(image.height) * 4
            if offset + bytes > buffer.length { break }
            if lastUploadedImages > 0 && CanvasClock.now() > deadline { break }
            uploads.removeLast()
            guard image.len >= bytes, let data = image.data else { continue }
            let request = TextureCache.Request(
                id: image.id, width: Int(image.width), height: Int(image.height), bytes: data)
            if cache.upload(
                request, staging: buffer, offset: offset, blit: blit, generation: generation,
                submission: submitted + 1)
            {
                offset += (bytes + 255) & ~255
                lastUploadedImages += 1
                drawListValid = false
            }
        }
    }

    // MARK: rendering

    /// Encode a picture of the current frame into `target`. The caller presents and commits.
    /// Nil while too many command buffers are in flight.
    public func encode(camera: CanvasCamera, target: any MTLTexture) -> (any MTLCommandBuffer)? {
        let done = completed.submission.withLock { $0 }
        guard submitted - done < Self.maxInFlight, let commandBuffer = queue.makeCommandBuffer() else { return nil }
        cache.reclaim(completed: done)
        encodeUploads(commandBuffer)
        if !drawListValid { buildDrawList() }

        let state = signposter.beginInterval("encode")
        defer { signposter.endInterval("encode", state) }

        let viewport = SIMD2<Float>(Float(target.width), Float(target.height))
        let z = camera.zoom * camera.scale
        var uniform = CameraUniform(
            scale: SIMD2(repeating: Float(z)), translate: SIMD2<Float>((anchor * camera.zoom - camera.offset) * camera.scale),
            viewport: viewport)

        let groups = encodeGroups(commandBuffer, uniform: uniform, camera: camera, target: target)

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let bg = backgroundColor
        pass.colorAttachments[0].clearColor = MTLClearColor(red: bg.x, green: bg.y, blue: bg.z, alpha: bg.w)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return nil }

        if let view = frame?.view {
            let doc = DocumentRect(view.page.doc_bounds)
            func pixels(_ p: SIMD2<Double>) -> SIMD2<Double> { (p * camera.zoom - camera.offset) * camera.scale }
            let lo = pixels(doc.min), hi = pixels(doc.max)

            // Shadow: offset 4, blur 12 in document units, as rnote.
            draw(
                ShapeUniform(
                    rect: [Float(lo.x + 4 * z), Float(lo.y + 4 * z), Float(hi.x + 4 * z), Float(hi.y + 4 * z)],
                    color: [0, 0, 0, 0.35], params: [1, 0, Float(max(6 * z, 0.5)), 0]),
                &uniform, encoder)
            drawPage(view, camera: camera, &uniform, encoder)

            // Strokes are clipped to the document.
            let sx = Int(max(0, min(lo.x.rounded(), Double(target.width))))
            let sy = Int(max(0, min(lo.y.rounded(), Double(target.height))))
            let ex = Int(max(0, min(hi.x.rounded(), Double(target.width))))
            let ey = Int(max(0, min(hi.y.rounded(), Double(target.height))))
            if ex > sx && ey > sy {
                encoder.setScissorRect(MTLScissorRect(x: sx, y: sy, width: ex - sx, height: ey - sy))
                for r in UnsafeBufferPointer(start: view.placeholders, count: view.placeholder_count) {
                    let a = pixels([r.x, r.y]), b = pixels([r.x + r.width, r.y + r.height])
                    draw(
                        ShapeUniform(
                            rect: [Float(a.x), Float(a.y), Float(b.x), Float(b.y)],
                            color: [0xf6 / 255, 0xf5 / 255, 0xf4 / 255, 0.13], params: [0, 0, 0, 0]),
                        &uniform, encoder)
                }
                drawImages(encoder, uniform: &uniform, groups: groups, viewport: viewport)
                encoder.setScissorRect(MTLScissorRect(x: 0, y: 0, width: target.width, height: target.height))
            }

            if view.page.show_origin_indicator {
                // 17 points wide at every zoom, GNOME green.
                let center = pixels(.zero)
                let half = 7.75 * camera.scale
                draw(
                    ShapeUniform(
                        rect: [
                            Float(center.x - half), Float(center.y - half), Float(center.x + half),
                            Float(center.y + half),
                        ], color: [0x26 / 255, 0xa2 / 255, 0x69 / 255, 1],
                        params: [2, Float(0.75 * camera.scale), 0, 0]),
                    &uniform, encoder)
            }
            drawOverlay(view, camera: camera, uniform: &uniform, encoder: encoder)
            if showsScrollIndicators { drawScrollIndicators(view, camera: camera, &uniform, encoder) }
        }
        encoder.endEncoding()

        submitted += 1
        let number = submitted
        let completed = completed
        commandBuffer.addCompletedHandler { @Sendable buffer in
            completed.gpuTime.withLock { $0 = buffer.gpuEndTime - buffer.gpuStartTime }
            completed.submission.withLock { $0 = max($0, number) }
        }
        return commandBuffer
    }

    private func draw(_ shapeUniform: ShapeUniform, _ camera: inout CameraUniform, _ encoder: any MTLRenderCommandEncoder) {
        var s = shapeUniform
        encoder.setRenderPipelineState(shape)
        encoder.setVertexBytes(&s, length: MemoryLayout<ShapeUniform>.stride, index: 0)
        encoder.setVertexBytes(&camera, length: MemoryLayout<CameraUniform>.stride, index: 1)
        encoder.setFragmentBytes(&s, length: MemoryLayout<ShapeUniform>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    private func drawPage(
        _ view: MnoteFrameView, camera: CanvasCamera, _ uniform: inout CameraUniform,
        _ encoder: any MTLRenderCommandEncoder
    ) {
        let p = view.page
        let doc = DocumentRect(p.doc_bounds)
        func phase(_ period: SIMD2<Double>) -> SIMD2<Float> {
            guard period.x > 0, period.y > 0 else { return .zero }
            return SIMD2<Float>(anchor - period * (anchor / period).rounded(.down))
        }
        var size = SIMD2<Double>(max(p.pattern_width, 1), max(p.pattern_height, 1))
        // The isometric patterns repeat every sqrt(3) spacings horizontally.
        let period = p.pattern >= 4 ? SIMD2(size.y * 3.0.squareRoot(), size.y) : size
        if p.pattern >= 4 { size = [size.y, size.y] }
        let format = SIMD2<Double>(max(p.format_width, 1), max(p.format_height, 1))
        var page = PageUniform(
            rect: [
                Float(doc.min.x - anchor.x), Float(doc.min.y - anchor.y), Float(doc.max.x - anchor.x),
                Float(doc.max.y - anchor.y),
            ],
            background: p.background.simd, patternColor: p.pattern_color.simd, borderColor: p.border_color.simd,
            patternPhase: phase(period), patternSize: SIMD2<Float>(size), borderPhase: phase(format),
            format: SIMD2<Float>(format), pixel: Float(1 / (camera.zoom * camera.scale)),
            // One point wide at every zoom.
            borderWidth: p.show_borders ? Float(1 / camera.zoom) : 0, pattern: p.pattern)
        encoder.setRenderPipelineState(self.page)
        encoder.setVertexBytes(&page, length: MemoryLayout<PageUniform>.stride, index: 0)
        encoder.setVertexBytes(&uniform, length: MemoryLayout<CameraUniform>.stride, index: 1)
        encoder.setFragmentBytes(&page, length: MemoryLayout<PageUniform>.stride, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    private func drawBatch(_ batch: Batch, _ encoder: any MTLRenderCommandEncoder) {
        guard let instances else { return }
        encoder.setVertexBuffer(instances, offset: batch.start * MemoryLayout<ImageInstance>.stride, index: 0)
        encoder.setFragmentTexture(batch.texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: batch.count)
    }

    private func drawQuad(
        _ instance: ImageInstance, texture: any MTLTexture, _ camera: inout CameraUniform,
        _ encoder: any MTLRenderCommandEncoder
    ) {
        var instance = instance
        encoder.setVertexBytes(&instance, length: MemoryLayout<ImageInstance>.stride, index: 0)
        encoder.setVertexBytes(&camera, length: MemoryLayout<CameraUniform>.stride, index: 1)
        encoder.setFragmentTexture(texture, index: 0)
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
    }

    private struct GroupQuad {
        var texture: any MTLTexture
        /// Pixels of the target.
        var instance: ImageInstance
    }

    /// Render each multi image highlighter stroke by itself, packed into scratch textures.
    /// Separate passes, because the simulator has no framebuffer fetch.
    private func encodeGroups(
        _ commandBuffer: any MTLCommandBuffer, uniform: CameraUniform, camera: CanvasCamera, target: any MTLTexture
    ) -> [Int: GroupQuad] {
        struct Placement {
            var command, page: Int
            var batches: [Batch]
            var slot: SIMD2<Int>
            var box: SIMD2<Int>
            var size: SIMD2<Int>
        }
        let width = target.width, height = target.height
        let z = camera.zoom * camera.scale
        var placements: [Placement] = []
        var cursor = SIMD2<Int>.zero
        var rowHeight = 0, pageIndex = 0
        for (index, command) in commands.enumerated() {
            guard case .group(let batches, let bounds) = command else { continue }
            let lo = (bounds.min * camera.zoom - camera.offset) * camera.scale
            let hi = (bounds.max * camera.zoom - camera.offset) * camera.scale
            guard z > 0, hi.x > 0, hi.y > 0, lo.x < Double(width), lo.y < Double(height) else { continue }
            let box = SIMD2(Int(max(0, lo.x.rounded(.down))), Int(max(0, lo.y.rounded(.down))))
            let size = SIMD2(
                Int(min(Double(width), hi.x.rounded(.up))) - box.x, Int(min(Double(height), hi.y.rounded(.up))) - box.y)
            guard size.x > 0, size.y > 0 else { continue }
            if cursor.x + size.x > width {
                cursor = [0, cursor.y + rowHeight]
                rowHeight = 0
            }
            if cursor.y + size.y > height {
                pageIndex += 1
                cursor = .zero
                rowHeight = 0
            }
            placements.append(
                Placement(command: index, page: pageIndex, batches: batches, slot: cursor, box: box, size: size))
            cursor.x += size.x
            rowHeight = max(rowHeight, size.y)
        }
        if placements.isEmpty {
            scratch = []
            return [:]
        }

        scratch.removeAll { $0.width != width || $0.height != height }
        while scratch.count <= pageIndex {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: Self.colorPixelFormat, width: width, height: height, mipmapped: false)
            d.storageMode = .private
            d.usage = [.renderTarget, .shaderRead]
            guard let texture = device.makeTexture(descriptor: d) else { return [:] }
            scratch.append(texture)
        }

        var result: [Int: GroupQuad] = [:]
        for page in 0...pageIndex {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = scratch[page]
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { continue }
            encoder.setRenderPipelineState(over)
            for p in placements where p.page == page {
                var moved = uniform
                moved.translate += SIMD2<Float>(Float(p.slot.x - p.box.x), Float(p.slot.y - p.box.y))
                encoder.setScissorRect(MTLScissorRect(x: p.slot.x, y: p.slot.y, width: p.size.x, height: p.size.y))
                encoder.setVertexBytes(&moved, length: MemoryLayout<CameraUniform>.stride, index: 1)
                for batch in p.batches { drawBatch(batch, encoder) }
                let size = SIMD2<Float>(Float(width), Float(height))
                let slot = SIMD2<Float>(Float(p.slot.x), Float(p.slot.y))
                let extent = SIMD2<Float>(Float(p.size.x), Float(p.size.y))
                result[p.command] = GroupQuad(
                    texture: scratch[page],
                    instance: ImageInstance(
                        origin: [Float(p.box.x), Float(p.box.y)], right: [extent.x, 0], down: [0, extent.y],
                        uvMin: slot / size, uvMax: (slot + extent) / size))
            }
            encoder.endEncoding()
        }
        return result
    }

    private func drawImages(
        _ encoder: any MTLRenderCommandEncoder, uniform: inout CameraUniform, groups: [Int: GroupQuad],
        viewport: SIMD2<Float>
    ) {
        var pixels = CameraUniform(scale: [1, 1], translate: .zero, viewport: viewport)
        for (index, command) in commands.enumerated() {
            switch command {
            case .images(let batch, let multiplies):
                encoder.setRenderPipelineState(multiplies ? multiply : over)
                encoder.setVertexBytes(&uniform, length: MemoryLayout<CameraUniform>.stride, index: 1)
                drawBatch(batch, encoder)
            case .group:
                guard let quad = groups[index] else { continue }
                encoder.setRenderPipelineState(multiply)
                drawQuad(quad.instance, texture: quad.texture, &pixels, encoder)
            }
        }
    }

    // MARK: overlay

    private func drawOverlay(
        _ view: MnoteFrameView, camera: CanvasCamera, uniform: inout CameraUniform,
        encoder: any MTLRenderCommandEncoder
    ) {
        overlayDeferred = false
        guard view.item_count > 0 else { return }
        let now = CACurrentMediaTime()
        if camera.offset != overlay.cameraOffset || camera.zoom != overlay.cameraZoom {
            overlay.cameraOffset = camera.offset
            overlay.cameraZoom = camera.zoom
            overlay.cameraMoved = now
        }
        // A large overlay (thousands of selected strokes) takes tens of milliseconds to rasterize.
        // While the view moves, the last one is shown where it was in the document.
        if overlay.cost > 0.004, now - overlay.cameraMoved < 0.15 {
            overlayDeferred = true
            drawOverlayTexture(uniform: &uniform, encoder: encoder)
            return
        }
        guard let bounds = OverlayRaster.bounds(view) else { return }
        let viewport = camera.viewport
        let visible = bounds.intersection(viewport)
        guard !visible.isEmpty else { return }
        let scale = camera.zoom * camera.scale

        let stale =
            overlay.seq != view.seq || overlay.scale != scale || overlay.region.map { !$0.contains(visible) } ?? true
        if stale {
            let margin = viewport.size * 0.1
            var region = bounds.intersection(
                DocumentRect(min: viewport.min - margin, max: viewport.max + margin))
            region.min = (region.min * scale).rounded(.down) / scale
            let size = SIMD2<Int>(
                min(8192, Int(((region.max.x - region.min.x) * scale).rounded(.up))),
                min(8192, Int(((region.max.y - region.min.y) * scale).rounded(.up))))
            guard size.x > 0, size.y > 0,
                let context = CGContext(
                    data: nil, width: size.x, height: size.y, bitsPerComponent: 8, bytesPerRow: size.x * 4,
                    space: OverlayRaster.space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return }
            context.translateBy(x: 0, y: CGFloat(size.y))
            context.scaleBy(x: scale, y: -scale)
            context.translateBy(x: -region.min.x, y: -region.min.y)
            OverlayRaster.draw(view, in: context)

            overlay.index = (overlay.index + 1) % Self.maxInFlight
            var texture = overlay.textures[overlay.index]
            if texture.map({ $0.width < size.x || $0.height < size.y }) ?? true {
                let d = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba8Unorm, width: (size.x + 255) & ~255, height: (size.y + 255) & ~255,
                    mipmapped: false)
                d.usage = .shaderRead
                texture = device.makeTexture(descriptor: d)
                overlay.textures[overlay.index] = texture
                overlay.bytes = overlay.textures.reduce(0) { $0 + ($1.map { $0.width * $0.height * 4 } ?? 0) }
            }
            guard let texture, let data = context.data else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, size.x, size.y), mipmapLevel: 0, withBytes: data, bytesPerRow: size.x * 4)
            overlay.seq = view.seq
            overlay.scale = scale
            overlay.region = region
            overlay.size = size
            overlay.cost = CACurrentMediaTime() - now
        }
        drawOverlayTexture(uniform: &uniform, encoder: encoder)
    }

    private func drawOverlayTexture(uniform: inout CameraUniform, encoder: any MTLRenderCommandEncoder) {
        guard let region = overlay.region, let texture = overlay.textures[overlay.index] else { return }
        let instance = ImageInstance(
            origin: SIMD2<Float>(region.min - anchor), right: [Float(Double(overlay.size.x) / overlay.scale), 0],
            down: [0, Float(Double(overlay.size.y) / overlay.scale)], uvMin: .zero,
            uvMax: [
                Float(overlay.size.x) / Float(texture.width), Float(overlay.size.y) / Float(texture.height),
            ])
        encoder.setRenderPipelineState(over)
        drawQuad(instance, texture: texture, &uniform, encoder)
    }

    private func drawScrollIndicators(
        _ view: MnoteFrameView, camera: CanvasCamera, _ uniform: inout CameraUniform,
        _ encoder: any MTLRenderCommandEncoder
    ) {
        var limits = ScrollLimits(view: view)
        limits.document = DocumentRect(view.page.doc_bounds)
        let range = limits.range(zoom: camera.zoom, size: camera.size)
        for axis in 0..<2 {
            let length = range.high[axis] - range.low[axis]
            guard length > 1 else { continue }
            let track = camera.size[axis] - 12
            let thumb = max(36, track * camera.size[axis] / (camera.size[axis] + length))
            let at = 4 + (track - thumb) * ((camera.offset[axis] - range.low[axis]) / length).clamped(to: 0...1)
            let cross = camera.size[1 - axis] - 7
            var lo = SIMD2(at, cross), hi = SIMD2(at + thumb, cross + 4)
            if axis == 1 { (lo, hi) = (SIMD2(cross, at), SIMD2(cross + 4, at + thumb)) }
            lo *= camera.scale
            hi *= camera.scale
            draw(
                ShapeUniform(
                    rect: [Float(lo.x), Float(lo.y), Float(hi.x), Float(hi.y)], color: [0.5, 0.5, 0.5, 0.65],
                    params: [0, Float(2 * camera.scale), 0, 0]),
                &uniform, encoder)
        }
    }
}

public nonisolated enum CanvasError: Error {
    case noMetal
}
