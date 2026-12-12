// mnote — GPL-3.0-or-later. Port of rnote-engine pens/eraser.rs: one history entry per down…up.
import CoreGraphics
import Foundation
import MnoteCore

struct EraserState {
    /// Hover or current position (square centre).
    var pos: CGPoint?
    var last: CGPoint?
    var down = false
    var changed = false
}

extension Engine {
    func handleEraser(_ s: InputSample) {
        switch s.phase {
        case .down:
            guard !eraser.down else { return }
            endText()
            eraser = EraserState(pos: s.pos, last: nil, down: true, changed: false)
            erase(to: s.pos)
        case .move:
            if eraser.down { erase(to: s.pos) }
        case .up:
            if eraser.down {
                erase(to: s.pos)
                endEraser()
            }
        case .proximity:
            if !eraser.down { eraser.pos = s.pos }
        case .cancel:
            if eraser.down { endEraser() }
            eraser.pos = nil
        }
    }

    func endEraser() {
        let changed = eraser.changed
        eraser = EraserState()
        guard changed else { return }
        resizeAutoexpand()
        record()
    }

    /// Erases along the line from the previous position so fast strokes leave no gaps.
    private func erase(to p: CGPoint) {
        let w = config.eraser.width
        let from = eraser.last ?? p
        let n = max(1, Int((Geo.distance(from, p) / max(w * 0.5, 1)).rounded(.up)))
        for i in 1...n { erase(at: Geo.lerp(from, p, Double(i) / Double(n))) }
        eraser.last = p
        eraser.pos = p
    }

    private func erase(at p: CGPoint) {
        let w = config.eraser.width
        let rect = CGRect(x: p.x - w / 2, y: p.y - w / 2, width: w, height: w)
        for key in store.strokes.keys {
            guard let b = bounds(of: key), b.touches(rect), let stroke = store.strokes[key] else { continue }
            if config.eraser.style == .split, case .brush(let brush) = stroke {
                guard !brush.path.hittest(rect, loosened: brush.style.lineWidth * 0.5).isEmpty else { continue }
                let pieces = brush.split(byHitRect: rect)
                let layer = layer(of: key)
                removeStroke(key)
                for piece in pieces { insertStroke(.brush(piece), layer: layer) }
                eraser.changed = true
            } else if stroke.intersects(rect: rect) {
                removeStroke(key)
                eraser.changed = true
            }
        }
    }
}
