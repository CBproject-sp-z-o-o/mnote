import Dispatch
import Metal
import MnoteEngine
import simd

/// Draws the overlay display list on the GPU.
///
/// Consecutive items of one colour form a run. A run is first drawn into a coverage mask, where its
/// primitives combine with max, and the mask is then composited once with the colour: overlaps within a
/// run do not darken. Lines are instanced distance fields, rectangles instanced boxes, other fills are
/// stencilled and covered with 4 samples. Clips live in the top stencil bit.
///
/// A group (the highlight of a selection) is built once for its id and then only transformed by the
/// shaders, so that dragging it costs nothing on the CPU.
final class OverlayRenderer {
    /// One straight piece of a stroke. The shaders draw its ends as `End` says, joins with the
    /// directions of the neighbours, so that they are right under any transform.
    nonisolated struct Segment {
        var a, b: SIMD2<Float>
        /// Directions of the segment before and after, normalized integers.
        var before, after: SIMD2<Int16>
        var miterLimit: Float
        var start, end: UInt16
        var item: UInt32
    }

    /// `flat` is a butt cap, and the side of a round join which the other segment draws.
    nonisolated enum End: UInt16 { case flat, round, square, miter, bevel }

    /// A rectangle: a corner and its two edges.
    nonisolated struct Box {
        var origin, right, down: SIMD2<Float>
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
        var boxes: (any MTLBuffer)?
        var boxCount = 0
        var vertices: (any MTLBuffer)?
        var fills: [Fill] = []
        var low = SIMD2<Double>(repeating: .infinity)
        var high = SIMD2<Double>(repeating: -.infinity)
        var bytes: Int { (segments?.length ?? 0) + (boxes?.length ?? 0) + (vertices?.length ?? 0) }
    }

    /// From the coordinates of a display list to document coordinates.
    private nonisolated struct Affine {
        var x = SIMD2<Double>(1, 0), y = SIMD2<Double>(0, 1), t = SIMD2<Double>.zero

        init() {}
        init(_ c: (Double, Double, Double, Double, Double, Double)) {
            (x, y, t) = ([c.0, c.1], [c.2, c.3], [c.4, c.5])
        }
        func vector(_ v: SIMD2<Double>) -> SIMD2<Double> { x * v.x + y * v.y }
        func point(_ p: SIMD2<Double>) -> SIMD2<Double> { vector(p) + t }
        func bounds(_ low: SIMD2<Double>, _ high: SIMD2<Double>) -> (SIMD2<Double>, SIMD2<Double>) {
            let a = point(low), b = point(high), c = point([low.x, high.y]), d = point([high.x, low.y])
            return (simd_min(simd_min(a, b), simd_min(c, d)), simd_max(simd_max(a, b), simd_max(c, d)))
        }
    }

    /// Some items of a run, so that a change in a few does not rebuild all.
    private struct Chunk {
        var geometry: Geometry
        /// Half widths of the items, document lengths.
        var widths: (any MTLBuffer)?
        /// How far lines reach beyond the points.
        var widest: Double
    }

    private struct Run {
        var chunks: [Chunk]
        var color: SIMD4<Float>
        var clips: [Geometry]
        var needsSamples: Bool { !clips.isEmpty || chunks.contains { !$0.geometry.fills.isEmpty } }
    }

    private enum Step {
        case run(Run)
        case raster(texture: any MTLTexture, transform: Affine)
        case group(id: UInt64, transform: Affine)
    }

    /// A parsed display list and what it keeps in the caches.
    private struct Drawing {
        var steps: [Step] = []
        var geometries: [UInt64: Geometry] = [:]
        var rasters: [UInt64: any MTLTexture] = [:]
    }

    private nonisolated struct DisplayList {
        var items: UnsafeBufferPointer<MnoteOverlayItem>
        var path: UnsafePointer<MnotePathElement>?
        var dashes: UnsafePointer<Double>?
        var rasters: UnsafeBufferPointer<MnoteRaster>

        init(_ v: MnoteFrameView) {
            items = .init(start: v.items, count: v.item_count)
            (path, dashes) = (v.path, v.dashes)
            rasters = .init(start: v.rasters, count: v.raster_count)
        }
        init(_ c: MnoteGroupContent) {
            items = .init(start: c.items, count: c.item_count)
            (path, dashes) = (c.path, c.dashes)
            rasters = .init(start: c.rasters, count: c.raster_count)
        }
    }

    private static let chunkLength = 512

    /// A step of the frame with the groups expanded.
    private struct Entry {
        var step: Step
        var transform: Affine
    }

