// mnote — GPL-3.0-or-later. Port of rnote-engine pens/selector (selecting, translate / rotate / resize, selection operations).
import CoreGraphics
import Foundation
import MnoteCore

enum Corner: CaseIterable { case topLeft, topRight, bottomRight, bottomLeft }

enum ModifyState: Equatable {
    case idle
    case translate(current: CGPoint, corner: Corner)
    case rotate(center: CGPoint, current: Double)
    case resize(corner: Corner, startBounds: CGRect, startPos: CGPoint)
}

struct SelectorState {
    /// The lasso while selecting (shape depends on the style).
    var selecting: [CGPoint]?
    var modify = ModifyState.idle
    var changed = false
}

extension Engine {
    static let translateThreshold = 1.414
    static let rotateThreshold = 0.2 * Double.pi / 180
    static let handleSize = 18.0
    static let duplicateOffset = CGVector(dx: 32, dy: 32)

    // MARK: Handles (document coordinates)

    private var handleExtent: Double { Self.handleSize / store.camera.zoom }

    func resizeHandle(_ corner: Corner, of b: CGRect) -> CGRect {
        let n = handleExtent
        switch corner {
        case .topLeft: return CGRect(x: b.minX - n, y: b.minY - n, width: n, height: n)
        case .topRight: return CGRect(x: b.maxX, y: b.minY - n, width: n, height: n)
        case .bottomRight: return CGRect(x: b.maxX, y: b.maxY, width: n, height: n)
        case .bottomLeft: return CGRect(x: b.minX - n, y: b.maxY, width: n, height: n)
        }
    }

    func rotateHandle(of b: CGRect) -> CGRect {
        let n = handleExtent
        return CGRect(x: b.maxX, y: b.midY - n / 2, width: n, height: n)
    }

    private func corner(_ c: Corner, of b: CGRect) -> CGPoint {
        switch c {
        case .topLeft: CGPoint(x: b.minX, y: b.minY)
        case .topRight: CGPoint(x: b.maxX, y: b.minY)
        case .bottomRight: CGPoint(x: b.maxX, y: b.maxY)
        case .bottomLeft: CGPoint(x: b.minX, y: b.maxY)
        }
    }

    private func opposite(_ c: Corner) -> Corner {
        switch c { case .topLeft: .bottomRight; case .topRight: .bottomLeft; case .bottomRight: .topLeft; case .bottomLeft: .topRight }
    }

    // MARK: Pen events

    func handleSelector(_ s: InputSample) {
        switch s.phase {
        case .down:
            if selection.isEmpty {
                guard selector.selecting == nil else { return }
                endText()
                selector.selecting = [s.pos]
            } else if selector.modify == .idle {
                beginModify(s)
            }
        case .move:
            if selector.selecting != nil { extendLasso(s.pos) } else if selector.modify != .idle { continueModify(s) }
        case .up:
            if selector.selecting != nil { finishSelecting() } else if selector.modify != .idle { endModify() }
        case .cancel:
            selector.selecting = nil
            if selector.modify != .idle { endModify() }
        case .proximity: break
        }
    }

    private func extendLasso(_ p: CGPoint) {
        guard var path = selector.selecting else { return }
        switch config.selector.style {
        case .rectangle: path = [path[0], p]
        case .single: path = [p]
        case .polygon, .intersectingPath: path.append(p)
        }
        selector.selecting = path
        expandAutoexpand()
    }

    private func finishSelecting() {
        guard let path = selector.selecting else { return }
        selector.selecting = nil
        var keys: [StrokeKey] = []
        switch config.selector.style {
        case .polygon:
            if path.count >= 3 { keys = store.drawOrder.filter { store.strokes[$0]?.isContained(in: path) == true } }
        case .rectangle:
            if path.count == 2, let r = CGRect.bounding(of: path) {
                keys = store.drawOrder.filter { bounds(of: $0).map(r.encloses) == true }
            }
        case .single:
            if let p = path.last, let k = topStroke(at: p) { keys = [k] }
        case .intersectingPath:
            if path.count >= 3 { keys = store.drawOrder.filter { store.strokes[$0]?.intersects(path: path) == true } }
        }
        selectKeys(keys)
    }

