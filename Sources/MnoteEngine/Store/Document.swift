// mnote — GPL-3.0-or-later. Port of rnote-engine document/mod.rs (layout resizing, pages) and camera.rs.
import CoreGraphics
import Foundation
import MnoteCore

extension Engine {
    static let shadowWidth = 12.0
    static let cameraOvershoot = 96.0

    // MARK: Document setters

    public func setFormat(_ format: Format) {
        store.document.config.format = format
        resizeToFitContent()
        invalidateAll()
    }

    public func setBackground(_ background: Background) {
        store.document.config.background = background
        invalidateAll()
    }

    public func setLayout(_ layout: Layout) {
        if store.document.config.layout != layout {
            store.document.config.layout = layout
            resizeToFitContent()
        } else {
            resizeAutoexpand()
        }
        invalidateAll()
    }

    // MARK: Resizing

    var viewport: CGRect {
        let c = store.camera
        return CGRect(x: c.offset.x / c.zoom, y: c.offset.y / c.zoom, width: c.size.width / c.zoom, height: c.size.height / c.zoom)
    }

    /// Resize after content changes: grows continuous / semi-infinite / infinite documents (fixed size never resizes).
    public func resizeAutoexpand() {
        switch store.document.config.layout {
        case .fixedSize: break
        case .continuousVertical: resizeContinuousVertical()
        case .semiInfinite: resizeSemiInfinite(includeContent: true)
        case .infinite: resizeInfinite(includeContent: true)
        }
    }

    /// Only grow to the viewport (after camera changes).
    func expandAutoexpand() {
        switch store.document.config.layout {
        case .fixedSize, .continuousVertical: break
        case .semiInfinite: resizeSemiInfinite(includeContent: false)
        case .infinite: resizeInfinite(includeContent: false)
        }
    }

    /// Resize to the content (after imports, format or layout changes). Fixed size: a whole number of pages.
    public func resizeToFitContent() {
        switch store.document.config.layout {
        case .fixedSize:
            let fh = store.document.config.format.height
            setDocumentBounds(x: 0, y: 0, width: store.document.config.format.width, height: (max(contentHeight, 1) / fh).rounded(.up) * fh)
        case .continuousVertical: resizeContinuousVertical()
        case .semiInfinite: resizeSemiInfinite(includeContent: true)
        case .infinite: resizeInfinite(includeContent: true)
        }
    }

    /// Rnote `calc_height`: extent of the content in y, always including y = 0.
    private var contentHeight: Double {
        guard let b = contentBounds else { return 0 }
        return max(b.maxY, 0) - min(b.minY, 0)
    }

    private func resizeContinuousVertical() {
        let f = store.document.config.format
        setDocumentBounds(x: 0, y: 0, width: f.width, height: contentHeight + f.height)
    }

    private func resizeSemiInfinite(includeContent: Bool) {
        let f = store.document.config.format
        let pad = CGSize(width: f.width * 2, height: f.height * 2)
        var nb = store.document.bounds
        var minimum = CGRect(x: viewport.minX, y: viewport.minY, width: viewport.width + pad.width, height: viewport.height + pad.height)
        let minX = max(minimum.minX, nb.minX), minY = max(minimum.minY, nb.minY)
        minimum = CGRect(x: minX, y: minY, width: minimum.maxX - minX, height: minimum.maxY - minY)
        if !nb.encloses(minimum) {
            nb = nb.union(CGRect(x: minimum.minX, y: minimum.minY, width: minimum.width + pad.width, height: minimum.height + pad.height))
        }
        if includeContent {
            let c = contentBounds ?? CGRect(x: 0, y: 0, width: f.width, height: f.height)
            nb = nb.union(CGRect(x: c.minX, y: c.minY, width: c.width + pad.width, height: c.height + pad.height))
        }
        setDocumentBounds(x: 0, y: 0, width: nb.maxX, height: nb.maxY)
    }

