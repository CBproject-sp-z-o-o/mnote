import Foundation
import QuartzCore
import Testing

@testable import MnoteEngine

private func sample(_ x: Double, _ y: Double, _ time: Double, _ phase: Int32) -> MnotePenSample {
    MnotePenSample(
        time_s: time, x: x, y: y, pressure: 0.6, tilt_x: 0, tilt_y: 0,
        phase: UInt8(phase), tool: UInt8(0), modifiers: 0)
}

/// Phases and tools as in mnote.h: down 0, move 1, up 2; pen 0.
private func drawStroke(_ document: EngineDocument, at origin: (Double, Double)) -> UInt64 {
    let start = CACurrentMediaTime()
    var last: UInt64 = 0
    for i in 0...20 {
        let phase: Int32 = i == 0 ? 0 : (i == 20 ? 2 : 1)
        last = document.push([
            sample(
                origin.0 + Double(i) * 6, origin.1 + sin(Double(i)) * 8,
                start + Double(i) * 0.008, phase)
        ])
    }
    return last
}

/// The newest frame containing command `command` with everything rendered.
private func settledFrame(_ document: EngineDocument, after command: UInt64) async throws -> Frame {
    for _ in 0..<3000 {
        if let frame = document.frame(), frame.view.applied_command >= command,
            frame.placeholders.isEmpty
        {
            return frame
        }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw CancellationError()
}

private let camera = MnoteCamera(
    offset_x: 0, offset_y: 0, zoom: 1, scale_factor: 2, width: 800, height: 600)

@Test(.timeLimit(.minutes(1))) func drawSaveReopen() async throws {
    let document = try EngineDocument()
    document.setCamera(camera)
    let command = drawStroke(document, at: (100, 100))
    #expect(command > 0)

    let state = try await document.handle.flush()
    #expect(state.appliedCommand >= command)
    #expect(state.canUndo)
    #expect(state.contentRevision > 0)

    let frame = try await settledFrame(document, after: command)
    #expect(frame.images.count > 0)
    #expect(frame.images.allSatisfy { $0.len == Int($0.width) * Int($0.height) * 4 })

    let saved = try await document.handle.save(fileName: "test.rnote")
    #expect(saved.contentRevision == state.contentRevision)

    let reopened = try await EngineDocument.open(data: saved.data)
    #expect(reopened.handle.sourceFormatVersion() == "0.15.0")
    reopened.setCamera(camera)
    let second = drawStroke(reopened, at: (100, 300))
    let after = try await settledFrame(reopened, after: second)
    #expect(Set(after.images.map(\.group)).count == 2)

    // Frames stay readable after their document is closed.
    document.handle.close()
    #expect(document.frame() == nil)
    #expect(frame.images.first.map { $0.data.pointee } != nil)
    #expect(drawStroke(document, at: (0, 0)) == 0)
}

@Test(.timeLimit(.minutes(1))) func reportsEventsAndEndsTheStream() async throws {
    let document = try EngineDocument()
    let events = document.events
    let collected = Task {
        var frames = 0
        var states = 0
        for await event in events {
            switch event {
            case .frameReady: frames += 1
            case .stateChanged: states += 1
            case .error(let message), .poisoned(let message): Issue.record("\(message)")
            }
        }
        return (frames, states)
    }
    _ = document.handle.setPenStyle(style: .shaper)
    let state = try await document.handle.flush()
    #expect(state.penStyle == .shaper)
    document.handle.close()
    let (frames, states) = await collected.value
    #expect(frames >= 1)
    #expect(states >= 1)
}

@Test(.timeLimit(.minutes(1))) func errorsAreThrown() async throws {
    await #expect(throws: MnoteError.self) {
        try await EngineDocument.open(data: Data([1, 2, 3, 4, 5]))
    }
    #expect(throws: MnoteError.self) {
        _ = try EngineDocument(configJSON: "{")
    }
}

@Test(.timeLimit(.minutes(1))) func textAndClipboard() async throws {
    let document = try EngineDocument()
    _ = document.handle.insertText(text: "Zażółć", position: DocPoint(x: 50, y: 50))
    _ = document.handle.selectAll()
    let items = try await document.handle.copy()
    #expect(!items.isEmpty)
    try await document.handle.paste(items: items, position: nil)
    let png = try await document.handle.thumbnail(maxPx: 128, page: nil)
    #expect(png.starts(with: [0x89, 0x50]))
}

/// Each C enum is one type in Swift, with the width of the fields it goes into.
@Test func enumsAreNotAmbiguous() {
    let phase: MnotePenPhase = MnotePenPhase_Up
    let tool: MnoteTool = MnoteTool_Mouse
    let verb: MnotePathVerb = MnotePathVerb_Close
    let kind: MnoteOverlayKind = MnoteOverlayKind_Raster
    let widths: [UInt8] = [phase.rawValue, tool.rawValue]
    let wide: [UInt32] = [verb.rawValue, kind.rawValue]
    #expect(widths == [2, 2])
    #expect(wide == [4, 4])
}

@Test(.timeLimit(.minutes(1))) func buffersAreReadWhileTheFrameLives() async throws {
    let document = try EngineDocument()
    document.setCamera(camera)
    let command = drawStroke(document, at: (100, 100))
    _ = try await settledFrame(document, after: command)
    // The frame's last use is the call itself.
    let sum = try #require(document.frame()).withImages { images in
        images.reduce(0) { $0 + UnsafeBufferPointer(start: $1.data, count: $1.len).reduce(0) { $0 + Int($1) } }
    }
    #expect(sum > 0)
}

@MainActor @Test func makingAndReleasingADocumentDoNotBlockTheMainThread() throws {
    let clock = ContinuousClock()
    var document: EngineDocument?
    let made = try clock.measure { document = try EngineDocument() }
    _ = document?.handle.selectAll()
    let released = clock.measure { document = nil }
    print("EngineDocument() \(made), release \(released)")
    #expect(made < .milliseconds(50))
    #expect(released < .milliseconds(5))
}

/// Both builds: with MNOTE_TEST_HOOKS=1 the document crashes, without it nothing happens.
@Test(.timeLimit(.minutes(1))) func debugPanicPoisonsOnlyWithTestHooks() async throws {
    let document = try EngineDocument()
    let hooked = document.debugPanic()
    print("test hooks: \(hooked)")
    if hooked {
        await #expect(throws: MnoteError.self) { try await document.handle.flush() }
    } else {
        _ = try await document.handle.flush()
    }
}

@Test(.timeLimit(.minutes(1))) func selectionArrivesAsAGroup() async throws {
    let document = try EngineDocument()
    document.setCamera(camera)
    _ = drawStroke(document, at: (100, 100))
    document.handle.setPenStyle(style: .selector)
    _ = document.handle.setOverlayGroups(enabled: true)
    let selected = document.handle.selectAll()
    let frame = try await settledFrame(document, after: selected)
    let group = try #require(frame.groups.first)
    let content = group.content.pointee
    #expect(content.overlayItems.count > 0)
    #expect(content.pathElements.count > 0)
    #expect(frame.overlayItems.contains { $0.kind == MnoteOverlayKind_Group.rawValue })
}

@Test(.timeLimit(.minutes(1))) func discardedInputIsNotSaved() async throws {
    let document = try EngineDocument()
    document.setCamera(camera)
    document.push([sample(100, 100, CACurrentMediaTime(), 0), sample(200, 100, CACurrentMediaTime(), 1)])
    #expect(document.discardCurrentInput() > 0)
    let state = try await document.handle.flush()
    #expect(!state.canUndo)
}