    private func beginModify(_ s: InputSample) {
        guard let b = selectionBounds else { return }
        let hit = topStroke(at: s.pos)
        if s.modifiers.contains(.shift), let k = hit, !selection.contains(k) {
            selectKeys(selection + [k])
        } else if rotateHandle(of: b).contains(s.pos) {
            selector.modify = .rotate(center: CGPoint(x: b.midX, y: b.midY), current: atan2(s.pos.y - b.midY, s.pos.x - b.midX))
        } else if let c = Corner.allCases.first(where: { resizeHandle($0, of: b).contains(s.pos) }) {
            selector.modify = .resize(corner: c, startBounds: b, startPos: s.pos)
        } else if config.selector.style == .single, let k = hit, !selection.contains(k) {
            selectKeys(selection + [k])
        } else if b.contains(s.pos) {
            let c = Corner.allCases.min { Geo.distance(corner($0, of: b), s.pos) < Geo.distance(corner($1, of: b), s.pos) }!
            selector.modify = .translate(current: s.pos, corner: c)
        } else {
            clearSelection()
        }
    }

    private func continueModify(_ s: InputSample) {
        guard var b = selectionBounds else { return }
        let zoom = store.camera.zoom
        switch selector.modify {
        case .idle: return
        case .translate(let current, let c):
            let from = corner(c, of: b)
            let to = snap(CGPoint(x: from.x + s.pos.x - current.x, y: from.y + s.pos.y - current.y))
            let d = CGVector(dx: to.x - from.x, dy: to.y - from.y)
            if hypot(d.dx, d.dy) > Self.translateThreshold / zoom {
                for k in selection { modifyStroke(k) { $0.translate(by: d) } }
                selectionBounds = b.offsetBy(dx: d.dx, dy: d.dy)
                selector.modify = .translate(current: CGPoint(x: current.x + d.dx, y: current.y + d.dy), corner: c)
                selector.changed = true
            }
        case .rotate(let center, let current):
            let angle = atan2(s.pos.y - center.y, s.pos.x - center.x)
            var delta = angle - current
            if delta > .pi { delta -= 2 * .pi } else if delta < -.pi { delta += 2 * .pi }
            if abs(delta) > Self.rotateThreshold {
                for k in selection { modifyStroke(k) { $0.rotate(angle: delta, center: center) } }
                selectionBounds = bounds(of: selection)
                selector.modify = .rotate(center: center, current: angle)
                selector.changed = true
            }
        case .resize(let c, let start, let startPos):
            let lock = config.selector.resizeLockAspectRatio || s.modifiers.contains(.control)
            let from = corner(c, of: start), pivot = corner(opposite(c), of: start)
            var d = CGPoint(x: s.pos.x - startPos.x, y: s.pos.y - startPos.y)
            if !lock {
                let snapped = snap(CGPoint(x: from.x + d.x, y: from.y + d.y))
                d = CGPoint(x: snapped.x - from.x, y: snapped.y - from.y)
            }
            // Offset growing the selection, per corner.
            switch c {
            case .topLeft: d = CGPoint(x: -d.x, y: -d.y)
            case .topRight: d = CGPoint(x: d.x, y: -d.y)
            case .bottomLeft: d = CGPoint(x: -d.x, y: d.y)
            case .bottomRight: break
            }
            if lock {
                let mean = (d.x + d.y) / 2, startMean = (start.width + start.height) / 2
                d = CGPoint(x: start.width * mean / startMean, y: start.height * mean / startMean)
            }
            let minExtent = 2 / zoom
            let scale = CGSize(width: max(start.width + d.x, minExtent) / b.width, height: max(start.height + d.y, minExtent) / b.height)
            guard scale.width.isFinite, scale.height.isFinite else { return }
            for k in selection { modifyStroke(k) { $0.scale(by: scale, anchor: pivot) } }
            b = CGRect(x: pivot.x + (b.minX - pivot.x) * scale.width, y: pivot.y + (b.minY - pivot.y) * scale.height,
                       width: b.width * scale.width, height: b.height * scale.height)
            selectionBounds = b
            selector.changed = true
        }
        expandAutoexpand()
    }

