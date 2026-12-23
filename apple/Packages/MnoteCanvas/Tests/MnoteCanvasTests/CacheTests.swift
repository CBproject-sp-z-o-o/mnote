import Metal
import Testing

@testable import MnoteCanvas

@Suite struct AtlasTests {
    @Test func allocatesFreesAndMerges() {
        var atlas = ShelfAtlas(size: 256)
        var slots: [ShelfAtlas.Slot] = []
        while let s = atlas.allocate(width: 64, height: 64) { slots.append(s) }
        #expect(slots.count == 16)
        for a in slots {
            for b in slots where a != b {
                #expect(a.x + a.width <= b.x || b.x + b.width <= a.x || a.y + a.height <= b.y || b.y + b.height <= a.y)
            }
        }
        atlas.free(slots[1])
        atlas.free(slots[2])
        #expect(atlas.allocate(width: 128, height: 60) != nil, "neighbours merge")
        #expect(atlas.allocate(width: 1, height: 64) == nil)
    }

    @Test func emptiesCompletely() {
        var atlas = ShelfAtlas(size: 256)
        let a = atlas.allocate(width: 100, height: 100)!
        let b = atlas.allocate(width: 200, height: 30)!
        atlas.free(a)
        atlas.free(b)
        #expect(atlas.count == 0)
        #expect(atlas.allocate(width: 256, height: 256) != nil)
    }
}

@Suite struct TextureCacheTests {
    /// Uploads one square image as part of draw list `generation`.
    private func upload(_ cache: TextureCache, _ id: UInt64, side: Int, generation: UInt64, queue: any MTLCommandQueue)
        -> Bool
    {
        let staging = queue.device.makeBuffer(length: side * side * 4)!
        let bytes = [UInt8](repeating: 7, count: side * side * 4)
        let commands = queue.makeCommandBuffer()!
        let blit = commands.makeBlitCommandEncoder()!
        let done = bytes.withUnsafeBytes {
            cache.upload(
                .init(id: id, width: side, height: side, bytes: $0.baseAddress!), staging: staging, offset: 0,
                blit: blit, generation: generation, submission: generation)
        }
        blit.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        return done
    }

    @Test func evictsLeastRecentlyUsedWithinBudget() {
        let device = MTLCreateSystemDefaultDevice()!
        let queue = device.makeCommandQueue()!
        let one = 600 * 600 * 4
        let cache = TextureCache(device: device, budget: one * 4)
        for i in 1...4 { #expect(upload(cache, UInt64(i), side: 600, generation: UInt64(i), queue: queue)) }
        #expect(cache.usedBytes == one * 4)
        _ = cache.use(1, generation: 5)
        #expect(upload(cache, 5, side: 600, generation: 5, queue: queue))
        #expect(cache.usedBytes <= one * 4)
        #expect(cache.contains(1) && cache.contains(5) && !cache.contains(2))
    }

    @Test func neverEvictsWhatIsDrawn() {
        let device = MTLCreateSystemDefaultDevice()!
        let queue = device.makeCommandQueue()!
        let cache = TextureCache(device: device, budget: 600 * 600 * 4)
        for i in 1...3 { #expect(upload(cache, UInt64(i), side: 600, generation: 1, queue: queue)) }
        #expect(cache.count == 3)
        #expect(cache.evictions == 0)
    }

    @Test func atlasSlotsWaitForTheGPU() {
        let device = MTLCreateSystemDefaultDevice()!
        let queue = device.makeCommandQueue()!
        let cache = TextureCache(device: device, budget: 128 * 128 * 4 * 2, atlasSize: 128, atlasLimit: 64)
        for i in 1...8 { #expect(upload(cache, UInt64(i), side: 64, generation: 1, queue: queue)) }
        #expect(cache.usedBytes == 128 * 128 * 4 * 2, "eight small images share two pages")
        #expect(upload(cache, 9, side: 64, generation: 2, queue: queue))
        #expect(cache.contains(9))
        cache.reclaim(completed: 2)
        #expect(cache.usedBytes <= 128 * 128 * 4 * 3)
        for i in 10...20 {
            #expect(upload(cache, UInt64(i), side: 64, generation: UInt64(i), queue: queue))
            cache.reclaim(completed: UInt64(i))
        }
        #expect(cache.usedBytes <= 128 * 128 * 4 * 3)
    }
}
