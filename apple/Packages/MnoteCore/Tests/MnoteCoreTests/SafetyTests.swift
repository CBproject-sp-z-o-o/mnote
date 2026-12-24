import Foundation
import MnoteEngine
import Testing

@testable import MnoteCore

private func temporaryDirectory() -> URL {
    let url = URL.temporaryDirectory.appending(path: "mnote-safety-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private final class Fake: DocumentEngine {
    let events: AsyncStream<EngineEvent>
    let sourceFormatVersion: String? = nil
    let content = Box<UInt64>(0)
    init() { (events, _) = AsyncStream.makeStream() }
    func currentState() throws -> UiState {
        UiState(
            seq: content.value, appliedCommand: 0, contentRevision: content.value, canUndo: false,
            canRedo: false, penStyle: .brush, penStyleOverride: nil, penMode: .pen,
            handlingTextInput: false, hasSelection: false, layout: .infinite,
            documentBounds: DocRect(x: 0, y: 0, width: 1, height: 1), formatWidth: 1, formatHeight: 1)
    }
    func flushedState() async throws -> UiState { try currentState() }
    func saveBytes(fileName: String) async throws -> SaveResult {
        SaveResult(data: Data([UInt8(content.value)]), contentRevision: content.value)
    }
    func documentConfigJSON() async throws -> String { "{}" }
    func setDocumentConfigJSON(_ json: String) throws -> UInt64 { 1 }
    func undo() -> UInt64 { 1 }
    func redo() -> UInt64 { 1 }
    func setPenStyle(_ style: PenStyle) -> UInt64 { 1 }
}

@MainActor private func open(_ drafts: DraftStore, file: Data) -> (DocumentSession, Fake) {
    let engine = Fake()
    let session = DocumentSession(
        engine: engine, name: "t", fileURL: URL(filePath: "/x/t.rnote"), drafts: drafts,
        savedData: file)
    return (session, engine)
}

@MainActor private func draw(_ session: DocumentSession, _ engine: Fake, to revision: UInt64) {
    engine.content.value = revision
    session.refresh()
}

private let theirs = Data([200])

@Suite struct RuleTests {
    let all: [DocumentStatus] = [
        .clean, .dirty, .conflict, .olderLocked(dirty: false), .olderLocked(dirty: true), .recovering,
    ]

    /// Nothing which holds ink of its own is closed, reloaded or autosaved over silently.
    @Test func inkIsNeverDropped() {
        for status in [DocumentStatus.dirty, .conflict, .olderLocked(dirty: true)] {
            #expect(status.closeStep(hasFile: true) != .close)
            #expect(status.saveStep(hasFile: true) != .nothing)
            #expect(status.changeStep(disk: "b", base: "a", kept: false) != .reload)
        }
        for status in all where status != .dirty { #expect(!status.mayAutosave) }
        #expect(DocumentStatus.clean.changeStep(disk: "b", base: "a", kept: true) == .conflict)
        #expect(DocumentStatus.clean.changeStep(disk: "a", base: "a", kept: true) == .ignore)
    }

    @Test func writeGuard() {
        let guardian = WriteGuard()
        guardian.base = contentHash(Data([1]))
        #expect(guardian.refusal(overwriting: Data([1])) == nil)
        #expect(guardian.refusal(overwriting: theirs) == .changedByOthers)
        guardian.blocked = true
        #expect(guardian.refusal(overwriting: Data([1])) == .blocked)
    }

    @Test func recovery() {
        let draft = Draft(
            info: .init(id: UUID(), name: "a", filePath: "/a", baseHash: contentHash(Data([1]))),
            data: Data([2]))
        #expect(RecoveryStep(draft: draft, disk: Data([1])) == .intoOriginal)
        #expect(RecoveryStep(draft: draft, disk: Data([2])) == .redundant)
        // Review item 5: a stale draft must not replace a newer file.
        #expect(RecoveryStep(draft: draft, disk: theirs) == .asCopy)
        #expect(RecoveryStep(draft: draft, disk: nil) == .asCopy)
    }
}

@Suite @MainActor struct ConflictTests {
    private func drafts() -> DraftStore { DraftStore(directory: temporaryDirectory()) }

    /// Review items 1 and 3.
    @Test func conflictKeepsOursUntilTheUserChooses() async {
        let store = drafts()
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 3)
        #expect(await session.fileChanged(disk: theirs) == .conflict)
        #expect(session.status == .conflict)
        #expect(session.writeGuard.refusal(overwriting: theirs) == .blocked)
        #expect(store.read(session.draftID)?.data == Data([3]))
        #expect(session.status.saveStep(hasFile: true) == .askConflict)
        #expect(session.status.closeStep(hasFile: true) == .askConflict)
        session.keepMine(over: theirs)
        #expect(session.status == .dirty)
        #expect(session.writeGuard.refusal(overwriting: theirs) == nil)
        session.saved(Data([3]), revision: 3)
        #expect(store.read(session.draftID) == nil)
    }

    /// Review item 2: the writer asks us to save, then overwrites what we saved.
    @Test func mergingWriter() async {
        let store = drafts()
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 3)
        await session.keepBeforeYielding()
        session.saved(Data([3]), revision: 3)
        #expect(store.read(session.draftID) != nil)
        #expect(await session.fileChanged(disk: theirs) == .conflict)
        #expect(store.read(session.draftID) != nil)
    }

    /// A reader asking for the save changes nothing: the copy goes with the next save or at
    /// the next launch.
    @Test func coordinatedReader() async {
        let store = drafts()
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 3)
        await session.keepBeforeYielding()
        session.saved(Data([3]), revision: 3)
        #expect(RecoveryStep(draft: store.read(session.draftID)!, disk: Data([3])) == .redundant)
        draw(session, engine, to: 4)
        session.saved(Data([4]), revision: 4)
        #expect(store.read(session.draftID) == nil)
    }

    /// Review item 5: a draft never stays older than the saved file.
    @Test func draftIsNeverOlderThanTheFile() async {
        let store = drafts()
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 1)
        await session.writeDraft()
        draw(session, engine, to: 3)
        session.saved(Data([2]), revision: 2)
        await session.writeDraft()
        let draft = store.read(session.draftID)
        #expect(draft?.data == Data([3]))
        #expect(draft?.info.baseHash == contentHash(Data([2])))
    }

    /// Review items 4 and 11.
    @Test func liveDraftsAreNotOffered() async {
        let store = drafts()
        var session: DocumentSession?
        let engine = Fake()
        session = DocumentSession(engine: engine, name: "t", drafts: store)
        draw(session!, engine, to: 1)
        await session!.writeDraft()
        #expect(store.all().count == 1)
        #expect(store.orphans().isEmpty)
        session = nil
        // The session's tasks end on the main actor.
        for _ in 0..<100 where store.orphans().isEmpty { await Task.yield() }
        #expect(store.orphans().count == 1)
    }

    @Test func unreadableDraftsAreSetAsideNotDeleted() throws {
        let store = drafts()
        try Data([1, 2]).write(to: store.directory.appending(path: "\(UUID().uuidString).draft"))
        store.quarantineUnreadable()
        let kept = store.directory.appending(path: "Unreadable")
        #expect(try FileManager.default.contentsOfDirectory(atPath: kept.path).count == 1)
        store.quarantineUnreadable(now: .now + 31 * 86400)
        #expect(try FileManager.default.contentsOfDirectory(atPath: kept.path).isEmpty)
    }
}