    func endModify() {
        selector.modify = .idle
        guard selector.changed else { return }
        selector.changed = false
        selectionBounds = bounds(of: selection)
        resizeAutoexpand()
        record()
    }

    // MARK: Selection operations

    /// Replaces the selection (empty clears it).
    func selectKeys(_ keys: [StrokeKey]) {
        selection = keys
        selectionBounds = bounds(of: keys)
        if keys.isEmpty { selector = SelectorState() }
        invalidateOverlay()
    }

    func clearSelection() {
        markDirty(selectionBounds?.loosened(by: Self.handleSize / store.camera.zoom))
        selection = []
        selectionBounds = nil
        selector = SelectorState()
        invalidateOverlay()
    }

    /// Selects every stroke and switches to the selector (Ctrl-A).
    public func selectAll() {
        setPenStyle(.selector)
        selectKeys(store.drawOrder)
    }

    public func deselect() { clearSelection() }

    public func trashSelection() {
        guard !selection.isEmpty else { return }
        for k in selection { removeStroke(k) }
        clearSelection()
        resizeAutoexpand()
        record()
    }

    /// Copies the selection, offset by 32 px, and selects the copies (Ctrl-D).
    public func duplicateSelection() {
        guard !selection.isEmpty else { return }
        let copies = selection.compactMap { k -> StrokeKey? in
            guard var s = store.strokes[k] else { return nil }
            s.translate(by: Self.duplicateOffset)
            return insertStroke(s, layer: layer(of: k))
        }
        selectKeys(copies)
        resizeAutoexpand()
        record()
    }

    /// Moves the selection by `delta` document points.
    public func nudgeSelection(_ delta: CGVector) {
        guard !selection.isEmpty else { return }
        for k in selection { modifyStroke(k) { $0.translate(by: delta) } }
        selectionBounds = bounds(of: selection)
        resizeAutoexpand()
        record()
        invalidateOverlay()
    }

    /// Stroke color of brush/shape strokes, text color of text.
    public func setSelectionStrokeColor(_ color: RGBA) {
        applyToSelection { s in
            switch s {
            case .brush(var b): b.style = b.style.with(stroke: color, fill: b.style.colors.fill); s = .brush(b)
            case .shape(var x): x.style = x.style.with(stroke: color, fill: x.style.colors.fill); s = .shape(x)
            case .text(var t): t.textStyle.color = color; s = .text(t)
            default: break
            }
        }
    }

    public func setSelectionFillColor(_ color: RGBA) {
        applyToSelection { s in
            switch s {
            case .brush(var b): b.style = b.style.with(stroke: b.style.colors.stroke, fill: color); s = .brush(b)
            case .shape(var x): x.style = x.style.with(stroke: x.style.colors.stroke, fill: color); s = .shape(x)
            default: break
            }
        }
    }

    /// Inverts the perceived brightness of all colors of the selection (for dark/light switching).
    public func invertSelectionBrightness() {
        applyToSelection { s in
            func inv(_ c: RGBA?) -> RGBA? { c?.invertedBrightness }
            switch s {
            case .brush(var b): b.style = b.style.with(stroke: inv(b.style.colors.stroke), fill: inv(b.style.colors.fill)); s = .brush(b)
            case .shape(var x): x.style = x.style.with(stroke: inv(x.style.colors.stroke), fill: inv(x.style.colors.fill)); s = .shape(x)
            case .text(var t): t.textStyle.color = t.textStyle.color.invertedBrightness; s = .text(t)
            default: break
            }
        }
    }

    private func applyToSelection(_ body: (inout Stroke) -> Void) {
        guard !selection.isEmpty else { return }
        for k in selection { modifyStroke(k, body) }
        record()
        invalidateOverlay()
    }
}
