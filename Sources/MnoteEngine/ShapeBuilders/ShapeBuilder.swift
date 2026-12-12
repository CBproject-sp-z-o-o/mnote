// mnote — GPL-3.0-or-later.
// Port of rnote-compose/src/builders/* (all but the pen-path builders) as one state machine.
import CoreGraphics
import Foundation
import MnoteCore

/// Serialized names match Rnote's `shapebuilder_type`.
public enum ShapeBuilderType: String, Sendable, Hashable, CaseIterable {
    case line, arrow, rectangle, grid
    case coordSystem2D = "coord_system_2d"
    case coordSystem3D = "coord_system_3d"
    case quadrantCoordSystem2D = "quadrant_coord_system_2d"
    case ellipse
    case fociEllipse = "foci_ellipse"
    case quadbez, cubbez, polyline, polygon
}

public enum ShapeBuilderProgress: Sendable, Hashable {
    case inProgress
    /// Emit these shapes as strokes and keep building (no Rnote builder currently uses it).
    case emit([Shape])
    /// Emit these shapes (possibly none) and end the gesture.
    case finished([Shape])
}

/// Keys that end polyline/polygon building.
public enum ShapeBuilderKey: Sendable, Hashable { case escape, enter }

/// Create it from the pen-down sample that starts the gesture (that sample is *not* fed to `handle`, like Rnote's shaper),
/// then feed every following sample. `.down`/`.move` count as Rnote's "Down" (pen pressed), `.up` as "Up",
/// `.proximity` as "Proximity", `.cancel` aborts without emitting. Snap positions before passing them in.
public struct ShapeBuilder: Sendable {
    public let type: ShapeBuilderType
    private var state: State

    private enum PenState: Sendable { case down, up, proximity }

    private struct Poly: Sendable {
        var start: CGPoint, current: CGPoint
        var path: [CGPoint] = []
        var pen = PenState.down
        var penPos: CGPoint
        var finish = false
    }

    private struct Grid: Sendable {
        enum Stage: Sendable { case firstCell, firstCellDone, spanning }
        var start: CGPoint, current: CGPoint
        var cell = CGPoint.zero
        var stage = Stage.firstCell
    }

    private enum State: Sendable {
        case drag(start: CGPoint, current: CGPoint)
        /// Bezier / foci builders: points placed so far; `held` while the pen is down on the last one.
        case staged(points: [CGPoint], held: Bool)
        case grid(Grid)
        case poly(Poly)
    }

    public init(type: ShapeBuilderType, start: CGPoint) {
        self.type = type
        switch type {
        case .line, .arrow, .rectangle, .ellipse, .coordSystem2D, .coordSystem3D, .quadrantCoordSystem2D: state = .drag(start: start, current: start)
        case .quadbez, .cubbez: state = .staged(points: [start, start], held: true)
        case .fociEllipse: state = .staged(points: [start], held: true)
        case .grid: state = .grid(Grid(start: start, current: start))
        case .polyline, .polygon: state = .poly(Poly(start: start, current: start, penPos: start))
        }
    }

    public init(type: ShapeBuilderType, firstSample: InputSample) { self.init(type: type, start: firstSample.pos) }

    private static let finishThreshold = 8.0
    private static let gridFirstCellMin = 2.0
    private static let gridMax = 100

    /// Number of points a staged builder needs before the pen-up that finishes it.
    private var stagedCount: Int { type == .cubbez ? 4 : 3 }

    // MARK: Events

