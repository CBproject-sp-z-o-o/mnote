import MnoteEngine
import MnoteCanvas

/// Where to grab the selection, in surface points: from the handles the engine draws.
/// Used by the tests and the demo.
struct SelectionHandles {
    var bottomRight, rotate, inside: SIMD2<Double>

    init?(_ view: MnoteFrameView, camera: CanvasCamera) {
        var squares: [SIMD2<Double>] = [], circles: [SIMD2<Double>] = []
        for item in UnsafeBufferPointer(start: view.items, count: view.item_count)
        where item.kind == MnoteOverlayKind_Stroke.rawValue {
            let path = (0..<item.path_len).map { view.path[item.path_start + $0] }
            let points = path.compactMap { e -> SIMD2<Double>? in
                switch e.verb {
                case MnotePathVerb_Move.rawValue, MnotePathVerb_Line.rawValue: SIMD2(e.points.0, e.points.1)
                case MnotePathVerb_Cubic.rawValue: SIMD2(e.points.4, e.points.5)
                default: nil
                }
            }
            guard let first = points.first else { continue }
            let low = points.reduce(first) { SIMD2(min($0.x, $1.x), min($0.y, $1.y)) }
            let high = points.reduce(first) { SIMD2(max($0.x, $1.x), max($0.y, $1.y)) }
            let size = (high - low) * camera.zoom
            guard size.x < 40, abs(size.x - size.y) < 1 else { continue }
            let middle = (low + high) / 2 * camera.zoom - camera.offset
            // The resize handles are rounded squares, the rotation handle is a circle.
            if !path.contains(where: { $0.verb == MnotePathVerb_Line.rawValue }) {
                circles.append(middle)
            } else {
                squares.append(middle)
            }
        }
        guard let rotate = circles.first, let first = squares.first else { return nil }
        bottomRight = squares.reduce(first) { $1.x + $1.y > $0.x + $0.y ? $1 : $0 }
        self.rotate = rotate
        // Left of the rotation handle, inside the selection.
        inside = [rotate.x - 60, rotate.y]
    }
}
