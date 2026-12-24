import Foundation
@testable import MnoteCanvas
import MnoteEngine
import Testing

/// What the real engine keeps when the pen leaves or the window goes away.
@Suite(.serialized) struct EngineInterruptionTests {
    let document: EngineDocument
    let controller: CanvasController

    init() async throws {
        document = try EngineDocument()
        controller = try CanvasController(source: document)
        controller.resize([900, 700], scale: 2)
        try await settle()
    }

    private func settle() async throws {
        _ = try await document.handle.flush()
        _ = controller.render(into: { nil }, targetTime: 0)
    }

    private func send(_ phase: MnotePenPhase, _ x: Double, _ y: Double) async throws {
        controller.input([MnotePenSample(time: CanvasClock.now(), x: x, y: y, phase: phase, tool: MnoteTool_Mouse)])
        try await settle()
    }

    private func click(_ x: Double, _ y: Double) async throws {
        try await send(MnotePenPhase_Down, x, y)
        try await send(MnotePenPhase_Up, x, y)
    }

    /// The pointer hovers, leaves, and the window loses focus.
    private func hoverAndLeave() async throws {
        try await send(MnotePenPhase_Hover, 500, 500)
        controller.endHover()
        controller.endInput()
        try await settle()
    }

    private var state: UiState { get throws { try document.handle.uiState() } }

    private func selectAStroke() async throws {
        try await send(MnotePenPhase_Down, 100, 200)
        try await send(MnotePenPhase_Move, 200, 220)
        try await send(MnotePenPhase_Up, 300, 260)
        _ = document.handle.setPenStyle(style: .selector)
        _ = document.handle.selectAll()
        try await settle()
    }

    @Test func aSelectionSurvives() async throws {
        try await selectAStroke()
        #expect(try state.hasSelection)
        try await hoverAndLeave()
        #expect(try state.hasSelection)
        // A selection is what a drag from its middle moves: the bounds the canvas coalesces by hold it.
        _ = controller.render(into: { nil }, targetTime: 0)
        let middle = controller.camera.documentPoint([200, 230])
        #expect(controller.selectionBounds?.contains(CGPoint(x: middle.x, y: middle.y)) == true)
        #expect(controller.selectionBounds?.contains(CGPoint(x: 700, y: 600)) == false)
    }

    /// The first click of a polyline, then everything which can interrupt: the second click on the last
    /// point still finishes it.
    @Test func aShapeBetweenClicksSurvives() async throws {
        _ = document.handle.setPenStyle(style: .shaper)
        let config = try await document.handle.pensConfigJson()
        let polyline = config.replacingOccurrences(of: "\"builder_type\":\"line\"", with: "\"builder_type\":\"polyline\"")
        #expect(polyline != config)
        _ = try document.handle.setPensConfigJson(json: polyline)
        try await click(100, 100)
        try await click(300, 120)
        try await hoverAndLeave()
        #expect(try !state.canUndo)
        try await click(300, 120)
        #expect(try state.canUndo)
    }

    /// A palm or the first finger of a pinch: no ink, no undo step, and the selection stays.
    @Test func aDiscardedStrokeLeavesNothing() async throws {
        try await send(MnotePenPhase_Down, 100, 100)
        try await send(MnotePenPhase_Move, 110, 104)
        controller.giveUpFingerStroke(.secondFinger)
        try await settle()
        #expect(!controller.isPenDown)
        #expect(try !state.canUndo)
    }

    @Test func discardingKeepsTheSelection() async throws {
        try await selectAStroke()
        try await send(MnotePenPhase_Down, 700, 600)
        controller.giveUpFingerStroke(.systemGesture)
        try await settle()
        #expect(try state.hasSelection)
    }

    @Test func textEditingSurvives() async throws {
        _ = document.handle.setPenStyle(style: .typewriter)
        try await click(200, 200)
        #expect(try state.handlingTextInput)
        try await hoverAndLeave()
        #expect(try state.handlingTextInput)
    }
}
