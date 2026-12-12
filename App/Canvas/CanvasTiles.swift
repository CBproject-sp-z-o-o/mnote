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
    struct State: Sendable { var store = Store(); var zoom = 1.0 }
    private let state = Mutex(State())

    func update(store: Store? = nil, zoom: Double? = nil) {
        state.withLock {
            if let store { $0.store = store }
            if let zoom { $0.zoom = zoom }
        }
    }

    func draw(_ layer: CALayer, in ctx: CGContext) {
        let s = state.withLock { $0 }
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
}