    public mutating func handle(_ sample: InputSample, constraints: Constraints) -> ShapeBuilderProgress {
        if sample.phase == .cancel { return .finished([]) }
        // Ctrl temporarily flips the persistent switch (Rnote shaper).
        var c = constraints
        c.enabled = constraints.enabled != sample.modifiers.contains(.control)
        var hv = c
        hv.ratios.formUnion([.horizontal, .vertical])
        let pos = sample.pos

        switch state {
        case .drag(let start, _):
            // Rect, ellipse and the axis systems follow the user's ratios as-is; the rest always allow H/V.
            let k = [.line, .arrow].contains(type) ? hv : c
            switch sample.phase {
            case .down, .move: state = .drag(start: start, current: k.constrain(sub(pos, start)).offset(by: start))
            case .up: return .finished(dragShapes())
            default: break
            }

        case .staged(var pts, let held):
            switch sample.phase {
            case .down, .move:
                if held {
                    pts[pts.count - 1] = place(pts.count - 1, pts, pos, hv, appending: false)
                    state = .staged(points: pts, held: true)
                } else {
                    pts.append(place(pts.count, pts, pos, hv, appending: true))
                    state = .staged(points: pts, held: true)
                }
            case .up where held:
                if pts.count == stagedCount { return .finished(stagedShape(pts).map { [$0] } ?? []) }
                pts[pts.count - 1] = place(pts.count - 1, pts, pos, hv, appending: false)
                state = .staged(points: pts, held: false)
            default: break
            }

        case .grid(var g):
            switch (g.stage, sample.phase) {
            case (.firstCell, .down), (.firstCell, .move): g.current = c.constrain(sub(pos, g.start)).offset(by: g.start)
            case (.firstCell, .up):
                let cell = c.constrain(sub(pos, g.start))
                if abs(cell.x) < Self.gridFirstCellMin || abs(cell.y) < Self.gridFirstCellMin { return .finished([]) }
                g.current = cell.offset(by: g.start)
                g.stage = .firstCellDone
            case (.firstCellDone, .down), (.firstCellDone, .move):
                g.cell = sub(g.current, g.start)
                g.current = c.constrain(sub(pos, g.start)).offset(by: g.start)
                g.stage = .spanning
            case (.spanning, .down), (.spanning, .move): g.current = pos // already snapped to the cell grid by the lines
            case (.spanning, .up): return .finished(gridLines(g))
            default: break
            }
            state = .grid(g)

        case .poly(var p):
            switch sample.phase {
            case .down, .move:
                if p.pen != .down, Geo.distance(pos, p.path.last ?? p.start) < Self.finishThreshold { p.finish = true }
                p.pen = .down
                p.penPos = pos
                let last = p.path.last ?? p.start
                p.current = hv.constrain(sub(pos, last)).offset(by: last)
            case .up:
                if p.finish { return .finished([polyShape(p)]) }
                if p.pen == .down { p.path.append(p.current) }
                p.pen = .up
                p.penPos = pos
            case .proximity:
                p.pen = .proximity
                p.penPos = pos
            case .cancel: break
            }
            state = .poly(p)
        }
        return .inProgress
    }

    /// Enter/Escape: finishes polyline and polygon with what has been placed (other builders ignore keys).
    public mutating func handleKey(_ key: ShapeBuilderKey) -> ShapeBuilderProgress {
        if case .poly(let p) = state { return .finished([polyShape(p)]) }
        return .inProgress
    }

    // MARK: Preview

    /// What to draw while building.
    public var preview: [Shape] {
        switch state {
        case .drag: return dragShapes()
        case .grid(let g): return gridLines(g)
        case .staged(let pts, _):
            switch (type, pts.count) {
            case (.cubbez, 3): return [.cubBez(start: pts[0], cp1: pts[1], cp2: pts[2], end: pts[2])] // Rnote shows this intermediate curve
            default: return pts.count == stagedCount ? stagedShape(pts).map { [$0] } ?? [] : []
            }
        case .poly(let p):
            var q = p
            if !p.finish { q.path.append(p.current) }
            return [polyShape(q)]
        }
    }

    // MARK: Shapes

