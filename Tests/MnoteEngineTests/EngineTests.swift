// mnote — GPL-3.0-or-later.
import CoreGraphics
import Foundation
import MnoteCore
import Testing
@testable import MnoteEngine

// MARK: Helpers

private func pt(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: y) }

private func sample(_ phase: InputSample.Phase, _ p: CGPoint, t: Double = 0, device: PointingDevice = .pen, buttons: Int = 0, modifiers: Modifiers = []) -> InputSample {
    var s = InputSample(phase: phase, pos: p, pressure: 0.5, time: t, device: device)
    s.buttons = buttons
    s.modifiers = modifiers
    return s
}

/// down at the first point, moves through the rest, up at the last one.
@MainActor private func drag(_ e: Engine, _ pts: [CGPoint], device: PointingDevice = .pen, t0: Double = 0, dt: Double = 0.01, modifiers: Modifiers = []) {
    e.handle(sample(.down, pts[0], t: t0, device: device, modifiers: modifiers))
    for (i, p) in pts.enumerated().dropFirst() { e.handle(sample(.move, p, t: t0 + dt * Double(i), device: device, modifiers: modifiers)) }
    e.handle(sample(.up, pts.last!, t: t0 + dt * Double(pts.count), device: device, modifiers: modifiers))
}

private func line(_ a: CGPoint, _ b: CGPoint, n: Int = 10) -> [CGPoint] {
    (0...n).map { Geo.lerp(a, b, Double($0) / Double(n)) }
}

@MainActor private func simpleEngine() -> Engine {
    let e = Engine()
    e.config.brush.builderType = .simple
    return e
}

@MainActor private func layers(_ e: Engine) -> [StrokeLayer] { e.store.drawOrder.map { e.layer(of: $0) } }

private func makeBrush(_ a: CGPoint, _ b: CGPoint, width: Double = 2) -> Stroke {
    var o = SmoothOptions()
    o.strokeWidth = width
    return .brush(BrushStroke(path: PenPath(start: Element(pos: a), segments: [.lineTo(end: Element(pos: b))]), style: .smooth(o)))
}

private func close(_ a: Double, _ b: Double, _ tol: Double = 0.5) -> Bool { abs(a - b) <= tol }

// MARK: Brush

@MainActor @Test func brushStrokeCreatesOneBrushStrokeInUserLayer() {
    for type in PenPathBuilderType.allCases {
        let e = Engine()
        e.config.brush.builderType = type
        drag(e, line(pt(100, 100), pt(300, 150), n: 20))
        #expect(e.store.strokes.keys.count == 1)
        guard case .brush(let b)? = e.store.strokes[e.store.strokes.keys[0]] else { Issue.record("not a brush stroke"); continue }
        #expect(b.path.start.pos == pt(100, 100))
        #expect(!b.path.segments.isEmpty)
        #expect(layers(e) == [.userLayer(0)])
        #expect(e.canUndo && !e.canRedo)
    }
}

@MainActor @Test func markerGoesToHighlighterLayer() {
    let e = simpleEngine()
    e.config.brush.style = .marker
    drag(e, line(pt(10, 10), pt(200, 10)))
    #expect(layers(e) == [.highlighter])
    guard case .brush(let b)? = e.store.strokes[e.store.strokes.keys[0]], case .smooth(let o) = b.style else { Issue.record("style"); return }
    #expect(o.strokeWidth == 12 && o.pressureCurve == .const)
}

@MainActor @Test func brushIgnoresInputFarOutsideFixedDocument() {
    let e = simpleEngine()
    e.setLayout(.fixedSize)
    drag(e, line(pt(-100, -100), pt(-50, -50)))
    #expect(e.store.strokes.keys.isEmpty)
    drag(e, line(pt(-20, 10), pt(50, 50))) // within 30 px overshoot
    #expect(e.store.strokes.keys.count == 1)
}

@MainActor @Test func brushEventsAndOnRecord() {
    let e = simpleEngine()
    var events: [EngineEvent] = []
    var records = 0
    e.onEvent = { events.append($0) }
    e.onRecord = { records += 1 }
    drag(e, line(pt(0, 0), pt(50, 50), n: 3))
    #expect(events.first == .brushStroke(.began, isMarker: false))
    #expect(events.last == .brushStroke(.ended, isMarker: false))
    #expect(records == 1)
}

