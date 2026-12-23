import Foundation
import MnoteEngine
import Testing

@testable import MnoteCore

/// For what the real engine cannot be made to do on demand.
private final class FakeEngine: DocumentEngine {
    let events: AsyncStream<EngineEvent>
    let sourceFormatVersion: String? = nil
    let content = Box<UInt64>(0)

    init() { (events, _) = AsyncStream.makeStream() }

    static func state(seq: UInt64, content: UInt64, applied: UInt64 = 0, pen: PenStyle = .brush)
        -> UiState
    {
        UiState(
            seq: seq, appliedCommand: applied, contentRevision: content, canUndo: content > 0,
            canRedo: false, penStyle: pen, penStyleOverride: nil, penMode: .pen,
            handlingTextInput: false, hasSelection: false, layout: .infinite,
            documentBounds: DocRect(x: 0, y: 0, width: 1, height: 1), formatWidth: 1,
            formatHeight: 1)
    }
    func currentState() throws -> UiState {
        Self.state(seq: content.value, content: content.value)
    }
    func flushedState() async throws -> UiState { try currentState() }
    func saveBytes(fileName: String) async throws -> SaveResult {
        SaveResult(data: Data([UInt8(content.value)]), contentRevision: content.value)
    }
    func documentConfigJSON() async throws -> String { "{}" }
    func setDocumentConfigJSON(_ json: String) throws -> UInt64 { 1 }
    func undo() -> UInt64 { 1 }
    func redo() -> UInt64 { 1 }
    func setPenStyle(_ style: PenStyle) -> UInt64 { 5 }
}

@MainActor private func session(_ engine: FakeEngine, _ store: DraftStore) -> DocumentSession {
    DocumentSession(engine: engine, name: "t", drafts: store, reopen: { _ in FakeEngine() })
}

private func store() -> DraftStore {
    DraftStore(directory: URL.temporaryDirectory.appending(path: "mnote-s-\(UUID().uuidString)"))
}

@Suite @MainActor struct SessionTests {
    @Test func optimisticPenStyle() {
        let session = session(FakeEngine(), store())
        session.setPenStyle(.eraser)
        #expect(session.penStyle == .eraser)
        // An older state does not undo the choice.
        session.apply(FakeEngine.state(seq: 1, content: 0, applied: 4, pen: .brush))
        #expect(session.penStyle == .eraser)
        session.apply(FakeEngine.state(seq: 2, content: 0, applied: 5, pen: .eraser))
        session.apply(FakeEngine.state(seq: 3, content: 0, applied: 6, pen: .shaper))
        #expect(session.penStyle == .shaper)
    }

    @Test func draftUntilSaved() async {
        let engine = FakeEngine()
        let drafts = store()
        let session = session(engine, drafts)
        engine.content.value = 3
        session.apply(FakeEngine.state(seq: 1, content: 3))
        #expect(session.isDirty)
        await session.writeDraft()
        #expect(drafts.read(session.draftID)?.data == Data([3]))
        // A save of older content keeps the draft.
        session.saved(Data([2]), revision: 2)
        #expect(drafts.read(session.draftID) != nil)
        session.saved(Data([3]), revision: 3)
        #expect(drafts.read(session.draftID) == nil)
        #expect(!session.isDirty)
    }

    @Test func flushWritesSynchronously() throws {
        let engine = FakeEngine()
        let drafts = store()
        let session = session(engine, drafts)
        engine.content.value = 1
        try session.flushDraft()
        #expect(drafts.read(session.draftID) != nil)
        session.discard()
        #expect(drafts.read(session.draftID) == nil)
    }

    @Test func poisonedReopensFromDraft() async throws {
        let engine = FakeEngine()
        let drafts = store()
        let session = session(engine, drafts)
        engine.content.value = 1
        try session.flushDraft()
        await session.handle(.poisoned("boom"))
        #expect(session.engine !== engine)
        #expect(session.isDirty)
        #expect(session.errorMessage != nil)
        #expect(drafts.read(session.draftID) != nil)
    }
}
