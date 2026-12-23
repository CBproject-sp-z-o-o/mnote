import Foundation
import MnoteEngine
import Synchronization
import Testing

@testable import MnoteCore

private func temporaryDirectory() throws -> URL {
    let url = URL.temporaryDirectory.appending(path: "mnote-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private let builtIn = #"{"background":{"color":{"r":1},"pattern":"dots"},"layout":"infinite"}"#
private let changed = #"{"background":{"color":{"r":0.5},"pattern":"grid"},"layout":"infinite"}"#

@Suite @MainActor struct DefaultsTests {
    @Test func persistsAtOnceAndReloads() throws {
        let url = try temporaryDirectory().appending(path: "d.json")
        let store = DefaultsStore(url: url, builtIn: builtIn)
        #expect(store.documentJSON == builtIn)
        store.use(documentJSON: changed)
        #expect(DefaultsStore(url: url, builtIn: builtIn).documentJSON == changed)
        store.reset()
        #expect(DefaultsStore(url: url, builtIn: builtIn).documentJSON == builtIn)
    }

    @Test(arguments: ["", "not json", "[1]", #"{"background":3,"layout":"infinite"}"#, "{}"])
    func corruptDataFallsBack(_ content: String) throws {
        let url = try temporaryDirectory().appending(path: "d.json")
        try Data(content.utf8).write(to: url)
        #expect(DefaultsStore(url: url, builtIn: builtIn).documentJSON == builtIn)
    }

    @Test func rejectsInvalidInput() throws {
        let store = DefaultsStore(url: try temporaryDirectory().appending(path: "d"), builtIn: builtIn)
        store.use(documentJSON: "{}")
        #expect(store.documentJSON == builtIn)
    }

    /// Against the real engine: what is stored is what a new document gets.
    @Test func newDocumentTakesTheDefaults() async throws {
        let url = try temporaryDirectory().appending(path: "d.json")
        let store = DefaultsStore(url: url)
        store.update { document in
            var background = document[object: "background"]!
            var color = background[object: "color"]!
            color[double: "r"] = 0.25
            background[object: "color"] = color
            background[string: "pattern"] = "grid"
            document[object: "background"] = background
        }
        let engine = try EngineDocument(
            configJSON: DefaultsStore(url: url).newDocumentConfigJSON)
        let actual = JSONObject(try await engine.documentConfigJSON())!
        #expect(actual.object("background")?[string: "pattern"] == "grid")
        #expect(actual.object("background")?.object("color")?[double: "r"] == 0.25)
    }
}

@Suite struct DraftTests {
    @Test func roundTripAndRemove() throws {
        let store = DraftStore(directory: try temporaryDirectory())
        let draft = Draft(
            info: .init(
                id: UUID(), name: "a", filePath: "/x/a.rnote",
                gate: SaveGate(origin: .olderRnote(version: "0.14.2")),
                date: Date(timeIntervalSince1970: 1)),
            data: Data([1, 2, 3]))
        try store.write(draft)
        #expect(store.all() == [draft])
        store.remove(draft.id)
        #expect(store.all().isEmpty)
    }

    @Test func damagedFilesAreSkipped() throws {
        let store = DraftStore(directory: try temporaryDirectory())
        try Data([255, 255, 255, 255, 0]).write(to: store.directory.appending(path: "a.draft"))
        try Data().write(to: store.directory.appending(path: "b.draft"))
        #expect(store.all().isEmpty)
    }

    @Test func atomicWriteKeepsOldFileOnFailure() throws {
        let directory = try temporaryDirectory()
        let url = directory.appending(path: "f")
        try AtomicFile.write(Data([1]), to: url)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        #expect(throws: CocoaError.self) { try AtomicFile.write(Data([2]), to: url) }
        #expect(try Data(contentsOf: url) == Data([1]))
    }

    @Test func schedule() {
        var schedule = DraftSchedule()
        let start = ContinuousClock.now
        #expect(schedule.due == nil)
        schedule.changed(at: start)
        #expect(schedule.due == start + .seconds(3))
        // Drawing without pause: still due before 30 s.
        for second in 1...29 { schedule.changed(at: start + .seconds(second)) }
        #expect(schedule.due! <= start + .seconds(30))
        schedule.written()
        #expect(schedule.due == nil)
    }
}

@Suite struct OlderFileTests {
    @Test(arguments: [("0.14.2", true), ("0.5.13", true), ("0.15.0", false), ("1.0.0", false),
        ("garbage", true)])
    func versions(_ version: String, _ older: Bool) {
        let gate = SaveGate(origin: FileOrigin(sourceFormatVersion: version, isRnote: true))
        #expect(gate.isLocked == older)
    }

    @Test func choices() {
        #expect(FileOrigin(sourceFormatVersion: nil, isRnote: true) == .current)
        #expect(
            SaveChoice.options(for: .olderRnote(version: "0.14.2"))
                == [.upgradeKeepingBackup, .saveCopy])
        #expect(SaveChoice.options(for: .foreign) == [.saveCopy])
        var gate = SaveGate(origin: .olderRnote(version: "0.14.2"))
        gate.unlock()
        #expect(!gate.isLocked)
    }

    @Test func backupNeverOverwrites() throws {
        let directory = try temporaryDirectory()
        let original = directory.appending(path: "n.rnote")
        try Data([1]).write(to: original)
        let first = try Backup.keep(original: original, version: "0.14.2", fallback: directory)
        #expect(first.lastPathComponent == "n (rnote 0.14.2 backup).rnote")
        try Data([2]).write(to: original)
        let second = try Backup.keep(original: original, version: "0.14.2", fallback: directory)
        #expect(second != first)
        #expect(try Data(contentsOf: first) == Data([1]))
    }

    @Test func backupFallsBack() throws {
        let readOnly = try temporaryDirectory()
        let fallback = try temporaryDirectory()
        let original = readOnly.appending(path: "n.rnote")
        try Data([1]).write(to: original)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o500], ofItemAtPath: readOnly.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: readOnly.path)
        }
        let backup = try Backup.keep(original: original, version: "0.14.2", fallback: fallback)
        #expect(backup.deletingLastPathComponent().path == fallback.path)
    }
}