@MainActor @Test func recognizerReplacesHeldStrokeWithShape() {
    let e = simpleEngine()
    e.config.brush.shapeRecognition = true
    let pts = line(pt(0, 0), pt(300, 0), n: 30).enumerated().map { pt($1.x, Double($0 % 2)) }
    e.handle(sample(.down, pts[0], t: 0))
    for (i, p) in pts.enumerated().dropFirst() { e.handle(sample(.move, p, t: 0.01 * Double(i))) }
    #expect(e.store.strokes.keys.count == 1)
    guard case .brush? = e.store.strokes[e.store.strokes.keys[0]] else { Issue.record("expected live brush stroke"); return }
    e.tick(time: 0.31 + 0.7) // pen resting for > 0.6 s
    #expect(e.store.strokes.keys.count == 1)
    guard case .shape(let s)? = e.store.strokes[e.store.strokes.keys[0]], case .line(let a, let b) = s.shape else { Issue.record("expected a line shape"); return }
    #expect(close(a.x, 0, 5) && close(b.x, 300, 5))
    e.handle(sample(.up, pts.last!, t: 2)) // ignored: the gesture is over
    #expect(e.store.strokes.keys.count == 1)
    e.undo()
    #expect(e.store.strokes.keys.isEmpty)
}

// MARK: Eraser

@MainActor @Test func eraserTrashesCollidingStrokes() {
    let e = simpleEngine()
    drag(e, line(pt(100, 100), pt(300, 100)))
    drag(e, line(pt(100, 300), pt(300, 300)))
    #expect(e.store.strokes.keys.count == 2)
    drag(e, line(pt(200, 50), pt(200, 150)), device: .eraser)
    #expect(e.penMode == .eraser && e.penStyle == .eraser)
    #expect(e.store.strokes.keys.count == 1)
    e.handle(sample(.proximity, pt(0, 0), device: .pen))
    #expect(e.penMode == .pen)
    e.undo() // one history entry per eraser down…up
    #expect(e.store.strokes.keys.count == 2)
}

@MainActor @Test func eraserSplitsBrushStrokes() {
    let e = simpleEngine()
    e.config.eraser.style = .split
    drag(e, line(pt(0, 100), pt(400, 100), n: 40))
    e.handle(sample(.down, pt(200, 100), device: .eraser))
    e.handle(sample(.up, pt(200, 100), device: .eraser))
    let strokes = e.store.strokes.keys.compactMap { e.store.strokes[$0] }
    #expect(strokes.count == 2)
    let xs = strokes.map(\.bounds).sorted { $0.minX < $1.minX }
    #expect(xs[0].maxX < 205 && xs[1].minX > 195)
    #expect(xs[0].minX < 5 && xs[1].maxX > 395)
}

@MainActor @Test func eraserWithoutHitDoesNotRecord() {
    let e = simpleEngine()
    drag(e, line(pt(0, 0), pt(50, 0)))
    e.handle(sample(.down, pt(500, 500), device: .eraser))
    e.handle(sample(.up, pt(500, 500), device: .eraser))
    e.undo()
    #expect(e.store.strokes.keys.isEmpty) // only the stroke was recorded
}

// MARK: Selector

@MainActor private func selectedEngine() -> Engine {
    let e = simpleEngine()
    drag(e, [pt(100, 100), pt(200, 200)])
    e.setPenStyle(.selector)
    drag(e, [pt(50, 50), pt(250, 250)])
    return e
}

@MainActor @Test func selectorRectSelectsAndTranslates() {
    let e = selectedEngine()
    #expect(e.selection.count == 1)
    let b0 = e.selectionBounds!
    e.handle(sample(.down, pt(150, 150)))
    e.handle(sample(.move, pt(170, 180)))
    e.handle(sample(.up, pt(170, 180)))
    let b1 = e.selectionBounds!
    #expect(close(b1.minX - b0.minX, 20, 0.01) && close(b1.minY - b0.minY, 30, 0.01))
    guard case .brush(let b)? = e.store.strokes[e.selection[0]] else { Issue.record("brush"); return }
    #expect(b.path.start.pos == pt(120, 130))
    e.undo()
    guard case .brush(let u)? = e.store.strokes[e.store.strokes.keys[0]] else { Issue.record("brush"); return }
    #expect(u.path.start.pos == pt(100, 100))
}

@MainActor @Test func selectorRotates() {
    let e = selectedEngine()
    let o = e.overlay.selection!
    let c = pt(o.bounds.midX, o.bounds.midY)
    let h = pt(o.rotateHandle.midX, o.rotateHandle.midY)
    e.handle(sample(.down, h))
    e.handle(sample(.move, pt(c.x, c.y + Geo.distance(c, h)))) // a quarter turn clockwise on screen
    e.handle(sample(.up, h))
    guard case .brush(let b)? = e.store.strokes[e.selection[0]] else { Issue.record("brush"); return }
    #expect(close(b.path.start.pos.x, 200, 0.01) && close(b.path.start.pos.y, 100, 0.01))
}

@MainActor @Test func selectorResizesFromCorner() {
    let e = selectedEngine()
    let w0 = e.selectionBounds!.width
    let h = e.overlay.selection!.resizeHandles[2] // bottom right
    e.handle(sample(.down, pt(h.midX, h.midY)))
    e.handle(sample(.move, pt(h.midX + 51, h.midY + 51)))
    e.handle(sample(.up, pt(h.midX + 51, h.midY + 51)))
    let b = e.selectionBounds!
    #expect(close(b.width, w0 + 51, 0.5) && close(b.height, w0 + 51, 0.5))
    #expect(close(b.minX, 99, 0.5)) // pivot (top left) fixed
}

