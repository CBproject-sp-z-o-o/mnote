// mnote — GPL-3.0-or-later. Port of rnote-engine pens/shaper.rs.
import CoreGraphics
import Foundation
import MnoteCore

struct ShaperState {
    var builder: ShapeBuilder
}

extension Engine {
    func handleShaper(_ s: InputSample) {
        if s.phase == .down {
            guard shaper == nil else { return }
            endText()
            config.shaper.roughOptions.seed = .random(in: 0...UInt64.max)
            shaper = ShaperState(builder: ShapeBuilder(type: config.shaper.builderType, start: snap(s.pos)))
            return
        }
        guard var st = shaper else { return }
        var sample = s
        sample.pos = snap(s.pos)
        apply(st.builder.handle(sample, constraints: config.shaper.constraints), &st)
    }

    func shaperKey(_ key: ShapeBuilderKey) {
        guard var st = shaper else { return }
        let progress = st.builder.handleKey(key)
        if case .inProgress = progress, key == .escape { shaper = nil } else { apply(progress, &st) }
    }

    private func apply(_ progress: ShapeBuilderProgress, _ st: inout ShaperState) {
        switch progress {
        case .inProgress: shaper = st
        case .emit(let shapes):
            shaper = st
            insert(shapes)
        case .finished(let shapes):
            shaper = nil
            insert(shapes)
        }
    }

    private func insert(_ shapes: [Shape]) {
        guard !shapes.isEmpty else { return }
        var style = config.shaper.strokeStyle()
        for shape in shapes {
            insertStroke(.shape(ShapeStroke(shape: shape, style: style)))
            style = style.advancingSeed()
        }
        resizeAutoexpand()
        record()
    }

    /// Preview strokes and construction points of the shape being built.
    var shaperPreview: (strokes: [Stroke], points: [CGPoint]) {
        guard let st = shaper else { return ([], []) }
        let style = config.shaper.strokeStyle()
        let shapes = st.builder.preview
        return (shapes.map { .shape(ShapeStroke(shape: $0, style: style)) }, shapes.flatMap(Self.constructionPoints))
    }

    private static func constructionPoints(_ s: Shape) -> [CGPoint] {
        switch s {
        case .line(let a, let b), .arrow(let a, let b): [a, b]
        case .quadBez(let a, let c, let b): [a, c, b]
        case .cubBez(let a, let c1, let c2, let b): [a, c1, c2, b]
        case .polyline(let a, let p), .polygon(let a, let p): [a] + p
        case .rect, .ellipse: []
        }
    }
}
