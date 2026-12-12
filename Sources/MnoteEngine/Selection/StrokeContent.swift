// mnote — GPL-3.0-or-later. Clipboard content (Rnote `StrokeContent`): strokes with their layers.
import CoreGraphics
import Foundation
import MnoteCore

public struct LayeredStroke: Sendable, Hashable {
    public var stroke: Stroke
    public var layer: StrokeLayer
    public init(stroke: Stroke, layer: StrokeLayer) { self.stroke = stroke; self.layer = layer }
}

/// Codable payload for the pasteboard (`application/rnote-stroke-content`-like). The strokes travel as a
/// minimal `.rnote` store (reusing MnoteCore's codec), the bounds as `[x, y, w, h]`.
public struct StrokeContent: Sendable, Codable, Hashable {
    public static let mimeType = "application/x-mnote-stroke-content"
    public var strokes: [LayeredStroke]
    public var bounds: CGRect?

    public init(strokes: [LayeredStroke], bounds: CGRect? = nil) {
        self.strokes = strokes
        self.bounds = bounds ?? CGRect.union(of: strokes.map(\.stroke.bounds))
    }

    private enum CodingKeys: String, CodingKey { case rnote, bounds }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let store = try RnoteFile.decode(try c.decode(Data.self, forKey: .rnote))
        let strokes = store.drawOrder.compactMap { k in
            store.strokes[k].map { LayeredStroke(stroke: $0, layer: store.chrono.slots[k.index].value?.layer ?? .userLayer(0)) }
        }
        let b = c.get(.bounds, [Double]())
        self.init(strokes: strokes, bounds: b.count == 4 ? CGRect(x: b[0], y: b[1], width: b[2], height: b[3]) : nil)
    }

    public func encode(to encoder: Encoder) throws {
        var store = Store()
        for s in strokes { _ = store.insert(s.stroke, layer: s.layer) }
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(try RnoteFile.encode(store), forKey: .rnote)
        if let b = bounds { try c.encode([b.minX, b.minY, b.width, b.height], forKey: .bounds) }
    }

    public func encoded() throws -> Data { try JSONEncoder().encode(self) }
    public static func decode(_ data: Data) throws -> StrokeContent { try JSONDecoder().decode(StrokeContent.self, from: data) }
}

extension Engine {
    public func copySelection() -> StrokeContent? {
        guard !selection.isEmpty else { return nil }
        let strokes = selection.compactMap { k in store.strokes[k].map { LayeredStroke(stroke: $0, layer: layer(of: k)) } }
        return StrokeContent(strokes: strokes, bounds: selectionBounds)
    }

    /// Copies and removes the selection (undoable).
    public func cutSelection() -> StrokeContent? {
        let content = copySelection()
        trashSelection()
        return content
    }

    /// Inserts `content` with its bounds centered on `center` (default: offset 32 px from where it was copied),
    /// selects it and switches to the selector.
    @discardableResult
    public func paste(_ content: StrokeContent, at center: CGPoint? = nil) -> [StrokeKey] {
        guard !content.strokes.isEmpty else { return [] }
        resetPenState()
        var offset = Self.duplicateOffset
        if let center, let b = content.bounds { offset = CGVector(dx: center.x - b.midX, dy: center.y - b.midY) }
        let keys = content.strokes.map { l -> StrokeKey in
            var s = l.stroke
            s.translate(by: offset)
            return insertStroke(s, layer: l.layer)
        }
        setPenStyle(.selector)
        selectKeys(keys)
        resizeAutoexpand()
        record()
        return keys
    }
}