@MainActor @Test func selectorResizeLockKeepsAspectRatio() {
    let e = simpleEngine()
    drag(e, [pt(100, 100), pt(300, 200)], device: .pen) // 200 x 100
    e.setPenStyle(.selector)
    e.config.selector.resizeLockAspectRatio = true
    drag(e, [pt(50, 50), pt(350, 250)])
    let r0 = e.selectionBounds!.width / e.selectionBounds!.height
    let h = e.overlay.selection!.resizeHandles[2]
    drag(e, [pt(h.midX, h.midY), pt(h.midX + 80, h.midY + 5)])
    let r1 = e.selectionBounds!.width / e.selectionBounds!.height
    #expect(close(r0, r1, 0.02))
    #expect(e.selectionBounds!.width > 250)
}

@MainActor @Test func selectorClickOutsideDeselects() {
    let e = selectedEngine()
    e.handle(sample(.down, pt(600, 600)))
    e.handle(sample(.up, pt(600, 600)))
    #expect(e.selection.isEmpty && e.overlay.selection == nil)
}

@MainActor @Test func selectorStylesPolygonSingleAndPath() {
    let e = simpleEngine()
    drag(e, [pt(100, 100), pt(200, 100)])
    e.setPenStyle(.selector)
    e.config.selector.style = .polygon
    drag(e, [pt(50, 50), pt(250, 50), pt(250, 150), pt(50, 150)])
    #expect(e.selection.count == 1)
    e.deselect()
    e.config.selector.style = .single
    drag(e, [pt(150, 100)])
    #expect(e.selection.count == 1)
    e.deselect()
    e.config.selector.style = .intersectingPath
    drag(e, [pt(150, 50), pt(150, 100), pt(150, 150)])
    #expect(e.selection.count == 1)
    e.deselect()
    e.config.selector.style = .rectangle
    drag(e, [pt(120, 50), pt(180, 150)]) // does not contain the whole stroke
    #expect(e.selection.isEmpty)
}

@MainActor @Test func selectionOperations() {
    let e = selectedEngine()
    e.handleKey(KeyEvent(.character("d"), modifiers: .control))
    #expect(e.store.strokes.keys.count == 2 && e.selection.count == 1)
    guard case .brush(let dup)? = e.store.strokes[e.selection[0]] else { Issue.record("brush"); return }
    #expect(dup.path.start.pos == pt(132, 132))
    e.setSelectionStrokeColor(RGBA(r: 1, g: 0, b: 0))
    guard case .brush(let red)? = e.store.strokes[e.selection[0]], case .smooth(let o) = red.style else { Issue.record("brush"); return }
    #expect(o.strokeColor == RGBA(r: 1, g: 0, b: 0))
    e.invertSelectionBrightness()
    guard case .brush(let inv)? = e.store.strokes[e.selection[0]], case .smooth(let io) = inv.style else { Issue.record("brush"); return }
    #expect(io.strokeColor == RGBA(r: 1, g: 0, b: 0)) // pure red keeps its hue and lightness class
    e.setSelectionFillColor(RGBA(r: 0, g: 1, b: 0, a: 0.5))
    e.handleKey(KeyEvent(.delete))
    #expect(e.store.strokes.keys.count == 1 && e.selection.isEmpty)
    e.handleKey(KeyEvent(.character("a"), modifiers: .control))
    #expect(e.selection.count == 1)
    e.handleKey(KeyEvent(.up))
    #expect(close(e.selectionBounds!.minY, 99 - 1, 0.01))
    e.handleKey(KeyEvent(.escape))
    #expect(e.selection.isEmpty)
    #expect(RGBA.black.invertedBrightness == RGBA.white)
}

@MainActor @Test func selectionSnapsWhenTranslating() {
    let e = selectedEngine()
    e.config.snapPositions = true
    var bg = e.store.document.config.background
    bg.pattern = .grid
    bg.patternSize = CGSize(width: 50, height: 50)
    e.setBackground(bg)
    e.handle(sample(.down, pt(150, 150)))
    e.handle(sample(.move, pt(163, 171)))
    e.handle(sample(.up, pt(163, 171)))
    // nearest corner (top left, ~99,99) snapped to the 50 px grid
    #expect(close(e.selectionBounds!.minX.truncatingRemainder(dividingBy: 50), 0, 0.01))
    #expect(close(e.selectionBounds!.minY.truncatingRemainder(dividingBy: 50), 0, 0.01))
}

// MARK: Snapping

