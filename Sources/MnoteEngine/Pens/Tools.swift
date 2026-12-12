// mnote — GPL-3.0-or-later. Port of rnote-engine pens/tools: vertical space, offset camera, zoom, laser.
import CoreGraphics
import Foundation
import MnoteCore

struct ToolsState {
    struct VerticalSpace { var startY: Double; var posY: Double; var keys: [StrokeKey] }
    struct ZoomDrag { var startSurface: CGPoint; var currentSurface: CGPoint }
    var verticalSpace: VerticalSpace?
    var offsetStart: CGPoint?
    var zoom: ZoomDrag?
    var laserDown = false

    var isActive: Bool { verticalSpace != nil || offsetStart != nil || zoom != nil || laserDown }
}

extension Engine {
    /// Rnote `Camera::DRAG_ZOOM_MAGN_ZOOM_FACTOR`.
    static let dragZoomFactor = 0.005
    static let verticalSpaceThreshold = 0.1
    static let verticalSpaceSnapStartDistance = 10.0

    func handleTools(_ s: InputSample) {
        switch config.tools.style {
        case .verticalSpace: verticalSpace(s)
        case .offsetCamera: offsetCamera(s)
        case .zoom: zoomTool(s)
        case .laser: laser(s)
        }
    }

    func endTool(time: TimeInterval) {
        if tools.verticalSpace != nil {
            resizeAutoexpand()
            record()
        }
        tools = ToolsState()
    }

    // MARK: Vertical space

    private func verticalSpace(_ s: InputSample) {
        switch s.phase {
        case .down:
            guard tools.verticalSpace == nil else { return }
            let f = store.document.config.format
            let t = config.tools
            let yMax = ((s.pos.y / f.height).rounded(.down) + 1) * f.height
            let column = (s.pos.x / f.width).rounded(.down)
            let (x0, x1) = t.verticalSpaceLimitToPageColumn ? (column * f.width, (column + 1) * f.width) : (-Double.infinity, Double.infinity)
            let y1 = t.verticalSpaceLimitToPageBottom ? yMax : Double.infinity
            let keys = store.strokes.keys.filter { k in
                guard let b = bounds(of: k) else { return false }
                return b.maxX >= x0 && b.minX <= x1 && b.maxY >= s.pos.y && b.minY <= y1
            }
            tools.verticalSpace = .init(startY: s.pos.y, posY: s.pos.y, keys: keys)
        case .move:
            guard var v = tools.verticalSpace else { return }
            let dy = abs(s.pos.y - v.startY) < Self.verticalSpaceSnapStartDistance ? v.startY - v.posY : snap(s.pos).y - v.posY
            if abs(dy) > Self.verticalSpaceThreshold {
                for k in v.keys { modifyStroke(k) { $0.translate(by: CGVector(dx: 0, dy: dy)) } }
                v.posY += dy
                tools.verticalSpace = v
            }
            expandAutoexpand()
        case .up, .cancel:
            endTool(time: s.time)
        case .proximity: break
        }
    }

    // MARK: Offset camera

    private func offsetCamera(_ s: InputSample) {
        switch s.phase {
        case .down: tools.offsetStart = s.pos
        case .move:
            guard let start = tools.offsetStart else { return }
            let z = store.camera.zoom, o = store.camera.offset
            setOffset(CGPoint(x: o.x - (s.pos.x - start.x) * z, y: o.y - (s.pos.y - start.y) * z))
        case .up, .cancel: tools.offsetStart = nil
        case .proximity: break
        }
    }

    // MARK: Zoom

    private func surface(_ p: CGPoint) -> CGPoint {
        let c = store.camera
        return CGPoint(x: p.x * c.zoom - c.offset.x, y: p.y * c.zoom - c.offset.y)
    }

    private func zoomTool(_ s: InputSample) {
        switch s.phase {
        case .down:
            let p = surface(s.pos)
            tools.zoom = .init(startSurface: p, currentSurface: p)
        case .move:
            guard var drag = tools.zoom else { return }
            let c = store.camera
            let now = surface(s.pos)
            // Dragging down zooms out, up zooms in.
            let z = c.zoom * (1 - (now.y - drag.currentSurface.y) * Self.dragZoomFactor)
            drag.currentSurface = now
            tools.zoom = drag
            guard Camera.zoomRange.contains(z) else { return }
            setZoom(z, anchor: drag.startSurface)
        case .up, .cancel: tools.zoom = nil
        case .proximity: break
        }
    }

    // MARK: Laser

    private func laser(_ s: InputSample) {
        switch s.phase {
        case .down, .move:
            if s.phase == .down { tools.laserDown = true }
            guard tools.laserDown else { return }
            laserTrail.removeAll { s.time - $0.time >= LaserPoint.fadeDuration }
            laserTrail.append(LaserPoint(pos: s.pos, time: s.time, isStart: s.phase == .down))
        case .up, .cancel: tools.laserDown = false
        case .proximity: break
        }
    }
}
