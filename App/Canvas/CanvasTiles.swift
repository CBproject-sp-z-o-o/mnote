// mnote — GPL-3.0-or-later.
import AppKit
import QuartzCore
import Synchronization
import MnoteCore
import MnoteRender

/// Weak reference that can cross into @Sendable closures (always dereferenced on the main actor).
final class WeakRef<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}

/// Committed content: tiles drawn off the main thread from an immutable `Store` snapshot.
final class TileLayer: CATiledLayer {
    override class func fadeDuration() -> CFTimeInterval { 0 }
}

/// Layer delegate drawing the document at `zoom` pixels per document px. The layer's origin is the document's top-left.
final class TileSource: NSObject, CALayerDelegate, Sendable {
    struct State: Sendable {
        var store = Store(); var zoom = 1.0; var generation = 0
        /// Tile rects (layer points) that must be redrawn from `awaitGeneration` on before `onAwaitDone` fires.
        var awaiting: [CGRect] = []; var awaitGeneration = 0
    }
    private let state = Mutex(State())
    /// Called on the main actor once all awaited tiles have drawn the new content.
    nonisolated(unsafe) var onAwaitDone: (@MainActor () -> Void)?

    func update(store: Store? = nil, zoom: Double? = nil) {
        state.withLock {
            if let store { $0.store = store; $0.generation += 1 }
            if let zoom { $0.zoom = zoom; $0.awaiting = [] } // zoom change redraws everything; stop waiting
        }
    }

    /// Wait until the given tiles (layer points) have been drawn from the current store.
    func await(tiles: [CGRect]) {
        state.withLock { $0.awaiting = tiles; $0.awaitGeneration = $0.generation }
    }

    func draw(_ layer: CALayer, in ctx: CGContext) {
        let s = state.withLock { $0 }
        let tileRect = ctx.boundingBoxOfClipPath
        defer { tileDrawn(tileRect, generation: s.generation) }
        let doc = s.store.document
        ctx.saveGState()
        defer { ctx.restoreGState() }
        if !layer.contentsAreFlipped() {
            ctx.translateBy(x: 0, y: layer.bounds.height)
            ctx.scaleBy(x: 1, y: -1)
        }
        ctx.scaleBy(x: s.zoom, y: s.zoom)
        ctx.translateBy(x: -doc.x, y: -doc.y)
        let rect = ctx.boundingBoxOfClipPath.insetBy(dx: -1, dy: -1)
        Renderer.drawBackground(doc, in: rect, ctx: ctx)
        Renderer.drawStrokes(s.store, in: rect, ctx: ctx)
        Renderer.drawPageBorders(doc, in: rect, ctx: ctx, zoom: s.zoom)
        if doc.config.format.showOriginIndicator {
            Renderer.drawOriginIndicator(ctx: ctx, zoom: s.zoom)
        }
    }

    private func tileDrawn(_ r: CGRect, generation: Int) {
        let done = state.withLock { st -> Bool in
            guard !st.awaiting.isEmpty, generation >= st.awaitGeneration else { return false }
            st.awaiting.removeAll { r.insetBy(dx: -1, dy: -1).contains($0) }
            return st.awaiting.isEmpty
        }
        if done { DispatchQueue.main.async { [cb = onAwaitDone] in MainActor.assumeIsolated { cb?() } } }
    }
}
