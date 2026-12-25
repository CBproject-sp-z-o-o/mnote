import Metal
import simd

/// Rows of rectangles in a square page.
nonisolated struct ShelfAtlas {
    struct Slot: Equatable {
        var x, y, width, height: Int
    }
    private struct Shelf {
        var y, height: Int
        /// Free horizontal spans, sorted.
        var free: [(x: Int, width: Int)]
    }

    let size: Int
    private var shelves: [Shelf] = []
    private(set) var count = 0

    init(size: Int) { self.size = size }

    mutating func allocate(width: Int, height: Int) -> Slot? {
        guard width <= size, height <= size else { return nil }
        let rounded = min(size, (height + 15) / 16 * 16)
        for i in shelves.indices where shelves[i].height >= height && shelves[i].height <= rounded + rounded / 4 {
            if let j = shelves[i].free.firstIndex(where: { $0.width >= width }) {
                return take(shelf: i, span: j, width: width, height: height)
            }
        }
        let y = shelves.last.map { $0.y + $0.height } ?? 0
        guard y + rounded <= size else { return nil }
        shelves.append(Shelf(y: y, height: rounded, free: [(0, size)]))
        return take(shelf: shelves.count - 1, span: 0, width: width, height: height)
    }

    private mutating func take(shelf i: Int, span j: Int, width: Int, height: Int) -> Slot {
        let span = shelves[i].free[j]
        if span.width == width {
            shelves[i].free.remove(at: j)
        } else {
            shelves[i].free[j] = (span.x + width, span.width - width)
        }
        count += 1
        return Slot(x: span.x, y: shelves[i].y, width: width, height: height)
    }

    mutating func free(_ slot: Slot) {
        guard let i = shelves.firstIndex(where: { $0.y == slot.y }) else { return }
        var free = shelves[i].free
        let at = free.firstIndex(where: { $0.x > slot.x }) ?? free.count
        free.insert((slot.x, slot.width), at: at)
        if at + 1 < free.count, free[at].x + free[at].width == free[at + 1].x {
            free[at].width += free[at + 1].width
            free.remove(at: at + 1)
        }
        if at > 0, free[at - 1].x + free[at - 1].width == free[at].x {
            free[at - 1].width += free[at].width
            free.remove(at: at)
        }
        shelves[i].free = free
        count -= 1
        while let last = shelves.last, last.free.count == 1, last.free[0].width == size {
            shelves.removeLast()
        }
    }
}

/// Textures by image id, within a byte budget, least recently used evicted first.
/// Small images share atlas pages.
final class TextureCache {
    struct Entry {
        let texture: any MTLTexture
        /// Pixel rectangle in the texture.
        let origin: SIMD2<Int>
        let size: SIMD2<Int>
        fileprivate let page: Int?
        fileprivate let slot: ShelfAtlas.Slot?
        fileprivate(set) var lastUse: UInt64
    }

    /// An image to bring into the cache, `bytes` must live until `upload` returns.
    struct Request {
        var id: UInt64
        var width: Int
        var height: Int
        var bytes: UnsafeRawPointer
    }

    private struct Page {
        var texture: any MTLTexture
        var atlas: ShelfAtlas
    }

    let atlasSize: Int
    let atlasLimit: Int
    var budget: Int
    private let device: any MTLDevice
    private var entries: [UInt64: Entry] = [:]
    private var pages: [Int: Page] = [:]
    private var nextPage = 0
    private var separateBytes = 0
    /// Atlas slots which frames in flight may still sample.
    private var retired: [(submission: UInt64, page: Int, slot: ShelfAtlas.Slot)] = []
    private(set) var evictions = 0

    init(device: any MTLDevice, budget: Int, atlasSize: Int = 2048, atlasLimit: Int = 512) {
        self.device = device
        self.budget = budget
        self.atlasSize = atlasSize
        self.atlasLimit = atlasLimit
    }

    var usedBytes: Int { separateBytes + pages.count * atlasSize * atlasSize * 4 }
    var count: Int { entries.count }

    func contains(_ id: UInt64) -> Bool { entries[id] != nil }

    /// Look up and mark as used by the draw list of `generation`.
    func use(_ id: UInt64, generation: UInt64) -> Entry? {
        guard entries[id] != nil else { return nil }
        entries[id]!.lastUse = generation
        return entries[id]
    }

    /// Return slots whose last reader finished.
    func reclaim(completed: UInt64) {
        retired.removeAll { item in
            guard item.submission <= completed else { return false }
            pages[item.page]?.atlas.free(item.slot)
            if let page = pages[item.page], page.atlas.count == 0, usedBytes > budget / 2 {
                pages[item.page] = nil
            }
            return true
        }
    }

