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
        reloadWhileDrawing, saveCopy, closeAndReopen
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

    init() {
        file = folder.appending(path: "a.rnote")
        drafts = DraftStore(directory: folder.appending(path: "drafts"))
        try! Data([0]).write(to: file)
        engine = Ink([0])
        session = DocumentSession(
            engine: engine, name: "a", fileURL: file, drafts: drafts, savedData: Data([0]))
    }

    private var disk: Data? { try? Data(contentsOf: file) }

    private func write() async throws {
        await session.settle()
        guard !session.writeGuard.blocked else { return }
        let result = try await engine.saveBytes(fileName: "a")
        switch try SafeReplace.replace(
            file, with: result.data, base: session.writeGuard.base,
            rescue: folder.appending(path: "rescue"))
        {
        case .replaced: session.saved(result.data, revision: result.contentRevision)
        case .changedByOthers, .unreadable: await session.writeWasRefused()
        case .deleted: await session.fileDeleted()
        }
    }

    private func look() async {
        guard let disk else { return }
        if await session.fileChanged(disk: disk) == .reload {
            engine = Ink([UInt8](disk))
            session.replace(engine: engine, savedData: disk, gate: SaveGate())
        }
    }

    private func save() async throws {
        await look()
        if session.status.saveStep(hasFile: true) == .write { try await write() }
    }

    private func theirs() throws {
        excused.formUnion(disk ?? Data())
        try Data([200 + next % 50]).write(to: file, options: .atomic)
        next += 1
    }

    private func reload(drawingMeanwhile: Bool) async throws {
        guard session.status == .conflict, let disk else { return }
        let chosen = session.contentRevision
        excused.formUnion(engine.strokes)
        if drawingMeanwhile { draw() }
        _ = try await session.keepAside(since: chosen)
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
            try FileManager.default.removeItem(at: file)
            await session.fileDeleted()
        case .reader:
            await session.keepBeforeYielding()
            if session.status.mayAutosave { try await write() }
            await session.readerFinished(disk: disk)
        case .keepMine:
            guard session.status == .conflict || session.status == .deleted else { return }
            session.keepMine(over: disk)
            try await write()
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
            guard step == .close, let disk else { return }
            session.end()
            engine = Ink([UInt8](disk))
            session = DocumentSession(
                engine: engine, name: "a", fileURL: file, drafts: drafts, savedData: disk)
            for draft in drafts.orphans() where draft.id != session.draftID {
                switch RecoveryStep(draft: draft, disk: disk) {
                case .redundant: break
                case .intoOriginal, .asCopy: copies.formUnion(draft.data)
                }
                drafts.remove(draft.id)
            }
        }
    }

    /// Where ink is. What is only in memory does not survive for ever, but it is not lost.
    var kept: Set<UInt8> {
        var all = Set(engine.strokes).union(disk ?? Data()).union(copies)
        for draft in drafts.all() { all.formUnion(draft.data) }
        let rescue = folder.appending(path: "rescue")
        for name in (try? FileManager.default.contentsOfDirectory(atPath: rescue.path)) ?? [] {
            all.formUnion((try? Data(contentsOf: rescue.appending(path: name))) ?? Data())
        }
        return all
    }

    func end() {
        session.end()
        try? FileManager.default.removeItem(at: folder)
    }
}

@Suite @MainActor struct ExhaustiveTests {
    /// Every sequence of events up to four long: ink is never lost without a choice.
    @Test(.timeLimit(.minutes(10))) func inkSurvivesEverySequence() async throws {
        var sequences: [[Event]] = [[]]
        for _ in 0..<4 {
            sequences = sequences.flatMap { start in Event.allCases.map { start + [$0] } }
        }
        // Each also starting with ink, which most sequences need to have something to lose.
        var failures: [String] = []
        for sequence in sequences {
            let world = World()
            defer { world.end() }
            for (count, event) in ([.draw] + sequence).enumerated() {
                try await world.perform(event)
                let lost = world.drawn.subtracting(world.excused).subtracting(world.kept)
                if !lost.isEmpty {
                    failures.append("\(([.draw] + sequence)[0...count]) lost \(lost)")
                    break
                }
            }
            if failures.count > 20 { break }
        }
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }
}
