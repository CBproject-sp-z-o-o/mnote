// mnote — GPL-3.0-or-later. Port of rnote-engine Document::snap_position (pattern grid + page corners).
import CoreGraphics
import Foundation
import MnoteCore

extension Engine {
    static let documentSnapDistance = 10.0

    /// Snaps to the background pattern, and to the page grid within 10 px (no-op unless `config.snapPositions`).
    public func snap(_ p: CGPoint) -> CGPoint {
        guard config.snapPositions else { return p }
        let cfg = store.document.config
        let page = CGSize(width: cfg.format.width, height: cfg.format.height)
        let size = cfg.background.patternSize
        let onPage = CGPoint(x: Self.snapToGrid(p.x, page.width), y: Self.snapToGrid(p.y, page.height))
        var out: CGPoint
        switch cfg.background.pattern {
        case .none: out = p
        case .lines: out = CGPoint(x: p.x, y: Self.snapToGrid(p.y, size.height))
        case .grid, .dots: out = CGPoint(x: Self.snapToGrid(p.x, size.width), y: Self.snapToGrid(p.y, size.height))
        case .isometricGrid, .isometricDots: out = Self.snapToIsometric(p, spacing: size.height)
        }
        if abs(onPage.x - p.x) < Self.documentSnapDistance { out.x = onPage.x }
        if abs(onPage.y - p.y) < Self.documentSnapDistance { out.y = onPage.y }
        return out
    }

    private static func snapToGrid(_ v: Double, _ size: Double) -> Double { size > 0 ? size * (v / size).rounded() : v }

    private static func snapToIsometric(_ p: CGPoint, spacing: Double) -> CGPoint {
        let columnWidth = spacing * 3.0.squareRoot()
        let rowHeight = spacing * 0.5
        let q = p.x / columnWidth + p.y / spacing
        let r = p.x / columnWidth - p.y / spacing
        let s = -q - r
        var rq = q.rounded(), rr = r.rounded()
        let rs = s.rounded()
        let (dq, dr, ds) = (abs(rq - q), abs(rr - r), abs(rs - s))
        if dq > dr && dq > ds { rq = -rr - rs } else if dr > ds { rr = -rq - rs }
        return CGPoint(x: (rq + rr) * columnWidth * 0.5, y: (rq - rr) * rowHeight)
    }
}