    private struct Uniform {
        var scale, translate, viewport: SIMD2<Float>
    }

    /// `Transform` of the overlay shaders: from a chunk to pixels.
    private struct Transform {
        var x, y, t, viewport: SIMD2<Float>
        /// Pixels per document unit, for widths.
        var pixels: Float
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
    private let lines, segment, boxes, box, fan, mark, cover, composite, raster: any MTLRenderPipelineState
    private let clipped, fanNonZero, fanEvenOdd, coverFree, coverClipped, clipMark, clipMarkNested, clipClear:
        any MTLDepthStencilState

    private var outer = Drawing()
    private var groups: [UInt64: Drawing] = [:]
    private var entries: [Entry] = []
    private var placements: [Int: Placement] = [:]
    private var geometries: [UInt64: Geometry] = [:]
    private var rasterTextures: [UInt64: any MTLTexture] = [:]
    private var parsed: (sequence: UInt64, level: Int)?
    private var pages: [any MTLTexture] = []
    private var samples, stencil: (any MTLTexture)?

    /// Groups whose geometry was built, for tests: once per id.
    private(set) var groupsBuilt = 0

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
        boxes = try pipeline("boxVertex", "boxFragment", mask: true, samples: 1)
        box = try pipeline("boxVertex", "boxFragment", mask: true)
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
        outer = Drawing()
        groups = [:]
        entries = []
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

    private func update(_ view: MnoteFrameView, level: Int) {
        parsed = (view.seq, level)
        let shown = UnsafeBufferPointer(start: view.groups, count: view.group_count)
        var kept: [UInt64: Drawing] = [:]
        for group in shown {
            if let drawing = groups[group.id] {
                kept[group.id] = drawing
            } else if let content = group.content {
                // Chunks which are the same as in an earlier group are reused, as after a zoom.
                kept[group.id] = parse(DisplayList(content.pointee), groups: .init(start: nil, count: 0), level: level)
                groupsBuilt += 1
            }
        }
        outer = parse(DisplayList(view), groups: shown, level: level)
        groups = kept

        geometries = outer.geometries
        rasterTextures = outer.rasters
        for drawing in kept.values {
            geometries.merge(drawing.geometries) { a, _ in a }
            rasterTextures.merge(drawing.rasters) { a, _ in a }
        }
        entries = []
        for step in outer.steps {
            guard case .group(let id, let transform) = step else {
                entries.append(Entry(step: step, transform: Affine()))
                continue
            }
            for inner in kept[id]?.steps ?? [] {
                if case .raster(let texture, let own) = inner {
                    var t = Affine()
                    (t.x, t.y, t.t) = (transform.vector(own.x), transform.vector(own.y), transform.point(own.t))
                    entries.append(Entry(step: .raster(texture: texture, transform: t), transform: Affine()))
                } else {
                    entries.append(Entry(step: inner, transform: transform))
                }
            }
        }
    }

