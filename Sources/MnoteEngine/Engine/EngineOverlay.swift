// mnote — GPL-3.0-or-later. Builds the `Overlay` description from the pen states.
import CoreGraphics
import Foundation
import MnoteCore

extension Engine {
    /// Everything to draw above the tiles right now.
    public var overlay: Overlay {
        var o = Overlay()
        let shaper = shaperPreview
        o.strokes = brushPreview + shaper.strokes
        o.shaperPoints = shaper.points
        if let b = selectionBounds, !selection.isEmpty {
            var rotationCenter: CGPoint?
            if case .rotate(let c, _) = selector.modify { rotationCenter = c }
            o.selection = SelectionOverlay(keys: selection, bounds: b, resizeHandles: Corner.allCases.map { resizeHandle($0, of: b) },
                                           rotateHandle: rotateHandle(of: b), rotationCenter: rotationCenter)
        }
        if penStyle == .eraser, let p = eraser.pos {
            let w = config.eraser.width
            o.eraser = CGRect(x: p.x - w / 2, y: p.y - w / 2, width: w, height: w)
        }
        if let path = selector.selecting {
            o.lasso = path
            o.lassoStyle = config.selector.style
        }
        o.laser = laserTrail
        o.typewriterBox = editingText.flatMap { bounds(of: $0) }
        if let v = tools.verticalSpace { o.verticalSpace = (v.startY, v.posY) }
        return o
    }

    /// Union of the areas `overlay` draws into, in document coordinates (for invalidating the canvas overlay).
    public func overlayExtent() -> CGRect? { overlayBounds() }

    /// Union of the areas `overlay` draws into (for invalidation).
    func overlayBounds() -> CGRect? {
        let o = overlay
        var rects: [CGRect?] = o.strokes.map { $0.bounds }
        if let s = o.selection { rects.append(s.bounds.union(s.rotateHandle).union(s.resizeHandles.reduce(s.bounds) { $0.union($1) })) }
        rects.append(o.eraser?.loosened(by: 2))
        rects.append(CGRect.bounding(of: o.lasso)?.loosened(by: 8))
        rects.append(CGRect.bounding(of: o.laser.map(\.pos))?.loosened(by: 8))
        rects.append(CGRect.bounding(of: o.shaperPoints)?.loosened(by: 8))
        rects.append(o.typewriterBox?.loosened(by: 20))
        if let v = o.verticalSpace {
            let d = store.document
            rects.append(CGRect(x: d.x, y: min(v.start, v.current) - 2, width: d.width, height: abs(v.current - v.start) + 4))
        }
        return CGRect.union(of: rects.compactMap { $0 })
    }
}
