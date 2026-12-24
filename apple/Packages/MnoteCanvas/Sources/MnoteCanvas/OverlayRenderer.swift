import Dispatch
import Metal
import MnoteEngine
import simd

/// Draws the overlay display list on the GPU.
///
/// Consecutive items of one colour form a run. A run is first drawn into a coverage mask, where its
/// primitives combine with max, and the mask is then composited once with the colour: overlaps within a
/// run do not darken. Lines are instanced distance fields, rectangles are lines as wide as they are
/// high, other fills are stencilled and covered with 4 samples. Clips live in the top stencil bit.
/// Geometry is kept by the content of its run, so a view change only rewrites widths and uniforms.
final class OverlayRenderer {
    /// One line from `a` to `b`, relative to the run's origin.
    nonisolated struct Segment {
        var a, b: SIMD2<Float>
        /// How far the ends reach beyond the points in half widths, negative for a round end.
        var startExtension, endExtension: Float
        var item: UInt32
    }

    private nonisolated struct Fill {
        var vertexStart, vertexCount: Int
        var low, high: SIMD2<Float>
        var evenOdd: Bool
    }

    /// Built on any thread, then only read.
    private nonisolated final class Geometry: @unchecked Sendable {
        var origin = SIMD2<Double>.zero
        var segments: (any MTLBuffer)?
        var segmentCount = 0
        var vertices: (any MTLBuffer)?
        var fills: [Fill] = []
        /// Half width of each item which is a rectangle, else 0.
        var rectangles: [Float] = []
        var low = SIMD2<Double>(repeating: .infinity)
        var high = SIMD2<Double>(repeating: -.infinity)
        var bytes: Int { (segments?.length ?? 0) + (vertices?.length ?? 0) }
    }

    /// Some items of a run, so that a change in a few does not rebuild all.
    private struct Chunk {
        var geometry: Geometry
        var widths: (any MTLBuffer)?
    }

    private struct Run {
        var chunks: [Chunk]
        var color: SIMD4<Float>
        var clips: [Geometry]
        /// Document coordinates, widths included.
        var bounds: DocumentRect
        var needsSamples: Bool { !clips.isEmpty || chunks.contains { !$0.geometry.fills.isEmpty } }
    }

    private static let chunkLength = 512

    private enum Step {
        case run(Run)
        case raster(texture: any MTLTexture, transform: (Double, Double, Double, Double, Double, Double))
    }

    private struct Uniform {
        var scale, translate, viewport: SIMD2<Float>
    }

    private struct Shelf {
        var page: Int?
        var cursor = SIMD2<Int>.zero
        var row = 0
    }

    /// A run placed into a mask page.
    private struct Placement {
        var step, page: Int
        var slot, box, size: SIMD2<Int>
    }

    private let device: any MTLDevice
    private let lines, segment, fan, mark, cover, composite, raster: any MTLRenderPipelineState
    private let clipped, fanNonZero, fanEvenOdd, coverFree, coverClipped, clipMark, clipMarkNested, clipClear:
        any MTLDepthStencilState

    private var steps: [Step] = []
    private var placements: [Int: Placement] = [:]
    private var geometries: [UInt64: Geometry] = [:]
    private var rasterTextures: [UInt64: any MTLTexture] = [:]
    private var parsed: (sequence: UInt64, level: Int)?
    private var pages: [any MTLTexture] = []
    private var samples, stencil: (any MTLTexture)?

    var bytes: Int {
        pages.reduce(0) { $0 + $1.width * $1.height } + geometries.values.reduce(0) { $0 + $1.bytes }
            + rasterTextures.values.reduce(0) { $0 + $1.width * $1.height * 4 }
    }

    static let sampleCount = 4