    private func sub(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x - b.x, y: a.y - b.y) }

    /// Constrained position of staged point `i` given the points so far (`pts` holds `i` entries before it, or `i + 1` when not appending).
    private func place(_ i: Int, _ pts: [CGPoint], _ pos: CGPoint, _ hv: Constraints, appending: Bool) -> CGPoint {
        func rel(_ ref: CGPoint) -> CGPoint { hv.constrain(sub(pos, ref)).offset(by: ref) }
        if type == .fociEllipse {
            switch i {
            case 0: return pos
            case 1: return rel(pts[0])
            default: return appending ? rel(pts[1]) : pos // dragging the ellipse point is free
            }
        }
        return rel(pts[i - 1])
    }

    private func dragShapes() -> [Shape] {
        guard case .drag(let s, let e) = state else { return [] }
        switch type {
        case .line: return [.line(start: s, end: e)]
        case .arrow: return [.arrow(start: s, tip: e)]
        case .rectangle:
            let half = CGSize(width: abs(e.x - s.x) / 2, height: abs(e.y - s.y) / 2)
            return [.rect(TransformedRect(halfExtents: half, affine: CGAffineTransform(translationX: (s.x + e.x) / 2, y: (s.y + e.y) / 2)))]
        case .ellipse:
            return [.ellipse(radii: CGSize(width: abs(e.x - s.x), height: abs(e.y - s.y)), affine: CGAffineTransform(translationX: s.x, y: s.y))]
        case .coordSystem2D:
            // s = y tip, e = x tip
            let c = CGPoint(x: s.x, y: e.y)
            return [(c, s), (c, CGPoint(x: c.x, y: 2 * e.y - s.y)), (c, e), (c, CGPoint(x: 2 * s.x - e.x, y: c.y))].map { .line(start: $0, end: $1) }
        case .coordSystem3D:
            // s = z tip, e = y tip
            let c = CGPoint(x: s.x, y: e.y)
            let off = (Geo.distance(c, s) + Geo.distance(c, e)) / 4
            return [(c, s), (c, CGPoint(x: c.x, y: 2 * e.y - s.y)), (c, e), (c, CGPoint(x: 2 * s.x - e.x, y: c.y)),
                    (c, CGPoint(x: c.x - off, y: c.y + off)), (c, CGPoint(x: c.x + off, y: c.y - off))].map { .line(start: $0, end: $1) }
        case .quadrantCoordSystem2D:
            let c = CGPoint(x: s.x, y: e.y)
            return [(c, s), (c, e)].map { .line(start: $0, end: $1) }
        default: return []
        }
    }

    private func stagedShape(_ p: [CGPoint]) -> Shape? {
        switch type {
        case .quadbez: return p.count == 3 ? .quadBez(start: p[0], cp: p[1], end: p[2]) : nil
        case .cubbez: return p.count == 4 ? .cubBez(start: p[0], cp1: p[1], cp2: p[2], end: p[3]) : nil
        case .fociEllipse: return p.count == 3 ? Self.ellipse(foci: (p[0], p[1]), point: p[2]) : nil
        default: return nil
        }
    }

    /// Rnote `Ellipse::from_foci_and_point`.
    static func ellipse(foci f: (CGPoint, CGPoint), point: CGPoint) -> Shape {
        let sum = Geo.distance(point, f.0) + Geo.distance(point, f.1)
        let d = Geo.distance(f.0, f.1) / 2
        var major = sum / 2
        var minor = (major * major - d * d).squareRoot()
        let angle = atan2(f.1.y - f.0.y, f.1.x - f.0.x)
        if major == 0 { major = 1 }
        if minor == 0 || minor.isNaN { minor = 1 }
        let affine = CGAffineTransform(rotationAngle: angle).concatenating(CGAffineTransform(translationX: (f.0.x + f.1.x) / 2, y: (f.0.y + f.1.y) / 2))
        return .ellipse(radii: CGSize(width: major, height: minor), affine: affine)
    }

    private func polyShape(_ p: Poly) -> Shape {
        type == .polygon ? .polygon(start: p.start, path: p.path) : .polyline(start: p.start, path: p.path)
    }

    private func gridLines(_ g: Grid) -> [Shape] {
        let s = g.start
        if g.stage != .spanning {
            // outline of the first cell: ul->ll, ll->lr, lr->ur, ur->ul
            let ul = CGPoint(x: min(s.x, g.current.x), y: min(s.y, g.current.y)), lr = CGPoint(x: max(s.x, g.current.x), y: max(s.y, g.current.y))
            let ll = CGPoint(x: ul.x, y: lr.y), ur = CGPoint(x: lr.x, y: ul.y)
            return [(ul, ll), (ll, lr), (lr, ur), (ur, ul)].map { .line(start: $0, end: $1) }
        }
        let cx = (g.current.x - s.x) / g.cell.x, cy = (g.current.y - s.y) / g.cell.y
        if cx.sign == .minus || cy.sign == .minus || !cx.isFinite || !cy.isFinite { return [] }
        let cols = min(Int(cx.rounded(.down)), Self.gridMax), rows = min(Int(cy.rounded(.down)), Self.gridMax)
        let w = g.cell.x, h = g.cell.y
        var lines: [Shape] = []
        for c in 0..<cols { lines.append(.line(start: CGPoint(x: s.x + w * Double(c), y: s.y), end: CGPoint(x: s.x + w * Double(c + 1), y: s.y))) }
        for r in 0..<rows { lines.append(.line(start: CGPoint(x: s.x, y: s.y + h * Double(r)), end: CGPoint(x: s.x, y: s.y + h * Double(r + 1)))) }
        for r in 0..<rows {
            for c in 0..<cols {
                let corner = CGPoint(x: s.x + w * Double(c), y: s.y + h * Double(r))
                lines.append(.line(start: CGPoint(x: corner.x + w, y: corner.y), end: CGPoint(x: corner.x + w, y: corner.y + h)))
                lines.append(.line(start: CGPoint(x: corner.x, y: corner.y + h), end: CGPoint(x: corner.x + w, y: corner.y + h)))
            }
        }
        return lines
    }
}

private extension CGPoint {
    func offset(by o: CGPoint) -> CGPoint { CGPoint(x: x + o.x, y: y + o.y) }
}
