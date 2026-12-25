import Darwin
import Foundation
import MnoteEngine
import Testing

@testable import MnoteCore

private func chmod(_ url: URL, _ mode: Int) {
    try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
}

@Suite @MainActor struct ThirdReviewTests {
    let folder = safetyDirectory()
    var drafts: DraftStore { DraftStore(directory: folder.appending(path: "drafts")) }

    /// Item 1: another application's write which nobody noticed yet.
    @Test func revertDoesNotAdoptAnUnseenFile() async {
        let (session, engine) = open(drafts, file: Data([0]))
        draw(session, engine, to: 1)
        session.saved(Data([1]), revision: 1)
        #expect(await !session.mayRevert(disk: theirs))
        #expect(session.status == .conflict)
        #expect(session.writeGuard.base == contentHash(Data([1])))
    }

    /// Item 1: unchanged since the save, but the window is all that still has it.
    @Test func anUnchangedDocumentIsDraftedWhenItsFileIsReplaced() async {
        let store = drafts
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 1)
        session.saved(Data([1]), revision: 1)
        #expect(await !session.mayRevert(disk: theirs))
        #expect(store.read(session.draftID)?.data == Data([1]))
    }

    /// Item 1: nor does Keep Mine adopt what arrived after the question.
    @Test func keepMineAsksAgainAboutANewerFile() async {
        let (session, engine) = open(drafts, file: Data([0]))
        draw(session, engine, to: 1)
        #expect(await session.fileChanged(disk: theirs) == .conflict)
        session.questionShown()
        #expect(!session.keepMine(over: Data([201])))
        #expect(session.status == .conflict)
        session.questionShown()
        #expect(session.keepMine(over: Data([201])))
        #expect(session.writeGuard.base == contentHash(Data([201])))
    }

    /// Item 2: deleted, unchanged, and no draft can be written.
    @Test func aFailedForcedDraftStaysNeeded() async throws {
        let store = drafts
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 1)
        session.saved(Data([1]), revision: 1)
        chmod(store.directory, 0o500)
        defer { chmod(store.directory, 0o700) }
        await session.fileDeleted()
        await #expect(throws: (any Error).self) { try await session.keepForQuit() }
        #expect(throws: (any Error).self) { try session.flushDraft() }
        chmod(store.directory, 0o700)
        try session.flushDraft()
        #expect(store.read(session.draftID)?.data == Data([1]))
    }

    /// Item 5: the draft could not be removed after a save, then the engine crashes.
    @Test func aCrashDoesNotBringBackAStaleDraft() async throws {
        let store = drafts
        let engine = Fake()
        let reopened = Box<Data?>(nil)
        let session = DocumentSession(
            engine: engine, name: "t", drafts: store,
            reopen: {
                reopened.value = $0
                return Fake()
            })
        draw(session, engine, to: 1)
        await session.writeDraft()
        draw(session, engine, to: 2)
        chmod(store.directory, 0o500)
        defer { chmod(store.directory, 0o700) }
        session.saved(Data([2]), revision: 2)
        await session.handle(.poisoned("test"))
        #expect(reopened.value == Data([2]))
    }

    /// Item 5: nor is it offered at the next start.
    @Test func aStaleDraftIsNotRecovered() async {
        let store = drafts
        var opened: (DocumentSession, Fake)? = open(store, file: Data([0]))
        let (session, engine) = opened!
        draw(session, engine, to: 1)
        await session.writeDraft()
        draw(session, engine, to: 2)
        chmod(store.directory, 0o500)
        session.saved(Data([2]), revision: 2)
        chmod(store.directory, 0o700)
        session.end()
        opened = nil
        #expect(store.orphans().isEmpty)
        #expect(store.all().isEmpty)
    }

    /// Item 6.
    @Test func aLateSaveDoesNotClearTheDeletedState() async {
        let store = drafts
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 1)
        await session.fileDeleted()
        session.saved(Data([1]), revision: 1)
        #expect(session.status == .deleted)
        #expect(store.read(session.draftID)?.data == Data([1]))
    }
}

@Suite struct ThirdReviewReplaceTests {
    let folder = safetyDirectory()
    var file: URL { folder.appending(path: "a.rnote") }
    var rescue: URL { folder.appending(path: "rescue") }
    let old = Data("old".utf8)
    let ours = Data("ours".utf8)
    let theirs = Data("theirs".utf8)

    private func replace(
        meanwhile: (() -> Void)? = nil, beforeSwapBack: (() throws -> Void)? = nil
    ) throws -> SafeReplace.Outcome {
        try SafeReplace.replace(
            file, with: ours, base: contentHash(old), rescue: rescue, meanwhile: meanwhile,
            beforeSwapBack: beforeSwapBack)
    }

    private func foreign() { try? theirs.write(to: file, options: .atomic) }

    /// Item 4: theirs came out, and cannot go back because the file is gone.
    @Test func aFailedSwapBackSaysWhereTheirsIs() throws {
        try old.write(to: file)
        let outcome = try replace(meanwhile: foreign) {
            try FileManager.default.removeItem(at: file)
        }
        guard case .keptAside(let copy, then: .deleted) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(try Data(contentsOf: copy) == theirs)
    }

    /// Item 4: the same while ours stays in the file.
    @Test func aRefusedSwapBackSaysWhereTheirsIs() throws {
        try old.write(to: file)
        let outcome = try replace(meanwhile: foreign) { chflags(file.path, UInt32(UF_IMMUTABLE)) }
        chflags(file.path, 0)
        guard case .keptAside(let copy, then: .replaced) = outcome else {
            Issue.record("\(outcome)")
            return
        }
        #expect(try Data(contentsOf: copy) == theirs)
        #expect(try Data(contentsOf: file) == ours)
    }

    /// Item 4: killed between the two exchanges.
    @Test func aStrandedVersionIsFoundAtLaunch() throws {
        struct Killed: Error {}
        try old.write(to: file)
        #expect(throws: Killed.self) { try replace(meanwhile: foreign) { throw Killed() } }
        let found = SafeReplace.leftovers(rescue: rescue)
        #expect(found.count == 1)
        #expect(found.first.flatMap { try? Data(contentsOf: $0.copy) } == theirs)
        #expect(found.first?.target.lastPathComponent == "a.rnote")
        #expect(SafeReplace.leftovers(rescue: rescue).isEmpty)
    }

    /// Item 7.
    @Test func aReadOnlyFileIsNotOverwritten() throws {
        try old.write(to: file)
        chmod(file, 0o444)
        #expect(throws: (any Error).self) { try replace() }
        #expect(try Data(contentsOf: file) == old)
    }
}
