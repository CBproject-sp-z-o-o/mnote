import Foundation
import MnoteEngine
import Testing

@testable import MnoteCore

@Suite @MainActor struct SecondReviewTests {
    private func store() -> DraftStore { DraftStore(directory: safetyDirectory()) }

    /// Item 3: set aside today, however old the file was.
    @Test func quarantineCountsFromTheDayOfTheMove() throws {
        let store = store()
        try FileManager.default.createDirectory(
            at: store.directory, withIntermediateDirectories: true)
        let file = store.directory.appending(path: "\(UUID().uuidString).draft")
        try Data("not a draft".utf8).write(to: file)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -90 * 86400)], ofItemAtPath: file.path)
        store.quarantineUnreadable()
        store.quarantineUnreadable()
        let kept = try FileManager.default.contentsOfDirectory(
            atPath: store.directory.appending(path: "Unreadable").path)
        #expect(kept.count == 1)
        store.quarantineUnreadable(now: Date(timeIntervalSinceNow: 31 * 86400))
        let later = try FileManager.default.contentsOfDirectory(
            atPath: store.directory.appending(path: "Unreadable").path)
        #expect(later.isEmpty)
    }

    /// Item 4: a reader took the file while we had unsaved ink; after the save nothing is left to
    /// ask about.
    @Test func aReaderLeavesNoStaleDraft() async {
        let store = store()
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 3)
        await session.keepBeforeYielding()
        session.saved(Data([3]), revision: 3)
        await session.readerFinished(disk: Data([3]))
        #expect(store.read(session.draftID) == nil)
        #expect(await session.fileChanged(disk: theirs) == .reload)
    }

    /// Item 7: a conflict found while a save ran is not forgotten when the save ends.
    @Test func aSaveDoesNotClearAConflict() async {
        let store = store()
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 3)
        #expect(await session.fileChanged(disk: theirs) == .conflict)
        session.saved(Data([3]), revision: 3)
        #expect(session.status == .conflict)
        #expect(store.read(session.draftID) != nil)
    }

    /// Item 10.
    @Test func theFirstStrokeIsInADraftAtOnce() async throws {
        let store = store()
        let (session, engine) = open(store, file: Data([0]))
        draw(session, engine, to: 1)
        try await Task.sleep(for: .seconds(1))
        #expect(store.read(session.draftID)?.data == Data([1]))
    }
}
