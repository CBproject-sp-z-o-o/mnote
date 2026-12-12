// mnote — GPL-3.0-or-later. Ports rnote-compose builders: penpathsimplebuilder / curvedbuilder / modeledbuilder.
import CoreGraphics
import Foundation
import MnoteCore

public enum PenPathBuilderType: String, Sendable, Hashable, CaseIterable { case simple, curved, modeled }

extension Element {
    init(_ s: InputSample) { self.init(pos: s.pos, pressure: min(max(s.pressure ?? 0.5, 0), 1)) }
}

public struct PenPathBuilder: Sendable {
    public let type: PenPathBuilderType
    public let start: Element
    /// Elements not yet committed (simple/curved) or committed-but-undrained (modeled).
    private var buffer: [Element]
    private var i = 0                    // curved: index of the sliding window
    private var curvedDuring = false
    private var modeler = Modeler()
    private var startTime: Double
    private var prediction: [Element] = []
    private var predictionStart: Element

    public init(type: PenPathBuilderType, start s: InputSample) {
        self.type = type
        start = Element(s)
        buffer = [start]
        startTime = s.time
        predictionStart = start
        if type == .modeled { restart(start, time: s.time) }
    }

    /// Segments to append to the stroke path. Call for `.down`/`.move` samples; other phases are ignored.
    public mutating func handle(_ s: InputSample) -> [Segment] {
        guard s.phase == .down || s.phase == .move else { return [] }
        let el = Element(s)
        switch type {
        case .simple:
            buffer.append(el)
            return drainLines()
        case .curved:
            buffer.append(el)
            return curvedDuring ? curvedDuringSegments() : curvedStart()
        case .modeled:
            feed(el, .move, time: s.time)
            return drainLines()
        }
    }

    public mutating func finish(_ s: InputSample) -> [Segment] {
        let el = Element(s)
        switch type {
        case .simple:
            buffer.append(el)
            return drainLines()
        case .curved:
            buffer.append(el)
            let out = curvedEnd()
            buffer = []; i = 0; curvedDuring = false
            return out
        case .modeled:
            feed(el, .up, time: s.time)
            return drainLines()
        }
    }

    /// Preview-only path continuing from the last committed segment end.
    public var predictedSegments: [Segment] {
        switch type {
        case .simple: return []
        case .curved: return buffer.dropFirst(curvedDuring ? i + 2 : 1).map { .lineTo(end: $0) }
        case .modeled: return prediction.map { .lineTo(end: $0) }
        }
    }

    private mutating func drainLines() -> [Segment] {
        defer { buffer = [] }
        return buffer.map { .lineTo(end: $0) }
    }

    // MARK: Curved (Catmull-Rom)
    private func catmull(_ k: Int) -> Segment? {
        let a = buffer[k].pos, b = buffer[k + 1].pos, c = buffer[k + 2].pos, d = buffer[k + 3].pos
        guard c != b else { return nil }
        return .cubBezTo(
            cp1: CGPoint(x: b.x + (c.x - a.x) / 6, y: b.y + (c.y - a.y) / 6),
            cp2: CGPoint(x: c.x - (d.x - b.x) / 6, y: c.y - (d.y - b.y) / 6),
            end: Element(pos: c, pressure: buffer[k + 2].pressure))
    }

    private mutating func curvedStart() -> [Segment] {
        guard buffer.count - 1 > i else { return [] }
        curvedDuring = true
        return [.lineTo(end: buffer[i])]
    }

    private mutating func curvedDuringSegments() -> [Segment] {
        var out: [Segment] = []
        while buffer.count - 1 >= i + 3 {
            out.append(catmull(i) ?? .lineTo(end: buffer[i + 2]))
            i += 1
        }
        return out
    }

    private mutating func curvedEnd() -> [Segment] {
        let last = buffer.count - 1
        var out: [Segment] = []
        while true {
            if last > i + 2 {
                out.append(catmull(i) ?? .lineTo(end: buffer[i + 2])); i += 1
            } else if last > i + 1 {
                out.append(.lineTo(end: buffer[i + 1])); i += 2
            } else if last > i {
                out.append(.lineTo(end: buffer[i])); i += 1
            } else { break }
        }
        return out
    }

    // MARK: Modeled
    private mutating func restart(_ el: Element, time: Double) {
        buffer = []; prediction = []
        startTime = time
        modeler.reset(params: .rnote)
        if let r = try? modeler.update(.init(kind: .down, pos: el.pos, time: 0, pressure: el.pressure)) {
            buffer += r.map(element)
        }
    }

    private func element(_ r: Modeler.Result) -> Element { Element(pos: r.pos, pressure: min(max(r.pressure, 0), 1)) }

    private mutating func feed(_ el: Element, _ kind: Modeler.Input.Kind, time: Double) {
        let input = Modeler.Input(kind: kind, pos: el.pos, time: time - startTime, pressure: el.pressure)
        do {
            buffer += try modeler.update(input).map(element)
        } catch ModelerError.duplicate, ModelerError.negativeTimeDelta {
            return
        } catch ModelerError.tooFarApart {
            restart(el, time: time)
        } catch {
            return
        }
        if let l = buffer.last { predictionStart = l }
        prediction = kind == .up ? [] : modeler.predict().map(element)
    }
}