@MainActor @Test func snapsToPatternAndPageCorners() {
    let e = Engine()
    #expect(e.snap(pt(70, 50)) == pt(70, 50)) // off by default
    e.config.snapPositions = true
    var bg = e.store.document.config.background
    bg.pattern = .grid
    bg.patternSize = CGSize(width: 32, height: 32)
    e.setBackground(bg)
    #expect(e.snap(pt(70, 50)) == pt(64, 64))
    #expect(e.snap(pt(1120, 5)) == pt(1123, 0)) // within 10 px of the page corner
    bg.pattern = .lines
    e.setBackground(bg)
    #expect(e.snap(pt(70, 50)) == pt(70, 64))
    bg.pattern = .none
    e.setBackground(bg)
    #expect(e.snap(pt(70, 50)) == pt(70, 50))
}

// MARK: Shaper

@MainActor @Test func shaperDragEmitsRect() {
    let e = Engine()
    e.config.shaper.builderType = .rectangle
    e.setPenStyle(.shaper)
    drag(e, [pt(100, 100), pt(200, 150), pt(300, 200)])
    #expect(e.store.strokes.keys.count == 1)
    guard case .shape(let s)? = e.store.strokes[e.store.strokes.keys[0]], case .rect(let r) = s.shape else { Issue.record("expected rect"); return }
    #expect(r.halfExtents == CGSize(width: 100, height: 50))
    #expect(close(r.center.x, 200, 0.001) && close(r.center.y, 150, 0.001))
    #expect(layers(e) == [.userLayer(0)])
}

@MainActor @Test func shaperPreviewConstraintsAndSnapping() {
    let e = Engine()
    e.config.shaper.builderType = .line
    e.config.snapPositions = true
    var bg = e.store.document.config.background
    bg.pattern = .grid
    bg.patternSize = CGSize(width: 40, height: 40)
    e.setBackground(bg)
    e.setPenStyle(.shaper)
    e.handle(sample(.down, pt(101, 99)))
    e.handle(sample(.move, pt(203, 160)))
    #expect(e.overlay.strokes.count == 1)
    #expect(e.overlay.shaperPoints.count == 2)
    e.handle(sample(.up, pt(203, 160)))
    guard case .shape(let s)? = e.store.strokes[e.store.strokes.keys[0]], case .line(let a, let b) = s.shape else { Issue.record("expected line"); return }
    #expect(a == pt(120, 80) && b == pt(200, 160))
    // Ctrl + the default 1:1 / horizontal / vertical constraints
    e.config.snapPositions = false
    e.config.shaper.constraints.enabled = true
    drag(e, [pt(0, 400), pt(100, 360)], modifiers: [])
    guard case .shape(let c)? = e.store.strokes[e.store.strokes.keys.last!], case .line(_, let end) = c.shape else { Issue.record("line"); return }
    #expect(close(end.x, 100, 0.01) && close(end.y, 400, 0.01)) // snapped to the horizontal ratio
}

@MainActor @Test func shaperPolylineFinishesWithEnter() {
    let e = Engine()
    e.config.shaper.builderType = .polyline
    e.setPenStyle(.shaper)
    e.handle(sample(.down, pt(0, 0)))
    e.handle(sample(.move, pt(100, 0)))
    e.handle(sample(.up, pt(100, 0)))
    e.handle(sample(.move, pt(100, 100), t: 1))
    e.handle(sample(.down, pt(100, 100), t: 1))
    e.handle(sample(.up, pt(100, 100), t: 1.1))
    e.handleKey(KeyEvent(.enter))
    #expect(e.store.strokes.keys.count == 1)
    guard case .shape(let s)? = e.store.strokes[e.store.strokes.keys[0]], case .polyline(_, let path) = s.shape else { Issue.record("expected polyline"); return }
    #expect(path.count >= 2)
}

@MainActor @Test func shaperRoughSeedsDifferPerStroke() {
    let e = Engine()
    e.config.shaper.style = .rough
    e.setPenStyle(.shaper)
    drag(e, [pt(0, 0), pt(100, 0)])
    drag(e, [pt(0, 50), pt(100, 50)])
    let seeds = e.store.drawOrder.compactMap { k -> UInt64? in
        guard case .shape(let s)? = e.store.strokes[k], case .rough(let o) = s.style else { return nil }
        return o.seed
    }
    #expect(seeds.count == 2 && seeds[0] != seeds[1])
}

// MARK: Tools

@MainActor @Test func verticalSpaceMovesStrokesBelow() {
    let e = simpleEngine()
    drag(e, [pt(100, 100), pt(200, 100)])
    drag(e, [pt(100, 500), pt(200, 500)])
    e.setPenStyle(.tools)
    e.config.tools.style = .verticalSpace
    drag(e, [pt(50, 300), pt(50, 350), pt(50, 400)])
    let ys = e.store.drawOrder.compactMap { k -> Double? in if case .brush(let b)? = e.store.strokes[k] { b.path.start.pos.y } else { nil } }
    #expect(ys == [100, 600])
    e.undo()
    let back = e.store.drawOrder.compactMap { k -> Double? in if case .brush(let b)? = e.store.strokes[k] { b.path.start.pos.y } else { nil } }
    #expect(back == [100, 500])
}

