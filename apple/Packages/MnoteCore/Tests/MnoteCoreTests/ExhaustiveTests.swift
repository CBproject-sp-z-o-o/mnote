import Foundation
import MnoteEngine
import Testing

@testable import MnoteCore

/// A document whose ink is a set of stroke numbers, one byte each.
private final class Ink: DocumentEngine {
    let events: AsyncStream<EngineEvent>
    let sourceFormatVersion: String? = nil
    private let content: Box<(revision: UInt64, strokes: [UInt8])>
    var strokes: [UInt8] { content.value.strokes }

    init(_ strokes: [UInt8]) {
        (events, _) = AsyncStream.makeStream()
        content = Box((0, strokes))
    }
    func draw(_ stroke: UInt8) {
        content.withLock {
            $0.revision += 1
            $0.strokes.append(stroke)
        }
    }
    func currentState() throws -> UiState {
        let revision = content.value.revision
        return UiState(
            seq: revision, appliedCommand: 0, contentRevision: revision, canUndo: false,
            canRedo: false, penStyle: .brush, penStyleOverride: nil, penMode: .pen,
            handlingTextInput: false, hasSelection: false, layout: .infinite,
            documentBounds: DocRect(x: 0, y: 0, width: 1, height: 1), formatWidth: 1, formatHeight: 1)
    }
    func flushedState() async throws -> UiState { try currentState() }
    func saveBytes(fileName: String) async throws -> SaveResult {
        let now = content.value
        return SaveResult(data: Data(now.strokes), contentRevision: now.revision)
    }
    func documentConfigJSON() async throws -> String { "{}" }
    func setDocumentConfigJSON(_ json: String) throws -> UInt64 { 1 }
    func undo() -> UInt64 { 1 }
    func redo() -> UInt64 { 1 }
    func setPenStyle(_ style: PenStyle) -> UInt64 { 1 }
}

private enum Event: CaseIterable {
    case draw, save, externalNoticed, externalSilent, delete, reader, keepMine, reload,
        reloadWhileDrawing, saveCopy, closeAndReopen, quit, revert,
        /// Another application writes while the conflict question is up.
        keepMineAfterAnotherWrite,
        /// The file is replaced now, the session hears of it later.
        saveLate, saveArrives,
        draft, lockDrafts, unlockDrafts, engineCrash,
        /// A draft which a save cannot remove.
        saveLeavingDraft
}

/// One document as a shell drives it, with the real session, rules, drafts and file replacement.
@MainActor private final class World {
    let folder = safetyDirectory()
    let file: URL
    let drafts: DraftStore
    var engine: Ink
    var session: DocumentSession
    var next: UInt8 = 1
    var drawn: Set<UInt8> = []
    /// The user chose to drop these, or another application replaced a file which had them.
    var excused: Set<UInt8> = []
    var copies: Set<UInt8> = []
    /// Content as it was opened, for Revert.
    var opened = Data([0])
    var late: (data: Data, revision: UInt64, engine: Ink)?
    let reopened = Box<Ink?>(nil)

    init() {
        file = folder.appending(path: "a.rnote")
        drafts = DraftStore(directory: folder.appending(path: "drafts"))
        try! Data([0]).write(to: file)
        engine = Ink([0])
        session = Self.session(engine, file, drafts, Data([0]), reopened)
    }

    private static func session(
        _ engine: Ink, _ file: URL, _ drafts: DraftStore, _ data: Data, _ reopened: Box<Ink?>
    ) -> DocumentSession {
        DocumentSession(
            engine: engine, name: "a", fileURL: file, drafts: drafts, savedData: data,
            reopen: {
                let engine = Ink([UInt8]($0))
                reopened.value = engine
                return engine
            })
    }

    private func lock(_ locked: Bool) {
        try? FileManager.default.setAttributes(
            [.posixPermissions: locked ? 0o500 : 0o700], ofItemAtPath: drafts.directory.path)
    }

    private var disk: Data? { try? Data(contentsOf: file) }