    init(device: any MTLDevice, library: any MTLLibrary, targetFormat: MTLPixelFormat) throws {
        self.device = device

        func pipeline(
            _ vertex: String, _ fragment: String?, mask: Bool, writes: Bool = true, samples: Int = Self.sampleCount
        ) throws -> any MTLRenderPipelineState {
            let d = MTLRenderPipelineDescriptor()
            d.vertexFunction = library.makeFunction(name: vertex)
            d.fragmentFunction = fragment.flatMap { library.makeFunction(name: $0) }
            let c = d.colorAttachments[0]!
            c.isBlendingEnabled = true
            if mask {
                d.rasterSampleCount = samples
                d.stencilAttachmentPixelFormat = samples > 1 ? .stencil8 : .invalid
                c.pixelFormat = .r8Unorm
                c.writeMask = writes ? .all : []
                c.rgbBlendOperation = .max
                c.alphaBlendOperation = .max
                c.sourceRGBBlendFactor = .one
                c.destinationRGBBlendFactor = .one
                c.sourceAlphaBlendFactor = .one
                c.destinationAlphaBlendFactor = .one
            } else {
                c.pixelFormat = targetFormat
                c.sourceRGBBlendFactor = .one
                c.destinationRGBBlendFactor = .oneMinusSourceAlpha
                c.sourceAlphaBlendFactor = .one
                c.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            }
            return try device.makeRenderPipelineState(descriptor: d)
        }
        segment = try pipeline("segmentVertex", "segmentFragment", mask: true)
        // Lines alone are smooth without samples or stencil, at a fraction of the cost.
        lines = try pipeline("segmentVertex", "segmentFragment", mask: true, samples: 1)
        fan = try pipeline("fanVertex", nil, mask: true, writes: false)
        cover = try pipeline("coverVertex", "coverFragment", mask: true)
        mark = try pipeline("coverVertex", nil, mask: true, writes: false)
        composite = try pipeline("imageVertex", "maskFragment", mask: false)
        raster = try pipeline("imageVertex", "imageFragment", mask: false)

        func state(
            _ compare: MTLCompareFunction, read: UInt32 = 0xff, write: UInt32 = 0, pass: MTLStencilOperation = .keep,
            fail: MTLStencilOperation = .keep, back: MTLStencilOperation? = nil
        ) -> any MTLDepthStencilState {
            func face(_ pass: MTLStencilOperation) -> MTLStencilDescriptor {
                let s = MTLStencilDescriptor()
                s.stencilCompareFunction = compare
                s.readMask = read
                s.writeMask = write
                s.depthStencilPassOperation = pass
                s.stencilFailureOperation = fail
                return s
            }
            let d = MTLDepthStencilDescriptor()
            d.frontFaceStencil = face(pass)
            d.backFaceStencil = face(back ?? pass)
            return device.makeDepthStencilState(descriptor: d)!
        }
        // Bit 7 is "inside the clip", the others count the winding.
        clipped = state(.equal, read: 0x80)
        fanNonZero = state(.always, write: 0x7f, pass: .incrementWrap, back: .decrementWrap)
        fanEvenOdd = state(.always, write: 0x7f, pass: .invert)
        coverFree = state(.notEqual, read: 0x7f, write: 0x7f, pass: .zero)
        // 0x80 < stencil: inside the clip and inside the path.
        coverClipped = state(.less, write: 0x7f, pass: .zero, fail: .zero)
        clipMark = state(.notEqual, read: 0x7f, write: 0xff, pass: .replace, fail: .zero)
        clipMarkNested = state(.less, write: 0xff, pass: .replace, fail: .zero)
        clipClear = state(.always, write: 0xff, pass: .zero)
    }

    /// Drop everything, it is rebuilt from the next frame.
    func release() {
        steps = []
        placements = [:]
        geometries = [:]
        rasterTextures = [:]
        pages = []
        samples = nil
        stencil = nil
        parsed = nil
    }

    // MARK: content

    /// The level of detail, in steps of a factor of 4 so that zooming rarely rebuilds.
    private nonisolated static func flattening(_ zoom: Double) -> Int { 2 * Int((log2(max(zoom, 1e-3)) / 2).rounded(.up)) }