    private func parse(_ list: DisplayList, groups: UnsafeBufferPointer<MnoteGroup>, level: Int) -> Drawing {
        let items = list.items
        let tolerance = 0.2 / pow(2, Double(level))
        var drawing = Drawing()
        var clips: [Geometry] = []
        var run: [Int] = []
        var color = SIMD4<Float>.zero

        func cached(_ key: UInt64) -> Geometry? { drawing.geometries[key] ?? geometries[key] }

        func flush() {
            guard !run.isEmpty else { return }
            let slices = stride(from: 0, to: run.count, by: Self.chunkLength).map {
                run[$0..<min($0 + Self.chunkLength, run.count)]
            }
            let keys = Self.hashes(list, slices, level: level)
            let missing = zip(slices, keys).filter { cached($0.1) == nil }
            let built = Self.buildAll(list, missing.map { Array($0.0) }, tolerance: tolerance, device: device)
            for (g, key) in zip(built, missing.map(\.1)) { drawing.geometries[key] = g }
            var chunks: [Chunk] = []
            for (slice, key) in zip(slices, keys) {
                guard let g = cached(key) else { continue }
                drawing.geometries[key] = g
                var widest = 0.0
                var halves = [Float](repeating: 0, count: slice.count)
                for (n, i) in slice.enumerated() where items[i].kind == MnoteOverlayKind_Stroke.rawValue {
                    halves[n] = Float(items[i].stroke_width / 2)
                    // A miter or a square cap reaches further than the half width.
                    widest = max(widest, items[i].stroke_width * max(1, items[i].miter_limit / 2))
                }
                let widths = device.makeBuffer(bytes: halves, length: halves.count * 4, options: .storageModeShared)
                chunks.append(Chunk(geometry: g, widths: widths, widest: widest))
            }
            run = []
            drawing.steps.append(.run(Run(chunks: chunks, color: color, clips: clips)))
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
                let key = Self.hash(list, [i], level: level, clip: true)
                let g = cached(key) ?? Self.build(list, [i], tolerance: tolerance, clip: true, device: device)
                drawing.geometries[key] = g
                clips.append(g)
            case MnoteOverlayKind_ClipPop.rawValue:
                flush()
                _ = clips.popLast()
            case MnoteOverlayKind_Group.rawValue:
                flush()
                guard item.group < groups.count else { continue }
                let group = groups[item.group]
                drawing.steps.append(.group(id: group.id, transform: Affine(group.transform)))
            case MnoteOverlayKind_Raster.rawValue:
                flush()
                guard item.raster < list.rasters.count else { continue }
                let r = list.rasters[item.raster]
                let (w, h) = (Int(r.width), Int(r.height))
                guard w > 0, h > 0, w <= 16384, h <= 16384, r.len >= w * h * 4, let data = r.data else { continue }
                var hasher = Hasher()
                hasher.combine(w)
                hasher.combine(bytes: UnsafeRawBufferPointer(start: data, count: w * h * 4))
                let key = UInt64(truncatingIfNeeded: hasher.finalize())
                var texture = drawing.rasters[key] ?? rasterTextures[key]
                if texture == nil {
                    let d = MTLTextureDescriptor.texture2DDescriptor(
                        pixelFormat: .rgba8Unorm, width: w, height: h, mipmapped: false)
                    d.usage = .shaderRead
                    texture = device.makeTexture(descriptor: d)
                    texture?.replace(
                        region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: data, bytesPerRow: w * 4)
                }
                guard let texture else { continue }
                drawing.rasters[key] = texture
                drawing.steps.append(.raster(texture: texture, transform: Affine(r.transform)))
            default: break
            }
        }
        flush()
        return drawing
    }