    private func write(late isLate: Bool = false) async throws {
        await session.settle()
        guard !session.writeGuard.blocked else { return }
        let result = try await engine.saveBytes(fileName: "a")
        var outcome = try SafeReplace.replace(
            file, with: result.data, base: session.writeGuard.base,
            rescue: folder.appending(path: "rescue"))
        if case .keptAside(_, let then) = outcome { outcome = then }
        switch outcome {
        case .replaced:
            // As the shells do on the writing thread.
            session.writeGuard.base = contentHash(result.data)
            if isLate {
                late = (result.data, result.contentRevision, engine)
            } else {
                session.saved(result.data, revision: result.contentRevision, from: engine)
            }
        case .changedByOthers, .unreadable: await session.writeWasRefused(disk: disk)
        case .deleted: await session.fileDeleted()
        case .keptAside: break  // already unwrapped
        }
    }

    private func look() async {
        guard let disk else { return }
        if await session.fileChanged(disk: disk) == .reload {
            engine = Ink([UInt8](disk))
            session.replace(engine: engine, savedData: disk, gate: SaveGate())
        }
    }

    private func save(late: Bool = false) async throws {
        await look()
        if session.status.saveStep(hasFile: true) == .write { try await write(late: late) }
    }

    /// Another application writes: its version counts like a stroke of ours.
    private func theirs() throws {
        excused.formUnion(disk ?? Data())
        try Data([next]).write(to: file, options: .atomic)
        drawn.insert(next)
        next += 1
    }

    private func keepMine(anotherWriteMeanwhile: Bool) async throws {
        guard session.status == .conflict || session.status == .deleted else { return }
        session.questionShown()
        let shown = disk
        if anotherWriteMeanwhile { try theirs() }
        guard session.keepMine(over: disk) else { return }
        excused.formUnion(shown ?? Data())
        try await write()
    }

    private func revert() async throws {
        guard session.status == .clean || session.status == .dirty, let disk,
            await session.mayRevert(disk: disk)
        else { return }
        excused.formUnion(engine.strokes)
        engine = Ink([UInt8](opened))
        session.discard()
        session.replace(engine: engine, savedData: disk, gate: SaveGate())
        if disk != opened {
            session.markRecovered()
            try await write()
        }
    }

    private func quit() async throws {
        await session.settle()
        // Without a draft the application stays.
        do { try await session.keepForQuit() } catch { return }
        reopen()
    }

    /// What was in memory is gone; another start reads the file and finds the drafts.
    private func reopen() {
        session.end()
        if disk == nil { try! Data([0]).write(to: file) }
        let data = disk!
        engine = Ink([UInt8](data))
        opened = data
        late = nil
        lock(false)
        session = Self.session(engine, file, drafts, data, reopened)
        for draft in drafts.all() where draft.id != session.draftID {
            switch RecoveryStep(draft: draft, disk: data) {
            case .redundant: break
            case .intoOriginal, .asCopy: copies.formUnion(draft.data)
            }
            drafts.remove(draft.id)
        }
    }

    private func reload(drawingMeanwhile: Bool) async throws {
        guard session.status == .conflict, let disk else { return }
        let chosen = session.contentRevision
        let chosenStrokes = engine.strokes
        if drawingMeanwhile { draw() }
        // The shells stop here if the late strokes cannot be put aside.
        do { _ = try await session.keepAside(since: chosen) } catch { return }
        excused.formUnion(chosenStrokes)
        session.discard()
        engine = Ink([UInt8](disk))
        session.replace(engine: engine, savedData: disk, gate: SaveGate())
    }

    private func draw() {
        engine.draw(next)
        drawn.insert(next)
        next += 1
        session.refresh()
    }

