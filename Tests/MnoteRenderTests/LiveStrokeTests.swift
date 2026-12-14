// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore
import Testing
@testable import MnoteRender

private func wavyStroke(segments n: Int, alpha: Double, width: Double = 6) -> BrushStroke {
    var o = SmoothOptions()
    o.strokeWidth = width
    o.strokeColor = RGBA(r: 0.1, g: 0.3, b: 0.9, a: alpha)
    func pt(_ i: Int) -> Element {
        let t = Double(i)
        return Element(pos: CGPoint(x: 20 + t * 0.3, y: 200 + 120 * sin(t / 40) + 30 * sin(t / 7)), pressure: 0.3 + 0.6 * abs(sin(t / 90)))
    }
    var segs: [Segment] = []
    for i in 1...n {
        switch i % 3 {
        case 0: segs.append(.lineTo(end: pt(i)))
        case 1: segs.append(.quadBezTo(cp: pt(i).pos + CGPoint(x: 1, y: 2), end: pt(i)))
        default: segs.append(.cubBezTo(cp1: pt(i - 1).pos + CGPoint(x: 1, y: 1), cp2: pt(i).pos - CGPoint(x: 1, y: 1), end: pt(i)))
        }
    }
    return BrushStroke(path: PenPath(start: pt(0), segments: segs), style: .smooth(o))
}

private func bitmap(_ w: Int, _ h: Int, white: Bool) -> CGContext {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    if white { ctx.setFillColor(CGColor(gray: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h)) }
    return ctx
}

private func pixels(_ ctx: CGContext) -> [UInt8] {
    let n = ctx.bytesPerRow * ctx.height
    return Array(UnsafeBufferPointer(start: ctx.data!.assumingMemoryBound(to: UInt8.self), count: n))
}

@Suite struct LiveStrokeTests {
    @Test(arguments: [1.0, 0.4]) func incrementalMatchesFullRender(alpha: Double) {
        let (w, h) = (400, 400)
        let stroke = wavyStroke(segments: 1200, alpha: alpha)
        // Reference: the whole stroke in one go.
        let full = bitmap(w, h, white: true)
        full.translateBy(x: 0, y: Double(h)); full.scaleBy(x: 1, y: -1)
        Renderer.draw(.brush(stroke), in: full)
        // Incremental: opaque, in chunks, then composited with the stroke alpha as layer opacity.
        let layer = bitmap(w, h, white: false)
        layer.translateBy(x: 0, y: Double(h)); layer.scaleBy(x: 1, y: -1)
        var drawn = 0
        for chunk in stride(from: 1, through: 1200, by: 1) {
            var part = stroke
            part.path.segments = Array(stroke.path.segments[..<min(chunk, 1200)])
            Renderer.drawBrushSegments(part, from: drawn, in: layer)
            drawn = part.path.segments.count
        }
        Renderer.drawBrushSegments(stroke, from: drawn, in: layer)
        let inc = bitmap(w, h, white: true)
        inc.setAlpha(alpha)
        inc.draw(layer.makeImage()!, in: CGRect(x: 0, y: 0, width: w, height: h))

        let a = pixels(full), b = pixels(inc)
        var ink = 0, bad = 0
        for i in 0..<a.count where i % 4 != 3 {
            if a[i] < 250 { ink += 1 }
            if abs(Int(a[i]) - Int(b[i])) > 24 { bad += 1 }
        }
        #expect(ink > 1000)
        // Edge pixels covered by several per-segment fills come out slightly bolder; interiors must match.
        #expect(Double(bad) < Double(ink) * 0.08, "differing channels \(bad) of \(ink) inked")
    }

    /// Per-event incremental cost must not grow with the stroke length (the full redraw is O(n)).
    @Test(.disabled(if: ProcessInfo.processInfo.environment["CI"] != nil))
    func incrementalCostStaysFlat() {
        let n = 3000
        let stroke = wavyStroke(segments: n, alpha: 1)
        let ctx = bitmap(1200, 800, white: false)
        var early = 0.0, late = 0.0
        var prefix = stroke
        for i in 0..<n {
            prefix.path.segments = Array(stroke.path.segments[..<(i + 1)]) // not timed: the engine's store already holds these
            let t0 = ContinuousClock.now
            Renderer.drawBrushSegments(prefix, from: i, in: ctx)
            let dt = t0.duration(to: .now)
            let ms = Double(dt.components.attoseconds) / 1e15 + Double(dt.components.seconds) * 1e3
            if i >= 50 && i < 150 { early += ms / 100 }
            if i >= n - 100 { late += ms / 100 }
        }
        print("incremental per-event: \(early) ms @50-150, \(late) ms @last 100")
        #expect(late < 1.0)
        #expect(late < early * 4 + 0.1)
    }
}