@MainActor @Test func verticalSpaceCanBeLimitedToPage() {
    let e = simpleEngine()
    drag(e, [pt(100, 500), pt(200, 500)])
    drag(e, [pt(100, 1700), pt(200, 1700)]) // second page
    e.setPenStyle(.tools)
    e.config.tools.verticalSpaceLimitToPageBottom = true
    drag(e, [pt(50, 300), pt(50, 350), pt(50, 400)])
    let ys = e.store.drawOrder.compactMap { k -> Double? in if case .brush(let b)? = e.store.strokes[k] { b.path.start.pos.y } else { nil } }
    #expect(ys == [600, 1700])
}

@MainActor @Test func offsetCameraAndZoomTools() {
    let e = Engine()
    e.camera.size = CGSize(width: 400, height: 300)
    e.setPenStyle(.tools)
    e.config.tools.style = .offsetCamera
    e.handle(sample(.down, pt(100, 100)))
    e.handle(sample(.move, pt(60, 70)))
    e.handle(sample(.up, pt(60, 70)))
    #expect(e.camera.offset == pt(40, 30))
    e.config.tools.style = .zoom
    e.handle(sample(.down, pt(100, 100)))
    e.handle(sample(.move, pt(100, 60))) // up zooms in
    e.handle(sample(.up, pt(100, 60)))
    #expect(e.camera.zoom > 1 && e.camera.zoom <= 6)
}

@MainActor @Test func laserTrailFades() {
    let e = Engine()
    e.setPenStyle(.tools)
    e.config.tools.style = .laser
    e.handle(sample(.down, pt(0, 0), t: 0))
    e.handle(sample(.move, pt(10, 0), t: 0.1))
    e.handle(sample(.up, pt(20, 0), t: 0.2))
    #expect(e.laserTrail.count == 2 && e.laserTrail[0].isStart && !e.laserTrail[1].isStart)
    #expect(e.laserTrail[0].opacity(at: 0.5) == 0.5)
    #expect(e.store.strokes.keys.isEmpty && !e.canUndo)
    e.tick(time: 1.05)
    #expect(e.laserTrail.count == 1)
    e.tick(time: 2)
    #expect(e.laserTrail.isEmpty)
}

// MARK: Shortcuts and pen style

@MainActor @Test func shortcutsSwitchPenStyle() {
    let e = Engine()
    e.handle(sample(.down, pt(0, 0), device: .mouse, buttons: 2))
    #expect(e.penStyle == .shaper)
    e.handle(sample(.up, pt(0, 0), device: .mouse, buttons: 2))
    #expect(e.penStyle == .brush)
    e.handle(sample(.down, pt(0, 0), device: .pen, buttons: 2))
    #expect(e.penStyle == .eraser)
    e.handle(sample(.up, pt(0, 0), device: .pen))
    e.handle(sample(.down, pt(0, 0), device: .pen, buttons: 4))
    #expect(e.penStyle == .selector)
    e.handle(sample(.up, pt(0, 0), device: .pen))
    e.handleKey(KeyEvent(.space, modifiers: .control))
    #expect(e.penStyle == .tools)
    e.handleKey(KeyEvent(.space, modifiers: .control))
    #expect(e.penStyle == .brush)
    e.config.shortcuts[.mouseSecondaryButton] = .changePenStyle(style: .typewriter, mode: .permanent)
    e.shortcut(.mouseSecondaryButton, pressed: true)
    e.shortcut(.mouseSecondaryButton, pressed: false)
    #expect(e.penStyle == .typewriter)
    e.config.lockPen = true
    e.handle(sample(.proximity, pt(0, 0), device: .eraser))
    #expect(e.penMode == .pen)
}

@MainActor @Test func penModeSwitchClearsOverridesAndSelection() {
    let e = selectedEngine()
    #expect(!e.selection.isEmpty)
    e.handle(sample(.proximity, pt(0, 0), device: .eraser))
    #expect(e.selection.isEmpty && e.penStyle == .eraser)
    e.handle(sample(.proximity, pt(0, 0), device: .pen))
    #expect(e.penStyle == .selector)
}

// MARK: History

@MainActor @Test func undoRedoChain() {
    let e = simpleEngine()
    for i in 0..<3 { drag(e, [pt(0, Double(i) * 50), pt(40, Double(i) * 50)]) }
    #expect(e.store.strokes.keys.count == 3)
    e.undo(); e.undo()
    #expect(e.store.strokes.keys.count == 1 && e.canUndo && e.canRedo)
    e.redo()
    #expect(e.store.strokes.keys.count == 2)
    drag(e, [pt(0, 300), pt(40, 300)]) // drops the redo tail
    #expect(!e.canRedo && e.store.strokes.keys.count == 3)
    while e.canUndo { e.undo() }
    #expect(e.store.strokes.keys.isEmpty)
}