    func perform(_ event: Event) async throws {
        switch event {
        case .draw: draw()
        case .save: try await save()
        case .externalNoticed:
            try theirs()
            await look()
        case .externalSilent: try theirs()
        case .delete:
            guard disk != nil else { return }
            // Whoever deletes a file is not asked about its content; memory must still have it.
            excused.formUnion(Set(disk ?? Data()).subtracting(engine.strokes))
            try FileManager.default.removeItem(at: file)
            await session.fileDeleted()
        case .reader:
            await session.keepBeforeYielding()
            if session.status.mayAutosave { try await write() }
            await session.readerFinished(disk: disk)
        case .keepMine: try await keepMine(anotherWriteMeanwhile: false)
        case .keepMineAfterAnotherWrite: try await keepMine(anotherWriteMeanwhile: true)
        case .reload: try await reload(drawingMeanwhile: false)
        case .reloadWhileDrawing: try await reload(drawingMeanwhile: true)
        case .saveCopy:
            let revision = session.contentRevision
            let result = try await engine.saveBytes(fileName: "copy")
            copies.formUnion(result.data)
            _ = await session.discard(upTo: revision)
        case .closeAndReopen:
            await look()
            await session.settle()
            var step = session.status.closeStep(hasFile: true)
            if step == .writeThenClose {
                try await write()
                step = session.status == .clean ? .close : .askConflict
            }
            // Every question is answered with Cancel.
            guard step == .close else { return }
            if session.status != .clean {
                do { try await session.keepForQuit() } catch { return }
            }
            reopen()
        case .quit: try await quit()
        case .revert: try await revert()
        case .saveLate: if late == nil { try await save(late: true) }
        case .saveArrives:
            if let done = late {
                late = nil
                session.saved(done.data, revision: done.revision, from: done.engine)
            }
        case .draft: await session.writeDraft()
        case .lockDrafts: lock(true)
        case .unlockDrafts: lock(false)
        case .engineCrash:
            // What only memory had is gone with the engine.
            excused.formUnion(Set(engine.strokes).subtracting(elsewhere))
            reopened.value = nil
            await session.handle(.poisoned("test"))
            if let new = reopened.value { engine = new }
            late = nil
        case .saveLeavingDraft:
            await session.writeDraft()
            draw()
            lock(true)
            try await save()
            lock(false)
        }
    }

    /// Where ink is. What is only in memory does not survive for ever, but it is not lost.
    var kept: Set<UInt8> { elsewhere.union(engine.strokes) }

    private var elsewhere: Set<UInt8> {
        var all = Set(disk ?? Data()).union(copies)
        for draft in drafts.all() { all.formUnion(draft.data) }
        let rescue = folder.appending(path: "rescue")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: rescue.path)) ?? [] {
            all.formUnion((try? Data(contentsOf: rescue.appending(path: name))) ?? Data())
        }
        return all
    }

    func end() {
        lock(false)
        session.end()
        try? FileManager.default.removeItem(at: folder)
    }
}

/// Reproducible.
private struct Seeded: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@Suite @MainActor struct ExhaustiveTests {
    /// Every sequence of events up to three long, and many longer ones: a version of the content,
    /// ours or another application's, is on disk, in a draft, a copy or a backup, in the open
    /// window, or was dropped by a choice.
    @Test(.timeLimit(.minutes(15))) func inkSurvivesEverySequence() async throws {
        var sequences: [[Event]] = [[]]
        for _ in 0..<3 {
            sequences = sequences.flatMap { start in Event.allCases.map { start + [$0] } }
        }
        var random = Seeded(state: 3)
        for _ in 0..<12_000 {
            sequences.append(
                (0..<Int.random(in: 4...8, using: &random)).map { _ in
                    Event.allCases.randomElement(using: &random)!
                })
        }
        var failures: [[Event]: String] = [:]
        for sequence in sequences {
            let world = World()
            defer { world.end() }
            // Each also starting with ink, which most sequences need to have something to lose.
            for (count, event) in ([.draw] + sequence).enumerated() {
                try await world.perform(event)
                let lost = world.drawn.subtracting(world.excused).subtracting(world.kept)
                if !lost.isEmpty {
                    failures[Array(([.draw] + sequence)[0...count])] = "lost \(lost)"
                    break
                }
            }
            if failures.count > 40 { break }
        }
        let shortest = failures.sorted { $0.key.count < $1.key.count }.prefix(12)
        #expect(failures.isEmpty, "\(shortest.map { "\($0.key) \($0.value)" }.joined(separator: "\n"))")
    }
}