    /// Make a texture for `request` and encode the copy from `staging` at `offset`.
    /// Entries of `generation` are in use and stay. `submission` is the command buffer being encoded.
    func upload(
        _ request: Request, staging: any MTLBuffer, offset: Int, blit: any MTLBlitCommandEncoder,
        generation: UInt64, submission: UInt64
    ) -> Bool {
        let (w, h) = (request.width, request.height)
        let limit = min(16384, atlasSize * 8)
        guard w > 0, h > 0, w <= limit, h <= limit, entries[request.id] == nil else { return false }

        let entry: Entry
        if w <= atlasLimit && h <= atlasLimit {
            guard let placed = place(width: w, height: h, generation: generation, submission: submission) else {
                return false
            }
            entry = Entry(
                texture: pages[placed.page]!.texture, origin: [placed.slot.x, placed.slot.y], size: [w, h],
                page: placed.page, slot: placed.slot, lastUse: generation)
        } else {
            makeRoom(w * h * 4, generation: generation, submission: submission)
            guard let texture = makeTexture(width: w, height: h) else { return false }
            separateBytes += w * h * 4
            entry = Entry(texture: texture, origin: .zero, size: [w, h], page: nil, slot: nil, lastUse: generation)
        }

        staging.contents().advanced(by: offset).copyMemory(from: request.bytes, byteCount: w * h * 4)
        blit.copy(
            from: staging, sourceOffset: offset, sourceBytesPerRow: w * 4, sourceBytesPerImage: w * h * 4,
            sourceSize: MTLSize(width: w, height: h, depth: 1), to: entry.texture, destinationSlice: 0,
            destinationLevel: 0, destinationOrigin: MTLOrigin(x: entry.origin.x, y: entry.origin.y, z: 0))
        entries[request.id] = entry
        return true
    }

    private func makeTexture(width: Int, height: Int) -> (any MTLTexture)? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = .shaderRead
        return device.makeTexture(descriptor: descriptor)
    }

    private func place(width: Int, height: Int, generation: UInt64, submission: UInt64) -> (
        page: Int, slot: ShelfAtlas.Slot
    )? {
        for key in pages.keys {
            if let slot = pages[key]!.atlas.allocate(width: width, height: height) { return (key, slot) }
        }
        makeRoom(atlasSize * atlasSize * 4, generation: generation, submission: submission)
        guard let texture = makeTexture(width: atlasSize, height: atlasSize) else { return nil }
        var page = Page(texture: texture, atlas: ShelfAtlas(size: atlasSize))
        guard let slot = page.atlas.allocate(width: width, height: height) else { return nil }
        nextPage += 1
        pages[nextPage] = page
        return (nextPage, slot)
    }

    /// Evict until `bytes` more fit. What the current draw list uses is never evicted,
    /// so the budget can be exceeded by a view which needs more than it.
    private func makeRoom(_ bytes: Int, generation: UInt64, submission: UInt64) {
        guard usedBytes + bytes > budget else { return }
        // Evict a margin so this does not run for every upload.
        let target = budget - bytes - budget / 10
        let old = entries.filter { $0.value.lastUse < generation }.sorted { $0.value.lastUse < $1.value.lastUse }
        var pageUse: [Int: Int] = [:]
        for case let page? in entries.values.map(\.page) { pageUse[page, default: 0] += 1 }
        var reclaimable = 0
        for (id, entry) in old {
            if usedBytes - reclaimable <= target { break }
            entries[id] = nil
            evictions += 1
            if let page = entry.page, let slot = entry.slot {
                pageUse[page]! -= 1
                // The page goes as a whole once nothing lives in it. Command buffers retain it.
                if pageUse[page] == 0 {
                    pages[page] = nil
                    retired.removeAll { $0.page == page }
                } else {
                    retired.append((submission, page, slot))
                    reclaimable += slot.width * slot.height * 4
                }
            } else {
                separateBytes -= entry.size.x * entry.size.y * 4
            }
        }
    }

    /// Forget an image. `submission` is the command buffer being encoded.
    func remove(_ id: UInt64, submission: UInt64) {
        guard let entry = entries.removeValue(forKey: id) else { return }
        if let page = entry.page, let slot = entry.slot {
            retired.append((submission, page, slot))
        } else {
            separateBytes -= entry.size.x * entry.size.y * 4
        }
    }

    /// Evict everything which `generation` does not use.
    func trim(generation: UInt64, submission: UInt64) {
        for (id, entry) in entries where entry.lastUse < generation {
            remove(id, submission: submission)
            evictions += 1
        }
        let used = Set(entries.values.compactMap(\.page))
        for key in pages.keys where !used.contains(key) {
            pages[key] = nil
            retired.removeAll { $0.page == key }
        }
    }

    func removeAll() {
        entries = [:]
        pages = [:]
        retired = []
        separateBytes = 0
    }
}