    /// The hashes of the chunks, on all cores: 10k selected strokes are a quarter million path elements.
    private nonisolated static func hashes(_ view: DisplayList, _ slices: [ArraySlice<Int>], level: Int) -> [UInt64] {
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
        _ view: DisplayList, _ chunks: [[Int]], tolerance: Double, device: any MTLDevice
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
    private nonisolated static func hash(_ view: DisplayList, _ indices: some Sequence<Int>, level: Int, clip: Bool) -> UInt64 {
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
                for d in 0..<item.dash_len { h.z = mix(h.z, view.dashes![item.dash_start + d].bitPattern) }
            }
            for n in 0..<item.path_len {
                let e = view.path![item.path_start + n]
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

    private nonisolated static func flatten(_ view: DisplayList, _ item: MnoteOverlayItem, tolerance: Double) -> [Subpath] {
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
            let e = view.path![item.path_start + n]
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

    /// Leave out points which are within `tolerance` of the line drawn without them.
    private nonisolated static func simplified(_ points: [SIMD2<Double>], tolerance: Double) -> [SIMD2<Double>] {
        guard points.count > 2 else { return points }
        var result = [points[0]]
        var anchor = 0
        for end in 2..<points.count {
            let a = points[anchor], d = points[end] - a
            let length = simd_length_squared(d)
            var fits = end - anchor <= 16
            var k = anchor + 1
            while fits, k < end {
                let p = points[k] - a
                let t = length > 0 ? (simd_dot(p, d) / length).clamped(to: 0...1) : 0
                fits = simd_length_squared(p - d * t) <= tolerance * tolerance
                k += 1
            }
            if !fits {
                anchor = end - 1
                result.append(points[anchor])
            }
        }
        result.append(points[points.count - 1])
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
    private nonisolated static func rectangle(_ view: DisplayList, _ item: MnoteOverlayItem) -> (SIMD2<Double>, SIMD2<Double>)? {
        guard item.path_len == 5 else { return nil }
        let e = (0..<5).map { view.path![item.path_start + $0] }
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
        _ view: DisplayList, _ indices: [Int], tolerance: Double, clip: Bool, device: any MTLDevice
    ) -> Geometry {
        let g = Geometry()
        var segments: [Segment] = []
        var boxes: [Box] = []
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

        for (n, i) in indices.enumerated() {
            let item = view.items[i]
            let stroke = !clip && item.kind == MnoteOverlayKind_Stroke.rawValue
            if !stroke, !clip, let (low, high) = rectangle(view, item) {
                let origin = local(low)
                _ = local(high)
                let size = SIMD2<Float>(high - low)
                boxes.append(Box(origin: origin, right: [size.x, 0], down: [0, size.y]))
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
                let pattern = (0..<item.dash_len).map { view.dashes![item.dash_start + $0] }
                paths = paths.flatMap { dashed($0, pattern, offset: item.dash_offset) }
            }
            let cap: End = item.cap == 1 ? .round : item.cap == 2 ? .square : .flat
            let join: End = item.join == 1 ? .round : item.join == 2 ? .bevel : .miter
            for path in paths {
                let points = simplified(path.points, tolerance: tolerance)
                let count = points.count - 1
                guard count > 0 else { continue }
                func direction(_ k: Int) -> SIMD2<Int16> {
                    let d = points[k + 1] - points[k]
                    let length = simd_length(d)
                    guard length > 0 else { return .zero }
                    let n: SIMD2<Double> = d * (32767.0 / length)
                    return SIMD2<Int16>(Int16(n.x.rounded()), Int16(n.y.rounded()))
                }
                for k in 0..<count {
                    let first = k == 0 && !path.closed, last = k == count - 1 && !path.closed
                    segments.append(
                        Segment(
                            a: local(points[k]), b: local(points[k + 1]),
                            before: first ? .zero : direction((k + count - 1) % count),
                            after: last ? .zero : direction((k + 1) % count),
                            miterLimit: Float(item.miter_limit),
                            // A round join is drawn once, by the segment which ends in it.
                            start: (first ? cap : join == .round ? .flat : join).rawValue,
                            end: (last ? cap : join).rawValue, item: UInt32(n)))
                }
            }
        }
        g.segmentCount = segments.count
        if !segments.isEmpty {
            g.segments = segments.withUnsafeBytes {
                device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared)
            }
        }
        g.boxCount = boxes.count
        if !boxes.isEmpty {
            g.boxes = boxes.withUnsafeBytes {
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
        let level = Self.flattening(camera.zoom * camera.scale)
        if parsed?.sequence != view.seq || parsed?.level != level { update(view, level: level) }

        // Pack the parts of the runs in view into pages the size of the target. Runs with fills or clips
        // go into pages of their own, drawn with samples and a stencil.
        var placed: [Placement] = []
        var shelves = [Shelf(), Shelf()]
        var pageCount = 0
        var sampled: [Bool] = []
        let limit = SIMD2(Double(width), Double(height))
        for (n, entry) in entries.enumerated() {
            guard case .run(let run) = entry.step else { continue }
            var low = SIMD2<Double>(repeating: .infinity), high = -low
            for chunk in run.chunks {
                let (a, b) = pixels(chunk.geometry, entry.transform, widest: chunk.widest, camera: camera)
                if b.x > 0, b.y > 0, a.x < limit.x, a.y < limit.y { (low, high) = (simd_min(low, a), simd_max(high, b)) }
            }
            guard low.x < high.x, low.y < high.y else { continue }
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
                guard case .run(let run) = entries[p.step].step else { continue }
                draw(
                    run, entries[p.step].transform, placement: p, camera: camera,
                    viewport: SIMD2<Float>(Float(width), Float(height)), sampled: sampled[index], encoder)
                placements[p.step] = p
            }
            encoder.endEncoding()
        }
    }

    /// Where the geometry lands on the target.
    private func pixels(
        _ g: Geometry, _ transform: Affine, widest: Double, camera: CanvasCamera
    ) -> (SIMD2<Double>, SIMD2<Double>) {
        guard g.low.x <= g.high.x else { return (SIMD2(repeating: .infinity), -SIMD2(repeating: .infinity)) }
        let (low, high) = transform.bounds(g.low, g.high)
        return (
            ((low - widest) * camera.zoom - camera.offset) * camera.scale - 1,
            ((high + widest) * camera.zoom - camera.offset) * camera.scale + 1
        )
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
        _ run: Run, _ transform: Affine, placement p: Placement, camera: CanvasCamera, viewport: SIMD2<Float>,
        sampled: Bool, _ encoder: any MTLRenderCommandEncoder
    ) {
        let z = camera.zoom * camera.scale
        let shift = SIMD2<Double>(p.slot &- p.box)
        let slotLow = SIMD2<Float>(Float(p.slot.x), Float(p.slot.y))
        let slotHigh = slotLow + SIMD2<Float>(Float(p.size.x), Float(p.size.y))
        encoder.setScissorRect(MTLScissorRect(x: p.slot.x, y: p.slot.y, width: p.size.x, height: p.size.y))
        func set(_ uniform: Transform) {
            var uniform = uniform
            encoder.setVertexBytes(&uniform, length: MemoryLayout<Transform>.stride, index: 1)
        }
        func use(_ g: Geometry) {
            set(
                Transform(
                    x: SIMD2<Float>(transform.x * z), y: SIMD2<Float>(transform.y * z),
                    t: SIMD2<Float>((transform.point(g.origin) * camera.zoom - camera.offset) * camera.scale + shift),
                    viewport: viewport, pixels: Float(z)))
        }
        func fans(_ g: Geometry, _ fill: Fill) {
            encoder.setRenderPipelineState(fan)
            encoder.setDepthStencilState(fill.evenOdd ? fanEvenOdd : fanNonZero)
            encoder.setStencilReferenceValue(0)
            encoder.setVertexBuffer(g.vertices, offset: 0, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: fill.vertexStart, vertexCount: fill.vertexCount)
        }
        /// A rectangle of the target.
        func quad(_ low: SIMD2<Float>, _ high: SIMD2<Float>, _ state: any MTLDepthStencilState, reference: UInt32) {
            var rect = SIMD4<Float>(low.x, low.y, high.x, high.y)
            set(Transform(x: [1, 0], y: [0, 1], t: .zero, viewport: viewport, pixels: 1))
            encoder.setDepthStencilState(state)
            encoder.setStencilReferenceValue(reference)
            encoder.setVertexBytes(&rect, length: 16, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6)
        }
        func test() {
            guard sampled else { return }
            // Nil is the state without tests.
            encoder.setDepthStencilState(run.clips.isEmpty ? nil : clipped)
            encoder.setStencilReferenceValue(0x80)
        }

        for (depth, clip) in run.clips.enumerated() {
            use(clip)
            for fill in clip.fills { fans(clip, fill) }
            // Mark where the path is, over everything so that the rest is cleared.
            encoder.setRenderPipelineState(mark)
            quad(slotLow, slotHigh, depth == 0 ? clipMark : clipMarkNested, reference: 0x80)
        }

        for chunk in run.chunks {
            let g = chunk.geometry
            let (low, high) = pixels(g, transform, widest: chunk.widest, camera: camera)
            let a = SIMD2<Float>(low + shift), b = SIMD2<Float>(high + shift)
            guard b.x > slotLow.x, b.y > slotLow.y, a.x < slotHigh.x, a.y < slotHigh.y else { continue }
            use(g)
            if g.segmentCount > 0 {
                encoder.setRenderPipelineState(sampled ? segment : lines)
                test()
                encoder.setVertexBuffer(g.segments, offset: 0, index: 0)
                encoder.setVertexBuffer(chunk.widths, offset: 0, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: g.segmentCount)
            }
            if g.boxCount > 0 {
                encoder.setRenderPipelineState(sampled ? box : boxes)
                test()
                encoder.setVertexBuffer(g.boxes, offset: 0, index: 0)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: g.boxCount)
            }
            for fill in g.fills {
                use(g)
                fans(g, fill)
                encoder.setRenderPipelineState(cover)
                let at = transform.bounds(g.origin + SIMD2<Double>(fill.low), g.origin + SIMD2<Double>(fill.high))
                quad(
                    SIMD2<Float>((at.0 * camera.zoom - camera.offset) * camera.scale + shift) - 1,
                    SIMD2<Float>((at.1 * camera.zoom - camera.offset) * camera.scale + shift) + 1,
                    run.clips.isEmpty ? coverFree : coverClipped, reference: run.clips.isEmpty ? 0 : 0x80)
            }
        }
        if !run.clips.isEmpty {
            encoder.setRenderPipelineState(mark)
            quad(slotLow, slotHigh, clipClear, reference: 0)
        }
    }

    /// Composite the masks and draw the rasters, in order. `anchor` is what `uniform` is relative to.
    func draw(_ encoder: any MTLRenderCommandEncoder, camera: CanvasCamera, anchor: SIMD2<Double>, viewport: SIMD2<Float>) {
        guard !entries.isEmpty else { return }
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
        for (n, entry) in entries.enumerated() {
            switch entry.step {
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
                        origin: SIMD2<Float>(t.t - anchor), right: SIMD2<Float>(t.x * w),
                        down: SIMD2<Float>(t.y * h), uvMin: .zero, uvMax: [1, 1]), texture, &document)
            case .group: break
            }
        }
    }
}