@MainActor @Test func historyIsCappedAtOneHundredEntries() {
    let e = simpleEngine()
    for i in 0..<120 { drag(e, [pt(0, Double(i)), pt(10, Double(i))]) }
    var undos = 0
    while e.canUndo { e.undo(); undos += 1 }
    #expect(undos == Engine.historyMaxLength - 1)
    #expect(e.store.strokes.keys.count == 120 - 99)
}

@MainActor @Test func undoKeepsCameraAndDocumentSettings() {
    let e = simpleEngine()
    drag(e, [pt(0, 0), pt(40, 0)])
    e.setZoom(2)
    e.setLayout(.continuousVertical)
    e.undo()
    #expect(e.camera.zoom == 2 && e.store.document.config.layout == .continuousVertical)
}

@MainActor @Test func loadReplacesContentAndClearsHistory() {
    let e = simpleEngine()
    drag(e, [pt(0, 0), pt(40, 0)])
    _ = e.takeDirtyRect()
    var s = Store()
    _ = s.insert(makeBrush(pt(1, 1), pt(5, 5)), layer: .userLayer(0))
    e.load(s)
    #expect(e.store.strokes.keys.count == 1 && !e.canUndo && !e.canRedo)
    #expect(e.takeDirtyRect() == .infinite)
    #expect(e.takeDirtyRect() == nil)
}

@MainActor @Test func dirtyRectCoversChanges() {
    let e = simpleEngine()
    _ = e.takeDirtyRect()
    drag(e, [pt(100, 100), pt(200, 100)])
    let r = e.takeDirtyRect()!
    #expect(r.contains(CGRect(x: 100, y: 99, width: 100, height: 2)))
    #expect(e.takeDirtyRect() == nil)
    e.undo()
    #expect(e.takeDirtyRect() == .infinite)
}

// MARK: Document

@MainActor @Test func infiniteDocumentGrowsWithContentIncludingNegativeOrigin() {
    let e = simpleEngine()
    #expect(e.store.document.x == 0)
    drag(e, [pt(-3000, -2000), pt(-2900, -2000)])
    #expect(e.store.document.x < -3000 && e.store.document.y < -2000)
    #expect(e.store.document.bounds.contains(pt(-3000, -2000)))
    #expect(e.store.document.bounds.contains(pt(1000, 1500)))
}

@MainActor @Test func infiniteDocumentExpandsToViewport() {
    let e = Engine()
    e.camera.size = CGSize(width: 800, height: 600)
    e.camera.offset = pt(5000, 5000)
    #expect(e.store.document.bounds.contains(CGRect(x: 5000, y: 5000, width: 800, height: 600)))
}

@MainActor @Test func fixedSizeDocumentFitsWholePagesAndAddsRemovesPages() {
    let e = Engine()
    e.setLayout(.fixedSize)
    let fh = e.store.document.config.format.height
    #expect(e.store.document.height == fh && e.store.document.width == e.store.document.config.format.width)
    e.insertStrokes([makeBrush(pt(100, fh + 100), pt(200, fh + 200))])
    #expect(e.store.document.height == 2 * fh)
    #expect(e.addPage() && e.store.document.height == 3 * fh)
    #expect(e.removePage() && e.removePage() && e.store.document.height == fh)
    #expect(!e.removePage())
    e.setLayout(.infinite)
    #expect(!e.addPage() && !e.removePage())
}

@MainActor @Test func continuousAndSemiInfiniteLayouts() {
    let e = simpleEngine()
    e.setLayout(.continuousVertical)
    let f = e.store.document.config.format
    #expect(e.store.document.height == f.height) // no content: just the padding page
    drag(e, [pt(100, 100), pt(100, 2000)])
    #expect(e.store.document.height >= 2000 + f.height - 5 && e.store.document.width == f.width)
    e.setLayout(.semiInfinite)
    #expect(e.store.document.x == 0 && e.store.document.y == 0 && e.store.document.width >= f.width * 2)
}

@MainActor @Test func clearReturnsToEmptyDocumentAndIsUndoable() {
    let e = simpleEngine()
    drag(e, [pt(0, 0), pt(40, 0)])
    e.clear()
    #expect(e.store.strokes.keys.isEmpty)
    e.undo()
    #expect(e.store.strokes.keys.count == 1)
}

@MainActor @Test func cameraZoomPanAndKeys() {
    let e = Engine()
    e.camera.size = CGSize(width: 800, height: 600)
    e.setZoom(2, anchor: .zero)
    #expect(e.camera.zoom == 2)
    e.setZoom(100)
    #expect(e.camera.zoom == 6)
    e.setZoom(0.01)
    #expect(e.camera.zoom == 0.2)
    e.setZoom(1)
    e.returnToOrigin()
    #expect(e.camera.offset == pt(-12, -12))
    e.handleKey(KeyEvent(.right))
    #expect(close(e.camera.offset.x, -12 + 264, 0.001))
    e.handleKey(KeyEvent(.down, modifiers: .control))
    #expect(close(e.camera.offset.y, -12 + 600, 0.001))
    e.setLayout(.fixedSize)
    e.pan(by: CGVector(dx: -10_000, dy: -10_000))
    #expect(e.camera.offset == pt(-96, -96)) // fixed pages scroll 96 px past their border
}