/// Review item 10.
@Suite @MainActor struct DefaultsMergeTests {
    private let builtIn = #"{"background":{"color":1,"pattern":"dots"},"layout":"infinite"}"#

    @Test func missingKeyKeepsTheOthers() throws {
        let url = temporaryDirectory().appending(path: "d.json")
        try Data(#"{"background":{"pattern":"grid"}}"#.utf8).write(to: url)
        let store = DefaultsStore(url: url, builtIn: builtIn)
        #expect(store.document.object("background")?[string: "pattern"] == "grid")
        #expect(store.document[string: "layout"] == "infinite")
    }

    @Test func twoInstancesDoNotOverwriteEachOther() {
        let url = temporaryDirectory().appending(path: "d.json")
        let first = DefaultsStore(url: url, builtIn: builtIn)
        let second = DefaultsStore(url: url, builtIn: builtIn)
        first.update { $0[string: "layout"] = "fixed_size" }
        second.update {
            var background = $0[object: "background"]!
            background[string: "pattern"] = "grid"
            $0[object: "background"] = background
        }
        let third = DefaultsStore(url: url, builtIn: builtIn)
        #expect(third.document[string: "layout"] == "fixed_size")
        #expect(third.document.object("background")?[string: "pattern"] == "grid")
    }
}