    private func parse(_ view: MnoteFrameView, level: Int) {
        parsed = (view.seq, level)
        let items = UnsafeBufferPointer(start: view.items, count: view.item_count)
        let tolerance = 0.25 / pow(2, Double(level))
        var next: [Step] = []
        var used: [UInt64: Geometry] = [:]
        var usedRasters: [UInt64: any MTLTexture] = [:]
        var clips: [Geometry] = []
        var run: [Int] = []
        var color = SIMD4<Float>.zero

        func geometry(_ key: UInt64, _ indices: ArraySlice<Int>, clip: Bool) -> Geometry {
            let result =
                used[key] ?? geometries[key]
                ?? Self.build(view, Array(indices), tolerance: tolerance, clip: clip, device: device)
            used[key] = result
            return result
        }

        func flush() {
            guard !run.isEmpty else { return }
            let slices = stride(from: 0, to: run.count, by: Self.chunkLength).map {
                run[$0..<min($0 + Self.chunkLength, run.count)]
            }
            let keys = Self.hashes(view, slices, level: level)
            let missing = zip(slices, keys).filter { used[$0.1] == nil && geometries[$0.1] == nil }
            for (g, key) in zip(Self.buildAll(view, missing.map { Array($0.0) }, tolerance: tolerance, device: device), missing.map(\.1)) {
                used[key] = g
            }
            var chunks: [Chunk] = []
            var low = SIMD2<Double>(repeating: .infinity), high = -SIMD2<Double>(repeating: .infinity)
            for (slice, key) in zip(slices, keys) {
                let g = geometry(key, slice, clip: false)
                var halves = g.rectangles
                var widest = 0.0
                for (n, i) in slice.enumerated() where items[i].kind == MnoteOverlayKind_Stroke.rawValue {
                    halves[n] = Float(items[i].stroke_width / 2)
                    // A miter or a square cap reaches further than the half width.
                    widest = max(widest, items[i].stroke_width * max(1, items[i].miter_limit / 2))
                }
                low = simd_min(low, g.low - widest)
                high = simd_max(high, g.high + widest)
                let widths = device.makeBuffer(bytes: halves, length: halves.count * 4, options: .storageModeShared)
                chunks.append(Chunk(geometry: g, widths: widths))
            }
            run = []
            let bounds = DocumentRect(min: low, max: high)
            guard !bounds.isEmpty else { return }
            next.append(.run(Run(chunks: chunks, color: color, clips: clips, bounds: bounds)))
        }

        for i in items.indices {
            let item = items[i]
            switch item.kind {
            case MnoteOverlayKind_Fill.rawValue, MnoteOverlayKind_Stroke.rawValue:
                let c = SIMD4<Float>(item.color.r, item.color.g, item.color.b, item.color.a)
                if c != color { flush() }
                color = c
                run.append(i)
            case MnoteOverlayKind_ClipPush.rawValue:
                flush()
                clips.append(geometry(Self.hash(view, [i], level: level, clip: true), [i], clip: true))
            case MnoteOverlayKind_ClipPop.rawValue:
                flush()
                _ = clips.popLast()
            case MnoteOverlayKind_Raster.rawValue:
                flush()
                guard let rasters = view.rasters, item.raster < view.raster_count else { continue }
                let r = rasters[item.raster]
                let (w, h) = (Int(r.width), Int(r.height))
                guard w > 0, h > 0, w <= 16384, h <= 16384, r.len >= w * h * 4, let data = r.data else { continue }
                var hasher = Hasher()
                hasher.combine(w)
                hasher.combine(bytes: UnsafeRawBufferPointer(start: data, count: w * h * 4))
                let key = UInt64(truncatingIfNeeded: hasher.finalize())
                var texture = usedRasters[key] ?? rasterTextures[key]
                if texture == nil {
                    let d = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
                    d.usage = .shaderRead
                    texture = device.makeTexture(descriptor: d)
                    texture?.replace(
                        region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
                }
                guard let texture else { continue }
                usedRasters[key] = texture
                next.append(.raster(texture: texture, transform: r.transform))
            default: break
            }
        }
        flush()
        steps = next
        geometries = used
        rasterTextures = usedRasters
    }

    /// The hashes of the chunks, on all cores: 10k selected strokes are a quarter million path elements.
    private nonisolated static func hashes(_ view: MnoteFrameView, _ slices: [ArraySlice<Int>], level: Int) -> [UInt64] {
        guard slices.count > 1 else { return slices.map { hash(view, $0, level: level, clip: false) } }
        var result = [UInt64](repeating: 0, count: slices.count)
        // The view is immutable and each iteration writes its own element.
        nonisolated(unsafe) let view = view
        result.withUnsafeMutableBufferPointer { out in
            nonisolated(unsafe) let out = out
            DispatchQueue.concurrentPerform(iterations: slices.count) { n in
                out[n] = hash(view, slices[n], level: level, clip: false)
            }
        }
        return result
    }

    private nonisolated static func buildAll(
        _ view: MnoteFrameView, _ chunks: [[Int]], tolerance: Double, device: any MTLDevice
    ) -> [Geometry] {
        guard chunks.count > 1 else {
            return chunks.map { build(view, $0, tolerance: tolerance, clip: false, device: device) }
        }
        var result = [Geometry?](repeating: nil, count: chunks.count)
        nonisolated(unsafe) let view = view
        result.withUnsafeMutableBufferPointer { out in
            nonisolated(unsafe) let out = out
            DispatchQueue.concurrentPerform(iterations: chunks.count) { n in
                out[n] = build(view, chunks[n], tolerance: tolerance, clip: false, device: device)
            }
        }
        return result.compactMap { $0 }
    }

    /// Of everything the geometry is made from. Fields only: the padding of the C structs is arbitrary.
    private nonisolated static func hash(_ view: MnoteFrameView, _ indices: some Sequence<Int>, level: Int, clip: Bool) -> UInt64 {
        let prime: UInt64 = 0x9e37_79b9_7f4a_7c15
        // Independent lanes, so that the multiplications overlap.
        var h = SIMD4<UInt64>(UInt64(bitPattern: Int64(level)), clip ? 1 : 2, 3, 4)
        var k = SIMD3<UInt64>(5, 6, 7)
        @inline(__always) func mix(_ a: UInt64, _ b: UInt64) -> UInt64 {
            let x = (a ^ b) &* prime
            return x ^ (x >> 29)
        }
        for i in indices {
            let item = view.items[i]
            let stroke = item.kind == MnoteOverlayKind_Stroke.rawValue
            h.x = mix(h.x, UInt64(item.kind) | UInt64(item.even_odd) << 8 | UInt64(item.cap) << 16 | UInt64(item.join) << 24)
            h.y = mix(h.y, UInt64(item.path_len))
            if stroke {
                h.z = mix(h.z, item.miter_limit.bitPattern)
                h.w = mix(h.w, item.dash_offset.bitPattern)
                for d in 0..<item.dash_len { h.z = mix(h.z, view.dashes[item.dash_start + d].bitPattern) }
            }
            for n in 0..<item.path_len {
                let e = view.path[item.path_start + n]
                h.x = mix(h.x, e.points.0.bitPattern)
                h.y = mix(h.y, e.points.1.bitPattern)
                h.z = mix(h.z, e.points.2.bitPattern)
                h.w = mix(h.w, e.points.3.bitPattern)
                k.x = mix(k.x, e.points.4.bitPattern)
                k.y = mix(k.y, e.points.5.bitPattern)
                k.z = mix(k.z, UInt64(e.verb))
            }
        }
        return mix(mix(mix(mix(mix(mix(h.x, h.y), h.z), h.w), k.x), k.y), k.z)
    }

    private nonisolated struct Subpath {
        var points: [SIMD2<Double>]
        var closed = false
    }

    private nonisolated static func flatten(_ view: MnoteFrameView, _ item: MnoteOverlayItem, tolerance: Double) -> [Subpath] {
        var result: [Subpath] = []
        var current = Subpath(points: [])
        var start = SIMD2<Double>.zero, at = SIMD2<Double>.zero
        func end() {
            if current.points.count > 1 { result.append(current) }
            current = Subpath(points: [])
        }
        /// Uniform steps enough for a second difference of `bend`.
        func count(_ bend: Double) -> Int { max(1, min(256, Int((bend / tolerance).squareRoot().rounded(.up)))) }
        func line(_ p: SIMD2<Double>) {
            if current.points.isEmpty { current.points = [at] }
            current.points.append(p)
            at = p
        }
        for n in 0..<item.path_len {
            let e = view.path[item.path_start + n]
            let a = SIMD2(e.points.0, e.points.1), b = SIMD2(e.points.2, e.points.3), c = SIMD2(e.points.4, e.points.5)
            switch e.verb {
            case MnotePathVerb_Move.rawValue:
                end()
                start = a
                at = a
            case MnotePathVerb_Line.rawValue:
                line(a)
            case MnotePathVerb_Quad.rawValue:
                let p = at
                let steps = count(simd_length(p - 2 * a + b) / 4)
                for s in 1...steps {
                    let t = Double(s) / Double(steps), u = 1 - t
                    line(p * (u * u) + a * (2 * u * t) + b * (t * t))
                }
            case MnotePathVerb_Cubic.rawValue:
                let p = at
                let steps = count(0.75 * max(simd_length(p - 2 * a + b), simd_length(a - 2 * b + c)))
                for s in 1...steps {
                    let t = Double(s) / Double(steps), u = 1 - t
                    line(p * (u * u * u) + a * (3 * u * u * t) + b * (3 * u * t * t) + c * (t * t * t))
                }
            default:
                if current.points.count > 1 {
                    if current.points.last != start { current.points.append(start) }
                    current.closed = true
                }
                end()
                at = start
            }
        }
        end()
        return result
    }

    /// Cut into the drawn parts of a dash pattern.
    private nonisolated static func dashed(_ path: Subpath, _ pattern: [Double], offset: Double) -> [Subpath] {
        var pattern = pattern
        if pattern.count % 2 == 1 { pattern += pattern }
        let total = pattern.reduce(0, +)
        guard total > 0, pattern.allSatisfy({ $0 >= 0 }) else { return [path] }
        var index = 0
        var left = offset.truncatingRemainder(dividingBy: total)
        if left < 0 { left += total }
        while left >= pattern[index] {
            left -= pattern[index]
            index = (index + 1) % pattern.count
        }
        var remaining = pattern[index] - left
        var result: [Subpath] = []
        var current = Subpath(points: index % 2 == 0 ? [path.points[0]] : [])
        for i in 1..<path.points.count {
            var a = path.points[i - 1]
            let b = path.points[i]
            var length = simd_length(b - a)
            while length > remaining {
                a += (b - a) * (remaining / length)
                length -= remaining
                if index % 2 == 0 {
                    current.points.append(a)
                    result.append(current)
                    current = Subpath(points: [])
                } else {
                    current = Subpath(points: [a])
                }
                index = (index + 1) % pattern.count
                remaining = pattern[index]
                // Enough for any pattern on a screen, and an end for a degenerate one.
                if result.count > 100_000 { return result }
            }
            remaining -= length
            if index % 2 == 0 { current.points.append(b) }
        }
        if current.points.count > 1 { result.append(current) }
        return result
    }

    /// The two corners, if the path is one rectangle along the axes.
    private nonisolated static func rectangle(_ view: MnoteFrameView, _ item: MnoteOverlayItem) -> (SIMD2<Double>, SIMD2<Double>)? {
        guard item.path_len == 5 else { return nil }
        let e = (0..<5).map { view.path[item.path_start + $0] }
        guard e[0].verb == MnotePathVerb_Move.rawValue, e[4].verb == MnotePathVerb_Close.rawValue,
            (1...3).allSatisfy({ e[$0].verb == MnotePathVerb_Line.rawValue })
        else { return nil }
        let p = (0..<4).map { SIMD2(e[$0].points.0, e[$0].points.1) }
        let across = p[0].y == p[1].y && p[1].x == p[2].x && p[2].y == p[3].y && p[3].x == p[0].x
        let down = p[0].x == p[1].x && p[1].y == p[2].y && p[2].x == p[3].x && p[3].y == p[0].y
        guard across || down else { return nil }
        return (simd_min(p[0], p[2]), simd_max(p[0], p[2]))
    }

    private nonisolated static func build(
        _ view: MnoteFrameView, _ indices: [Int], tolerance: Double, clip: Bool, device: any MTLDevice
    ) -> Geometry {
        let g = Geometry()
        var segments: [Segment] = []
        var vertices: [SIMD2<Float>] = []
        var hasOrigin = false
        func local(_ p: SIMD2<Double>) -> SIMD2<Float> {
            if !hasOrigin {
                g.origin = p
                hasOrigin = true
            }
            g.low = simd_min(g.low, p)
            g.high = simd_max(g.high, p)
            return SIMD2<Float>(p - g.origin)
        }
        g.rectangles = [Float](repeating: 0, count: indices.count)

        for (n, i) in indices.enumerated() {
            let item = view.items[i]
            let stroke = !clip && item.kind == MnoteOverlayKind_Stroke.rawValue
            if !stroke, !clip, let (low, high) = rectangle(view, item) {
                let middle = (low.y + high.y) / 2
                let a = local([low.x, middle]), b = local([high.x, middle])
                _ = local(low)
                _ = local(high)
                g.rectangles[n] = Float((high.y - low.y) / 2)
                segments.append(Segment(a: a, b: b, startExtension: 0, endExtension: 0, item: UInt32(n)))
                continue
            }
            var paths = flatten(view, item, tolerance: tolerance)
            if !stroke {
                // A fan per subpath, the stencil sorts out what is inside.
                let start = vertices.count
                var low = SIMD2<Float>(repeating: .infinity), high = -SIMD2<Float>(repeating: .infinity)
                for path in paths {
                    let points = path.points.map(local)
                    for p in points {
                        low = simd_min(low, p)
                        high = simd_max(high, p)
                    }
                    for k in points.indices.dropFirst(2) { vertices += [points[0], points[k - 1], points[k]] }
                }
                if vertices.count > start {
                    g.fills.append(
                        Fill(
                            vertexStart: start, vertexCount: vertices.count - start, low: low, high: high,
                            evenOdd: !clip && item.even_odd == 1))
                }
                continue
            }
            if item.dash_len > 0 {
                let pattern = (0..<item.dash_len).map { view.dashes[item.dash_start + $0] }
                paths = paths.flatMap { dashed($0, pattern, offset: item.dash_offset) }
            }
            let cap: Float = item.cap == 1 ? -1 : item.cap == 2 ? 1 : 0
            for path in paths {
                let points = path.points
                let count = points.count - 1
                guard count > 0 else { continue }
                /// The extension of both segments meeting with directions `u` and `v`.
                func join(_ u: SIMD2<Double>, _ v: SIMD2<Double>) -> Float {
                    let lengths = simd_length(u) * simd_length(v)
                    let cosine = lengths > 0 ? (simd_dot(u, v) / lengths).clamped(to: -1...1) : 1
                    // tan of half the turn. 1 / cos of it is what the miter limit bounds.
                    let half = acos(cosine) / 2
                    if item.join == 0 && cos(half) * item.miter_limit >= 1 { return Float(tan(half)) }
                    return -1
                }
                for k in 0..<count {
                    let a = points[k], b = points[k + 1]
                    let start =
                        k > 0
                        ? join(a - points[k - 1], b - a)
                        : path.closed ? join(a - points[count - 1], b - a) : cap
                    let end =
                        k < count - 1
                        ? join(b - a, points[k + 2] - b)
                        : path.closed ? join(b - a, points[1] - b) : cap
                    segments.append(
                        Segment(a: local(a), b: local(b), startExtension: start, endExtension: end, item: UInt32(n)))
                }
            }
        }
        g.segmentCount = segments.count
        if !segments.isEmpty {
            g.segments = segments.withUnsafeBytes {
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
        }
        if !vertices.isEmpty {
            g.vertices = vertices.withUnsafeBytes {
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
        }
        return g
    }

    // MARK: encoding

    /// Draw the masks of the frame's overlay. Call before the pass which `draw` is part of.
    func prepare(_ view: MnoteFrameView, camera: CanvasCamera, width: Int, height: Int, commands: any MTLCommandBuffer) {
        placements = [:]
        guard view.item_count > 0 else {
            if parsed != nil { release() }
            return
        }
        let z = camera.zoom * camera.scale
        let level = Self.flattening(z)
        if parsed?.sequence != view.seq || parsed?.level != level { parse(view, level: level) }

        // Pack the parts of the runs in view into pages the size of the target. Runs with fills or clips
        // go into pages of their own, drawn with samples and a stencil.
        var placed: [Placement] = []
        var shelves = [Shelf(), Shelf()]
        var pageCount = 0
        var sampled: [Bool] = []
        let limit = SIMD2(Double(width), Double(height))
        for (n, step) in steps.enumerated() {
            guard case .run(let run) = step else { continue }
            let low = (run.bounds.min * camera.zoom - camera.offset) * camera.scale - 2
            let high = (run.bounds.max * camera.zoom - camera.offset) * camera.scale + 2
            guard high.x > 0, high.y > 0, low.x < limit.x, low.y < limit.y else { continue }
            let box = SIMD2<Int>(simd_max(low, .zero).rounded(.down))
            let size = SIMD2<Int>(simd_min(high, limit).rounded(.up)) &- box
            guard size.x > 0, size.y > 0 else { continue }
            let needsSamples = run.needsSamples
            var shelf = shelves[needsSamples ? 1 : 0]
            if shelf.cursor.x + size.x > width {
                shelf.cursor = [0, shelf.cursor.y + shelf.row]
                shelf.row = 0
            }
            if shelf.page == nil || shelf.cursor.y + size.y > height {
                shelf = Shelf(page: pageCount)
                pageCount += 1
                sampled.append(needsSamples)
            }
            placed.append(Placement(step: n, page: shelf.page!, slot: shelf.cursor, box: box, size: size))
            shelf.cursor.x += size.x
            shelf.row = max(shelf.row, size.y)
            shelves[needsSamples ? 1 : 0] = shelf
        }
        guard !placed.isEmpty, makePages(pageCount, width: width, height: height, sampled: sampled.contains(true))
        else {
            pages = []
            return
        }
        pages.removeLast(pages.count - pageCount)

        for index in 0..<pageCount {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            if sampled[index] {
                pass.colorAttachments[0].texture = samples
                pass.colorAttachments[0].resolveTexture = pages[index]
                pass.colorAttachments[0].storeAction = .multisampleResolve
                pass.stencilAttachment.texture = stencil
                pass.stencilAttachment.loadAction = .clear
                pass.stencilAttachment.storeAction = .dontCare
            } else {
                pass.colorAttachments[0].texture = pages[index]
                pass.colorAttachments[0].storeAction = .store
            }
            guard let encoder = commands.makeRenderCommandEncoder(descriptor: pass) else { continue }
            for p in placed where p.page == index {
                guard case .run(let run) = steps[p.step] else { continue }
                draw(
                    run, placement: p, camera: camera, viewport: SIMD2<Float>(Float(width), Float(height)),
                    sampled: sampled[index], encoder)
                placements[p.step] = p
            }
            encoder.endEncoding()
        }
    }

    private func makePages(_ count: Int, width: Int, height: Int, sampled: Bool) -> Bool {
        if pages.first.map({ $0.width != width || $0.height != height }) ?? false { pages = [] }
        if samples.map({ $0.width != width || $0.height != height }) ?? false { (samples, stencil) = (nil, nil) }
        if sampled && samples == nil {
            func multisampled(_ format: MTLPixelFormat) -> (any MTLTexture)? {
                let d = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: format, width: width, height: height, mipmapped: false)
                d.textureType = .type2DMultisample
                d.sampleCount = Self.sampleCount
                d.usage = .renderTarget
                // Lives in tile memory only.
                d.storageMode = .memoryless
                return device.makeTexture(descriptor: d)
            }
            samples = multisampled(.r8Unorm)
            stencil = multisampled(.stencil8)
        }
        while pages.count < count {
            let d = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .r8Unorm, width: width, height: height, mipmapped: false)
            d.usage = [.renderTarget, .shaderRead]
            d.storageMode = .private
            guard let texture = device.makeTexture(descriptor: d) else { return false }
            pages.append(texture)
        }
        return !sampled || (samples != nil && stencil != nil)
    }

    private func draw(
        _ run: Run, placement p: Placement, camera: CanvasCamera, viewport: SIMD2<Float>,
        sampled: Bool, _ encoder: any MTLRenderCommandEncoder
    ) {
        let z = camera.zoom * camera.scale
        let shift = SIMD2<Double>(p.slot &- p.box)
        encoder.setScissorRect(MTLScissorRect(x: p.slot.x, y: p.slot.y, width: p.size.x, height: p.size.y))
        func use(_ g: Geometry) {
            var uniform = Uniform(
                scale: SIMD2(repeating: Float(z)),
                translate: SIMD2<Float>((g.origin * camera.zoom - camera.offset) * camera.scale + shift),
                viewport: viewport)
            encoder.setVertexBytes(&uniform, length: MemoryLayout<Uniform>.stride, index: 1)
        }
        func fans(_ g: Geometry, _ fill: Fill) {
            encoder.setRenderPipelineState(fan)
            encoder.setDepthStencilState(fill.evenOdd ? fanEvenOdd : fanNonZero)
            encoder.setStencilReferenceValue(0)
            encoder.setVertexBuffer(g.vertices, offset: 0, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: fill.vertexStart, vertexCount: fill.vertexCount)
        }
        func quad(_ low: SIMD2<Float>, _ high: SIMD2<Float>, _ state: any MTLDepthStencilState, reference: UInt32) {
            var rect = SIMD4<Float>(low.x, low.y, high.x, high.y)
            encoder.setDepthStencilState(state)
            encoder.setStencilReferenceValue(reference)
            encoder.setVertexBytes(&rect, length: 16, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }

        for (depth, clip) in run.clips.enumerated() {
            use(clip)
            for fill in clip.fills { fans(clip, fill) }
            // Mark where the path is, over everything so that the rest is cleared.
            encoder.setRenderPipelineState(mark)
            let all = SIMD2<Float>((run.bounds.min - clip.origin) - 4 / z), end = SIMD2<Float>((run.bounds.max - clip.origin) + 4 / z)
            quad(all, end, depth == 0 ? clipMark : clipMarkNested, reference: 0x80)
        }

        for chunk in run.chunks {
            let g = chunk.geometry
            use(g)
            if g.segmentCount > 0 {
                encoder.setRenderPipelineState(sampled ? segment : lines)
                if sampled {
                    // Nil is the state without tests.
                    encoder.setDepthStencilState(run.clips.isEmpty ? nil : clipped)
                    encoder.setStencilReferenceValue(0x80)
                }
                encoder.setVertexBuffer(g.segments, offset: 0, index: 0)
                encoder.setVertexBuffer(chunk.widths, offset: 0, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: g.segmentCount)
            }
            for fill in g.fills {
                fans(g, fill)
                encoder.setRenderPipelineState(cover)
                quad(
                    fill.low, fill.high, run.clips.isEmpty ? coverFree : coverClipped,
                    reference: run.clips.isEmpty ? 0 : 0x80)
            }
        }
        if !run.clips.isEmpty, let g = run.chunks.first?.geometry {
            encoder.setRenderPipelineState(mark)
            use(g)
            let low = SIMD2<Float>((run.bounds.min - g.origin) - 4 / z), high = SIMD2<Float>((run.bounds.max - g.origin) + 4 / z)
            quad(low, high, clipClear, reference: 0)
        }
    }

    /// Composite the masks and draw the rasters, in order. `anchor` is what `uniform` is relative to.
    func draw(_ encoder: any MTLRenderCommandEncoder, camera: CanvasCamera, anchor: SIMD2<Double>, viewport: SIMD2<Float>) {
        guard !steps.isEmpty else { return }
        var pixels = Uniform(scale: [1, 1], translate: .zero, viewport: viewport)
        var document = Uniform(
            scale: SIMD2(repeating: Float(camera.zoom * camera.scale)),
            translate: SIMD2<Float>((anchor * camera.zoom - camera.offset) * camera.scale), viewport: viewport)
        func image(_ instance: ImageInstance, _ texture: any MTLTexture, _ uniform: inout Uniform) {
            var instance = instance
            encoder.setVertexBytes(&instance, length: MemoryLayout<ImageInstance>.stride, index: 0)
            encoder.setVertexBytes(&uniform, length: MemoryLayout<Uniform>.stride, index: 1)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        for (n, step) in steps.enumerated() {
            switch step {
            case .run(let run):
                guard let p = placements[n], p.page < pages.count else { continue }
                var color = run.color
                encoder.setRenderPipelineState(composite)
                encoder.setFragmentBytes(&color, length: 16, index: 0)
                let target = SIMD2<Float>(Float(pages[p.page].width), Float(pages[p.page].height))
                let box = SIMD2<Float>(Float(p.box.x), Float(p.box.y)), slot = SIMD2<Float>(Float(p.slot.x), Float(p.slot.y))
                let size = SIMD2<Float>(Float(p.size.x), Float(p.size.y))
                image(
                    ImageInstance(
                        origin: box, right: [size.x, 0], down: [0, size.y], uvMin: slot / target,
                        uvMax: (slot + size) / target), pages[p.page], &pixels)
            case .raster(let texture, let t):
                let (w, h) = (Double(texture.width), Double(texture.height))
                encoder.setRenderPipelineState(raster)
                image(
                    ImageInstance(
                        origin: SIMD2<Float>(SIMD2(t.4, t.5) - anchor), right: SIMD2<Float>(SIMD2(t.0, t.1) * w),
                        down: SIMD2<Float>(SIMD2(t.2, t.3) * h), uvMin: .zero, uvMax: [1, 1]), texture, &document)
            }
        }
    }
}