// MARK: Clipboard

@MainActor @Test func copyPasteRoundTripsThroughJSON() throws {
    let e = simpleEngine()
    drag(e, [pt(100, 100), pt(200, 150)])
    e.config.brush.style = .marker
    drag(e, [pt(100, 300), pt(200, 300)])
    e.selectAll()
    #expect(e.selection.count == 2)
    let content = try #require(e.copySelection())
    let json = try content.encoded()
    let decoded = try StrokeContent.decode(json)
    #expect(decoded.strokes.count == 2)
    #expect(Set(decoded.strokes.map(\.layer)) == [.userLayer(0), .highlighter])
    #expect(decoded.bounds != nil && close(decoded.bounds!.width, content.bounds!.width, 0.01))

    e.deselect()
    let keys = e.paste(decoded, at: pt(1000, 1000))
    #expect(keys.count == 2 && e.store.strokes.keys.count == 4 && e.selection.count == 2)
    #expect(e.penStyle == .selector)
    let b = e.selectionBounds!
    #expect(close(b.midX, 1000, 0.01) && close(b.midY, 1000, 0.01))
    #expect(layers(e).filter { $0 == .highlighter }.count == 2)
    e.undo()
    #expect(e.store.strokes.keys.count == 2)

    e.selectAll()
    let cut = try #require(e.cutSelection())
    #expect(cut.strokes.count == 2 && e.store.strokes.keys.isEmpty)
    e.undo()
    #expect(e.store.strokes.keys.count == 2)
}

@MainActor @Test func insertStrokesSelectsImports() {
    let e = Engine()
    let keys = e.insertStrokes([makeBrush(pt(0, 0), pt(10, 10)), makeBrush(pt(0, 50), pt(10, 60))])
    #expect(keys.count == 2 && e.selection == keys && e.penStyle == .selector)
    e.insertStrokes([makeBrush(pt(0, 0), pt(10, 10))], layer: .highlighter, select: false)
    #expect(layers(e).contains(.highlighter))
}

// MARK: Typewriter

@MainActor @Test func typewriterBeginUpdateEnd() {
    let e = Engine()
    var keysTyped = 0
    e.onEvent = { if $0 == .typewriterKey { keysTyped += 1 } }
    let k = e.beginText(at: pt(50, 60))
    #expect(e.editingText == k)
    e.updateText(k, text: "hello", rangedAttributes: [RangedTextAttribute(range: Utf8Range(start: 0, end: 2), attribute: .underline(true))])
    #expect(keysTyped == 1)
    e.endText()
    #expect(e.editingText == nil && e.store.strokes.keys.count == 1 && e.canUndo)
    guard case .text(let t)? = e.store.strokes[k] else { Issue.record("text"); return }
    #expect(t.text == "hello" && t.affine.tx == 50 && t.affine.ty == 60)
    #expect(t.textStyle.maxWidth == 600 && t.textStyle.rangedTextAttributes.count == 1)
    #expect(e.textStroke(at: pt(60, 70)) == k)
    #expect(e.textStroke(at: pt(5, 5)) == nil)
    e.undo()
    #expect(e.store.strokes.keys.isEmpty)
}

@MainActor @Test func typewriterEmptyTextIsRemovedAndEditingEmptiedTextRecords() {
    let e = Engine()
    _ = e.beginText(at: pt(0, 0))
    e.endText()
    #expect(e.store.strokes.keys.isEmpty && !e.canUndo)
    let k = e.beginText(at: pt(0, 0))
    e.updateText(k, text: "x", rangedAttributes: [])
    e.endText()
    e.beginEditing(k)
    e.updateText(k, text: "", rangedAttributes: [])
    e.endText()
    #expect(e.store.strokes.keys.isEmpty)
    e.undo()
    #expect(e.store.strokes.keys.count == 1)
}

@MainActor @Test func typewriterPenClickStartsAndReopensText() {
    let e = Engine()
    e.setPenStyle(.typewriter)
    e.handle(sample(.down, pt(100, 100), device: .mouse))
    e.handle(sample(.up, pt(100, 100), device: .mouse))
    let k = e.editingText!
    e.updateText(k, text: "abc", rangedAttributes: [])
    e.handleKey(KeyEvent(.escape))
    #expect(e.editingText == nil)
    e.handle(sample(.down, pt(110, 105), device: .mouse))
    #expect(e.editingText == k)
    #expect(e.store.strokes.keys.count == 1)
}

