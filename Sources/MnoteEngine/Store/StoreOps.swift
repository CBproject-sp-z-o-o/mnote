// mnote — GPL-3.0-or-later. Store mutation helpers that keep the bounds cache and the dirty rect in sync.
import CoreGraphics
import Foundation
import MnoteCore

extension Stroke {
    /// Rnote `StrokeLayer::from(&Stroke)`.
    public var defaultLayer: StrokeLayer {
        switch self {
        case .vectorImage, .bitmapImage: .image
        default: .userLayer(0)
        }
    }
}

extension RGBA {
    /// Swaps the whiteness and blackness of the HWB representation (Rnote does it in Okhwb): hue is kept, light becomes dark.
    public var invertedBrightness: RGBA {
        let k = 1 - max(r, g, b) - min(r, g, b)
        func f(_ c: Double) -> Double { min(max(c + k, 0), 1) }
        return RGBA(r: f(r), g: f(g), b: f(b), a: a)
    }
}

extension Style {
    var colors: (stroke: RGBA?, fill: RGBA?) {
        switch self {
        case .smooth(let o): (o.strokeColor, o.fillColor)
        case .rough(let o): (o.strokeColor, o.fillColor)
        case .textured(let o): (o.strokeColor, nil)
        }
    }

    func with(stroke: RGBA?, fill: RGBA?) -> Style {
        switch self {
        case .smooth(var o): o.strokeColor = stroke; o.fillColor = fill; return .smooth(o)
        case .rough(var o): o.strokeColor = stroke; o.fillColor = fill; return .rough(o)
        case .textured(var o): o.strokeColor = stroke; return .textured(o)
        }
    }

    /// Next seed for consecutive emitted shapes.
    func advancingSeed() -> Style {
        switch self {
        case .smooth: return self
        case .rough(var o): o.seed = o.seed.map { $0 &+ 1 }; return .rough(o)
        case .textured(var o): o.seed = o.seed.map { $0 &+ 1 }; return .textured(o)
        }
    }

    func randomizingSeed() -> Style {
        switch self {
        case .smooth: return self
        case .rough(var o): o.seed = .random(in: 0...UInt64.max); return .rough(o)
        case .textured(var o): o.seed = .random(in: 0...UInt64.max); return .textured(o)
        }
    }
}

extension CGRect {
    /// Union of the rects; nil when empty.
    static func union<S: Sequence>(of rects: S) -> CGRect? where S.Element == CGRect {
        rects.reduce(nil) { (acc: CGRect?, r: CGRect) in acc.map { $0.union(r) } ?? r }
    }
}

extension Engine {
    func layer(of key: StrokeKey) -> StrokeLayer {
        key.index < store.chrono.slots.count ? store.chrono.slots[key.index].value?.layer ?? .userLayer(0) : .userLayer(0)
    }

    @discardableResult
    func insertStroke(_ stroke: Stroke, layer: StrokeLayer? = nil) -> StrokeKey {
        let key = store.insert(stroke, layer: layer ?? stroke.defaultLayer)
        markDirty(bounds(of: key))
        return key
    }

    func removeStroke(_ key: StrokeKey) {
        markDirty(bounds(of: key))
        store.remove(key)
        boundsCache[key] = nil
    }

    /// Mutates a stroke in place (no copy of its arrays) and invalidates old and new bounds.
    func modifyStroke(_ key: StrokeKey, _ body: (inout Stroke) -> Void) {
        guard var s = store.strokes[key] else { return }
        markDirty(bounds(of: key))
        store.strokes.slots[key.index].value = nil
        body(&s)
        store.strokes.slots[key.index].value = s
        boundsCache[key] = nil
        markDirty(bounds(of: key))
    }

    func bounds(of key: StrokeKey) -> CGRect? {
        if let b = boundsCache[key] { return b }
        guard let s = store.strokes[key] else { return nil }
        let b = s.bounds
        boundsCache[key] = b
        return b
    }

    func bounds(of keys: [StrokeKey]) -> CGRect? {
        CGRect.union(of: keys.compactMap { bounds(of: $0) })
    }

    /// Union of all stroke bounds.
    var contentBounds: CGRect? { bounds(of: store.strokes.keys) }

    /// Topmost stroke whose hitboxes contain `point`.
    func topStroke(at point: CGPoint, tolerance: Double = 0, where include: (Stroke) -> Bool = { _ in true }) -> StrokeKey? {
        let probe = CGRect(origin: point, size: .zero)
        return store.drawOrder.reversed().first { key in
            guard let b = bounds(of: key), b.loosened(by: tolerance).touches(probe), let s = store.strokes[key] else { return false }
            return include(s) && s.contains(point: point, tolerance: tolerance)
        }
    }

    // MARK: Whole-document operations

    /// Removes every stroke (undoable).
    public func clear() {
        resetPenState()
        for k in store.strokes.keys { removeStroke(k) }
        store.chronoCounter = 0
        boundsCache.removeAll()
        resizeToFitContent()
        returnToOrigin()
        record()
        invalidateAll()
    }

    /// Inserts imported strokes (default layer by kind unless `layer` is given), selects them and switches to the selector.
    @discardableResult
    public func insertStrokes(_ strokes: [Stroke], layer: StrokeLayer? = nil, select: Bool = true) -> [StrokeKey] {
        guard !strokes.isEmpty else { return [] }
        resetPenState()
        let keys = strokes.map { insertStroke($0, layer: layer) }
        resizeToFitContent()
        if select {
            setPenStyle(.selector)
            selectKeys(keys)
        }
        record()
        return keys
    }
}
