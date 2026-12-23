public import MnoteEngine
import simd

/// The host owned view onto the document: surface = document * zoom - offset. Sizes in points.
public nonisolated struct CanvasCamera: Equatable, Sendable {
    public static let zoomRange: ClosedRange<Double> = 0.2...6

    public var offset: SIMD2<Double> = .zero
    public var zoom: Double = 1
    public var size: SIMD2<Double> = .zero
    public var scale: Double = 2

    public init(offset: SIMD2<Double> = .zero, zoom: Double = 1, size: SIMD2<Double> = .zero, scale: Double = 2) {
        self.offset = offset
        self.zoom = zoom
        self.size = size
        self.scale = scale
    }

    public func documentPoint(_ surface: SIMD2<Double>) -> SIMD2<Double> { (surface + offset) / zoom }
    public func surfacePoint(_ document: SIMD2<Double>) -> SIMD2<Double> { document * zoom - offset }

    /// The visible part of the document.
    public var viewport: DocumentRect {
        DocumentRect(min: documentPoint(.zero), max: documentPoint(size))
    }

    /// Zoom so that the document point under `anchor` (surface points) stays there.
    public mutating func zoom(to newZoom: Double, anchor: SIMD2<Double>) {
        let doc = documentPoint(anchor)
        zoom = newZoom.clamped(to: Self.zoomRange)
        offset = doc * zoom - anchor
    }

    public var ffi: MnoteCamera {
        MnoteCamera(
            offset_x: offset.x, offset_y: offset.y, zoom: zoom, scale_factor: scale,
            width: size.x, height: size.y)
    }
}

public nonisolated struct DocumentRect: Equatable, Sendable {
    public var min: SIMD2<Double>
    public var max: SIMD2<Double>

    public init(min: SIMD2<Double>, max: SIMD2<Double>) {
        self.min = min
        self.max = max
    }

    init(_ r: MnoteRect) {
        min = [r.x, r.y]
        max = [r.x + r.width, r.y + r.height]
    }

    var size: SIMD2<Double> { max - min }
    var isEmpty: Bool { !(max.x > min.x && max.y > min.y) }

    func intersection(_ other: DocumentRect) -> DocumentRect {
        DocumentRect(min: simd_max(min, other.min), max: simd_min(max, other.max))
    }
    func union(_ other: DocumentRect) -> DocumentRect {
        DocumentRect(min: simd_min(min, other.min), max: simd_max(max, other.max))
    }
    func insetBy(_ d: Double) -> DocumentRect {
        DocumentRect(min: min + d, max: max - d)
    }
    func contains(_ other: DocumentRect) -> Bool {
        other.min.x >= min.x && other.min.y >= min.y && other.max.x <= max.x && other.max.y <= max.y
    }
}

/// How far the view may scroll, derived from a frame so it can be applied at any zoom.
/// Mirrors `Camera::set_offset` of the engine.
nonisolated struct ScrollLimits: Equatable {
    var document: DocumentRect
    /// Overshoot beyond the document, in surface points.
    var before: SIMD2<Double>
    var after: SIMD2<Double>

    init(document: DocumentRect, before: SIMD2<Double>, after: SIMD2<Double>) {
        self.document = document
        self.before = before
        self.after = after
    }

    init(view: MnoteFrameView) {
        document = DocumentRect(view.page.doc_bounds)
        let zoom = view.camera.zoom
        let low = SIMD2(view.offset_min_x, view.offset_min_y)
        let high = SIMD2(view.offset_max_x, view.offset_max_y)
        let size = SIMD2(view.camera.width, view.camera.height)
        before = document.min * zoom - low
        after = high + size - document.max * zoom
        // A document smaller than the view hides the upper limit, assume it is symmetric.
        if high.x <= low.x { after.x = before.x }
        if high.y <= low.y { after.y = before.y }
    }

    func range(zoom: Double, size: SIMD2<Double>) -> (low: SIMD2<Double>, high: SIMD2<Double>) {
        let low = document.min * zoom - before
        let high = simd_max(document.max * zoom + after - size, low)
        return (low, high)
    }

    func clamp(_ camera: inout CanvasCamera) {
        let r = range(zoom: camera.zoom, size: camera.size)
        camera.offset = simd_clamp(camera.offset, r.low, r.high)
    }
}

/// The camera revision rules of docs/ffi.md.
nonisolated struct CameraSync {
    /// The result of the last `mnote_camera_set`.
    var lastSet: UInt64 = 0
    private var adopted: UInt64?
    private var stale: UInt64?

    /// Whether to take over the camera of a frame.
    mutating func shouldAdopt(revision: UInt64, hostSequence: UInt64) -> Bool {
        // The first frame tells where the document wants to be looked at.
        guard let seen = adopted else {
            adopted = revision
            return true
        }
        guard revision > seen else { return false }
        if hostSequence >= lastSet || stale.map({ revision > $0 }) == true {
            adopted = revision
            stale = nil
            return true
        }
        stale = revision
        return false
    }
}

extension Double {
    nonisolated func clamped(to range: ClosedRange<Double>) -> Double {
        Swift.min(Swift.max(self, range.lowerBound), range.upperBound)
    }
}
