// mnote — GPL-3.0-or-later. Port of rnote-engine pens/brush.rs. The live stroke is inserted at pen-down and extended in place.
import CoreGraphics
import Foundation
import MnoteCore

struct BrushState {
    var builder: PenPathBuilder
    var key: StrokeKey
    var hold = HoldDetector()
    var last: InputSample
    var lastEnd: Element
    var strokeWidth: Double
    var isMarker: Bool
}

extension Style {
    /// Nominal stroke width of any style.
    var lineWidth: Double {
        switch self {
        case .smooth(let o): o.strokeWidth
        case .rough(let o): o.strokeWidth
        case .textured(let o): o.strokeWidth
        }
    }
}

extension Engine {
    /// Rnote `Brush::INPUT_OVERSHOOT`.
    static let inputOvershoot = 30.0

    func handleBrush(_ s: InputSample) {
        switch s.phase {
        case .down:
            guard brush == nil else { return }
            let doc = store.document
            if doc.config.layout != .infinite, !doc.bounds.loosened(by: Self.inputOvershoot).contains(s.pos) { return }
            endText()
            let style = config.brush.strokeStyle.randomizingSeed()
            let builder = PenPathBuilder(type: config.brush.builderType, start: s)
            let key = insertStroke(.brush(BrushStroke(path: PenPath(start: builder.start), style: style)), layer: config.brush.layer)
            var hold = HoldDetector()
            _ = hold.feed(s)
            let isMarker = config.brush.style == .marker
            brush = BrushState(builder: builder, key: key, hold: hold, last: s, lastEnd: builder.start, strokeWidth: style.lineWidth, isMarker: isMarker)
            emit(.brushStroke(.began, isMarker: isMarker))
        case .move:
            guard var b = brush else { return }
            let segments = b.builder.handle(modulated(s, b))
            append(segments, &b)
            b.last = s
            if !segments.isEmpty { emit(.brushStroke(.moved, isMarker: b.isMarker)) }
            if config.brush.shapeRecognition, b.hold.feed(s) { recognizeShape(b) } else { brush = b }
        case .up:
            guard var b = brush else { return }
            let segments = b.builder.finish(modulated(s, b))
            append(segments, &b)
            finishBrush(b)
        case .cancel:
            if let b = brush { finishBrush(b) }
        case .proximity: break
        }
    }

    /// Bakes the nib's tilt/direction effect into the pressure.
    private func modulated(_ s: InputSample, _ b: BrushState) -> InputSample {
        guard config.brush.nib != .none else { return s }
        var m = s
        m.pressure = modulatedPressure(nib: config.brush.nib, sample: s,
                                       direction: CGVector(dx: s.pos.x - b.last.pos.x, dy: s.pos.y - b.last.pos.y), nibAngle: config.brush.nibAngle)
        return m
    }

    /// Extends the live stroke in place and invalidates only the new part.
    private func append(_ segments: [Segment], _ b: inout BrushState) {
        guard !segments.isEmpty, case .brush(var stroke)? = store.strokes[b.key] else { return }
        var pts = [b.lastEnd.pos]
        for seg in segments {
            switch seg {
            case .lineTo(let e): pts.append(e.pos)
            case .quadBezTo(let cp, let e): pts += [cp, e.pos]
            case .cubBezTo(let c1, let c2, let e): pts += [c1, c2, e.pos]
            }
        }
        store.strokes.slots[b.key.index].value = nil // keep the arrays uniquely referenced while appending
        stroke.path.segments += segments
        store.strokes.slots[b.key.index].value = .brush(stroke)
        boundsCache[b.key] = nil
        b.lastEnd = segments[segments.count - 1].end
        markDirty(CGRect.bounding(of: pts)?.loosened(by: b.strokeWidth * 0.5 + 1))
    }

    func finishBrush(_ b: BrushState) {
        brush = nil
        markDirty(bounds(of: b.key))
        boundsCache[b.key] = nil
        markDirty(bounds(of: b.key))
        resizeAutoexpand()
        record()
        emit(.brushStroke(.ended, isMarker: b.isMarker))
    }

    /// Hold detected: replace the live stroke by the recognized shape (if any).
    func recognizeShape(_ b: BrushState) {
        guard case .brush(let stroke)? = store.strokes[b.key],
              let shape = ShapeRecognizer.recognize(stroke.path.flattened().map(\.pos))
        else {
            var b = b
            b.hold.reset()
            brush = b
            return
        }
        var o = SmoothOptions()
        o.strokeWidth = stroke.style.lineWidth
        o.strokeColor = stroke.style.colors.stroke
        let layer = layer(of: b.key)
        removeStroke(b.key)
        insertStroke(.shape(ShapeStroke(shape: shape, style: .smooth(o))), layer: layer)
        brush = nil
        resizeAutoexpand()
        record()
        emit(.brushStroke(.ended, isMarker: b.isMarker))
    }

    /// Predicted tail of the live stroke, for the overlay.
    var brushPreview: [Stroke] {
        guard let b = brush else { return [] }
        let tail = b.builder.predictedSegments
        guard !tail.isEmpty, case .brush(let s)? = store.strokes[b.key] else { return [] }
        return [.brush(BrushStroke(path: PenPath(start: b.lastEnd, segments: tail), style: s.style))]
    }
}

extension Engine {
    /// The brush stroke currently being drawn (lives in the store; the canvas draws it on its fast overlay until pen-up).
    public var liveStrokeKey: StrokeKey? { brush?.key }
}