@MainActor @Test func typewriterStyleToggles() {
    let e = Engine()
    #expect(e.config.typewriter.textStyle.fontWeight == 500)
    e.toggleTextStyle(.bold)
    #expect(e.config.typewriter.textStyle.fontWeight == 700)
    e.toggleTextStyle(.bold)
    e.toggleTextStyle(.italic)
    #expect(e.config.typewriter.textStyle.fontWeight == 500 && e.config.typewriter.textStyle.fontStyle == .italic)

    let k = e.beginText(at: pt(0, 0))
    e.updateText(k, text: "hello world", rangedAttributes: [])
    e.toggleTextStyle(.underline, range: Utf8Range(start: 0, end: 5))
    func attrs() -> [RangedTextAttribute] { if case .text(let t)? = e.store.strokes[k] { t.textStyle.rangedTextAttributes } else { [] } }
    #expect(attrs() == [RangedTextAttribute(range: Utf8Range(start: 0, end: 5), attribute: .underline(true))])
    e.toggleTextStyle(.underline, range: Utf8Range(start: 1, end: 3)) // punches a hole
    #expect(Set(attrs().map(\.range)) == [Utf8Range(start: 0, end: 1), Utf8Range(start: 3, end: 5)])
    e.toggleTextStyle(.strikethrough) // whole text
    #expect(attrs().contains(RangedTextAttribute(range: Utf8Range(start: 0, end: 11), attribute: .strikethrough(true))))
    e.toggleTextStyle(.bold)
    guard case .text(let t)? = e.store.strokes[k] else { Issue.record("text"); return }
    #expect(t.textStyle.fontWeight == 700)
    e.endText()
}

// MARK: Config

@MainActor @Test func penConfigRoundTripsThroughJSON() throws {
    var c = PenConfig()
    c.brush.style = .textured
    c.brush.nib = .calligraphy
    c.brush.shapeRecognition = true
    c.brush.solidOptions.strokeColor = RGBA(r: 0.1, g: 0.2, b: 0.3, a: 0.4)
    c.shaper.builderType = .fociEllipse
    c.shaper.style = .rough
    c.shaper.constraints = Constraints(enabled: true, ratios: [.golden, .oneToOne])
    c.eraser.style = .split
    c.eraser.width = 30
    c.selector.style = .intersectingPath
    c.tools.style = .laser
    c.typewriter.textStyle.fontFamily = "Helvetica"
    c.typewriter.textWidth = 321
    c.shortcuts[.mouseSecondaryButton] = .changePenStyle(style: .selector, mode: .toggle)
    c.lockEraser = true
    c.snapPositions = true
    let data = try JSONEncoder().encode(c)
    let d = try JSONDecoder().decode(PenConfig.self, from: data)
    #expect(d.brush.style == .textured && d.brush.nib == .calligraphy && d.brush.shapeRecognition)
    #expect(d.brush.solidOptions.strokeColor == RGBA(r: 0.1, g: 0.2, b: 0.3, a: 0.4))
    #expect(d.brush.markerOptions.strokeWidth == 12 && d.brush.markerOptions.pressureCurve == .const)
    #expect(d.shaper.builderType == .fociEllipse && d.shaper.style == .rough)
    #expect(d.shaper.constraints == Constraints(enabled: true, ratios: [.golden, .oneToOne]))
    #expect(d.eraser.style == .split && d.eraser.width == 30)
    #expect(d.selector.style == .intersectingPath && d.tools.style == .laser)
    #expect(d.typewriter.textStyle.fontFamily == "Helvetica" && d.typewriter.textWidth == 321)
    #expect(d.shortcuts == c.shortcuts)
    #expect(d.lockEraser && d.snapPositions)
    // Missing keys fall back to defaults.
    let empty = try JSONDecoder().decode(PenConfig.self, from: Data("{}".utf8))
    #expect(empty.shortcuts == PenConfig.defaultShortcuts && empty.eraser.width == 12 && empty.typewriter.textWidth == 600)
    #expect(empty.shortcuts[.keyboardCtrlSpace] == .changePenStyle(style: .tools, mode: .toggle))
}

@MainActor @Test func nibModulationReachesStoredPressure() {
    let e = simpleEngine()
    e.config.brush.nib = .calligraphy
    drag(e, [pt(0, 0), pt(100, 0), pt(200, 0)]) // along the default nib angle's thin direction differs from vertical
    let horizontal = e.store.strokes[e.store.strokes.keys[0]]
    let e2 = simpleEngine()
    e2.config.brush.nib = .calligraphy
    drag(e2, [pt(0, 0), pt(0, 100), pt(0, 200)])
    let vertical = e2.store.strokes[e2.store.strokes.keys[0]]
    func avgPressure(_ s: Stroke?) -> Double {
        guard case .brush(let b)? = s else { return -1 }
        let p = b.path.segments.map(\.end.pressure)
        return p.reduce(0, +) / Double(p.count)
    }
    #expect(avgPressure(horizontal) != avgPressure(vertical))
}