    private func resizeInfinite(includeContent: Bool) {
        let f = store.document.config.format
        let (px, py) = (f.width * 2, f.height * 2)
        var nb = store.document.bounds
        let minimum = viewport.insetBy(dx: -px, dy: -py)
        if !nb.encloses(minimum) { nb = nb.union(minimum.insetBy(dx: -px, dy: -py)) }
        if includeContent {
            let c = (contentBounds ?? CGRect(x: 0, y: 0, width: f.width, height: f.height)).insetBy(dx: -px, dy: -py)
            nb = nb.union(c)
        }
        setDocumentBounds(x: nb.minX, y: nb.minY, width: nb.width, height: nb.height)
    }

    private func setDocumentBounds(x: Double, y: Double, width: Double, height: Double) {
        func ne(_ a: Double, _ b: Double) -> Bool { abs(a - b) > 1e-9 * max(1, abs(a), abs(b)) }
        let d = store.document
        guard ne(d.x, x) || ne(d.y, y) || ne(d.width, width) || ne(d.height, height) else { return }
        store.document.x = x
        store.document.y = y
        store.document.width = width
        store.document.height = height
        invalidateAll()
    }

    // MARK: Pages (fixed size)

    @discardableResult public func addPage() -> Bool {
        guard store.document.config.layout == .fixedSize else { return false }
        store.document.height += store.document.config.format.height
        invalidateAll()
        return true
    }

    @discardableResult public func removePage() -> Bool {
        let fh = store.document.config.format.height
        guard store.document.config.layout == .fixedSize, store.document.height > fh else { return false }
        store.document.height -= fh
        invalidateAll()
        return true
    }

    // MARK: Camera

    /// The viewport camera; set `camera.size` from the canvas size (screen points).
    public var camera: Camera {
        get { store.camera }
        set {
            store.camera = newValue
            expandAutoexpand()
        }
    }

    /// Sets the scroll offset (screen coordinates), clamped to the document plus overshoot like Rnote.
    public func setOffset(_ offset: CGPoint) {
        let c = store.camera, d = store.document, z = c.zoom
        let over = Self.cameraOvershoot
        let (lo, hi): (CGPoint, CGPoint)
        switch d.config.layout {
        case .fixedSize, .continuousVertical:
            (lo, hi) = (CGPoint(x: d.x * z - over, y: d.y * z - over), CGPoint(x: (d.x + d.width) * z + over, y: (d.y + d.height) * z + over))
        case .semiInfinite:
            (lo, hi) = (CGPoint(x: d.x * z - over, y: d.y * z - over), CGPoint(x: (d.x + d.width) * z, y: (d.y + d.height) * z))
        case .infinite:
            (lo, hi) = (CGPoint(x: d.x * z, y: d.y * z), CGPoint(x: (d.x + d.width) * z, y: (d.y + d.height) * z))
        }
        let maxX = max(hi.x - c.size.width, lo.x), maxY = max(hi.y - c.size.height, lo.y)
        store.camera.offset = CGPoint(x: min(max(offset.x, lo.x), maxX), y: min(max(offset.y, lo.y), maxY))
        expandAutoexpand()
    }

    /// Scrolls by `delta` screen points.
    public func pan(by delta: CGVector) {
        let o = store.camera.offset
        setOffset(CGPoint(x: o.x + delta.dx, y: o.y + delta.dy))
    }

    /// Zooms (clamped to 0.2...6) keeping the view point `anchor` (screen coordinates relative to the canvas; default its center) fixed.
    public func setZoom(_ zoom: Double, anchor: CGPoint? = nil) {
        let c = store.camera
        let z = min(max(zoom, Camera.zoomRange.lowerBound), Camera.zoomRange.upperBound)
        let a = anchor ?? CGPoint(x: c.size.width / 2, y: c.size.height / 2)
        let offset = CGPoint(x: (c.offset.x + a.x) / c.zoom * z - a.x, y: (c.offset.y + a.y) / c.zoom * z - a.y)
        store.camera.zoom = z
        setOffset(offset)
    }

    /// Scrolls to the document origin (centered horizontally when the page fits `viewWidth`).
    public func returnToOrigin(viewWidth: Double? = nil) {
        let z = store.camera.zoom
        let f = store.document.config.format
        let x = viewWidth.flatMap { f.width * z <= $0 ? f.width * 0.5 * z - $0 * 0.5 : nil } ?? -Self.shadowWidth * z
        setOffset(CGPoint(x: x, y: -Self.shadowWidth * z))
    }
}
