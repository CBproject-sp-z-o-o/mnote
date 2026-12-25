public import Foundation
public import MnoteEngine
public import Observation

/// One open document: the engine, the state the UI shows, what is saved, and the draft.
@MainActor @Observable
public final class DocumentSession {
    public private(set) var engine: any DocumentEngine
    public private(set) var state: UiState?
    /// Errors and notices, shown to the user.
    public var errorMessage: String? { didSet { if errorMessage == nil { noticeFile = nil } } }
    /// A file the notice is about, e.g. the backup, which the user can be shown.
    public var noticeFile: URL?
    /// The pen the toolbar shows: the choice at once, the engine's value once it has applied it.
    public var penStyle: PenStyle { pendingPenStyle?.style ?? state?.penStyle ?? .brush }

    private var pendingPenStyle: (command: UInt64, style: PenStyle)?
    private var savedRevision: UInt64 = 0
    public private(set) var contentRevision: UInt64 = 0
    /// Revision held by the draft on disk, nil while there is none which is worth having.
    private var draftRevision: UInt64?
    /// A draft which was asked for whatever the revisions say, and is not written yet.
    private var owed = false
    /// The content of the file which others wrote, as last noticed.
    @ObservationIgnored private var foreign: String?
    /// What `foreign` was when the question on screen was asked.
    @ObservationIgnored private var asked: String??

    /// Another application wrote the file while we had ink of our own.
    public private(set) var conflict = false { didSet { updateGuard() } }
    /// Ink was set aside because someone asked to write the file; the draft must stay.
    @ObservationIgnored private var keptRevision: UInt64?
    public private(set) var isRecovering = false
    public private(set) var isDeleted = false { didSet { updateGuard() } }
    /// Consulted by the writing threads.
    @ObservationIgnored public let writeGuard = WriteGuard()
    @ObservationIgnored private var claim: DraftClaim?

    public var status: DocumentStatus {
        if isRecovering { return .recovering }
        if isDeleted { return .deleted }
        if conflict { return .conflict }
        if gate.isLocked { return .olderLocked(dirty: isDirty) }
        return isDirty ? .dirty : .clean
    }

    private func updateGuard() {
        writeGuard.blocked = gate.isLocked || conflict || isDeleted
    }

    /// Whether there is content which the file does not have.
    public var isDirty: Bool { isRecovered || contentRevision > savedRevision }
    /// The content came from a draft or a crash: the file does not have it.
    private var isRecovered = false

    public var gate: SaveGate { didSet { updateGuard() } }
    public let draftID: UUID
    public var name: String
    public var fileURL: URL?

    /// Called on every growth of `contentRevision`.
    @ObservationIgnored public var onContentChange: (() -> Void)?
    /// The canvas: a newer frame can be acquired.
    @ObservationIgnored public var onFrameReady: (() -> Void)?
    /// The engine was replaced, so views holding it must be rebuilt.
    public private(set) var generation = 0

    @ObservationIgnored private let drafts: DraftStore
    @ObservationIgnored private var schedule = DraftSchedule()
    @ObservationIgnored private var draftTimer: Task<Void, Never>?
    @ObservationIgnored private var events: Task<Void, Never>?
    @ObservationIgnored private var draftWrite: Task<Void, Never>?
    @ObservationIgnored private var savedData: Data?
    @ObservationIgnored private let reopen: @Sendable (Data) async throws -> any DocumentEngine

    public init(
        engine: any DocumentEngine, name: String, fileURL: URL? = nil,
        gate: SaveGate = SaveGate(), draftID: UUID = UUID(), drafts: DraftStore = DraftStore(),
        savedData: Data? = nil,
        reopen: @escaping @Sendable (Data) async throws -> any DocumentEngine = {
            // It was open a moment ago.
            try await EngineDocument.open(data: $0, allowLarge: true)
        }
    ) {
        self.engine = engine
        self.name = name
        self.fileURL = fileURL
        self.gate = gate
        self.draftID = draftID
        self.drafts = drafts
        self.savedData = savedData
        self.reopen = reopen
        claim = drafts.claim(draftID)
        writeGuard.base = fileURL == nil ? nil : savedData.map(contentHash)
        writeGuard.blocked = gate.isLocked
        attach(engine)
    }

    /// The newest revision in the draft file: a slower, older write must not replace it.
    @ObservationIgnored private var newest = Box<UInt64>(0)

    private func attach(_ engine: any DocumentEngine) {
        newest = Box(0)
        self.engine = engine
        state = try? engine.currentState()
        let base = state?.contentRevision ?? 0
        contentRevision = base
        savedRevision = base
        draftRevision = nil
        owed = false
        drafted = false
        firstDue = nil
        pendingPenStyle = nil
        events?.cancel()
        events = Task { [weak self, events = engine.events] in
            for await event in events {
                guard let self, !Task.isCancelled else { return }
                await self.handle(event)
            }
        }
    }

    /// Replace the engine, e.g. after a revert. The new content counts as saved.
    public func replace(engine: any DocumentEngine, savedData: Data?, gate: SaveGate) {
        self.savedData = savedData
        self.gate = gate
        isRecovered = false
        conflict = false
        isDeleted = false
        keptRevision = nil
        foreign = nil
        asked = nil
        writeGuard.base = fileURL == nil ? nil : savedData.map(contentHash)
        schedule.written()
        draftTimer?.cancel()
        attach(engine)
        generation += 1
    }

    func handle(_ event: EngineEvent) async {
        switch event {
        case .frameReady: onFrameReady?()
        case .stateChanged(_, let new): apply(new)
        case .error(let message): errorMessage = message
        case .poisoned(let message): await recover(message)
        }
    }

    public func apply(_ new: UiState) {
        if let state, new.seq <= state.seq { return }
        state = new
        if let pending = pendingPenStyle, new.appliedCommand >= pending.command {
            pendingPenStyle = nil
        }
        noteContent(new.contentRevision)
    }

    /// Ask the engine for its state now, e.g. before deciding whether there is something to save.
    public func refresh() {
        if let new = try? engine.currentState() { apply(new) }
    }

    private func noteContent(_ revision: UInt64) {
        guard revision > contentRevision else { return }
        contentRevision = revision
        schedule.changed(at: .now)
        armDraftTimer()
        onContentChange?()
    }

    public func undo() { engine.undo() }
    public func redo() { engine.redo() }

    public func setPenStyle(_ style: PenStyle) {
        let command = engine.setPenStyle(style)
        if command > 0 { pendingPenStyle = (command, style) }
    }

    /// The content now in the file.
    /// - Parameter hash: of `data`, if the writer computed it off the main thread already.
    /// - Parameter engine: which the data came from, if it can have been replaced since.
    public func saved(
        _ data: Data, revision: UInt64, hash: String? = nil, from engine: AnyObject? = nil
    ) {
        // Its revisions say nothing about the content there is now.
        if let engine, engine !== (self.engine as AnyObject) { return }
        // A write which finished after a newer one.
        guard revision >= savedRevision else { return }
        savedData = data
        writeGuard.base = hash ?? contentHash(data)
        savedRevision = revision
        // A deletion or conflict found while the write ran stays, and so does its draft: what
        // was written need not be in the file any more.
        guard !isDeleted, !conflict else { return }
        isRecovered = false
        if let kept = keptRevision, revision > kept { keptRevision = nil }
        // The save asked for by another writer: what it writes next may replace ours.
        guard keptRevision == nil else { return }
        if revision >= contentRevision {
            removeDraft()
            schedule.written()
            draftTimer?.cancel()
        } else {
            // A draft of no more than what was saved is of no use, and one with more belongs to
            // the previous file: write it anew.
            if draftRevision.map({ $0 <= revision }) ?? true { removeDraft() }
            owed = true
            Task { await writeDraft() }
        }
    }

    private func removeDraft() {
        drafts.remove(draftID)
        draftRevision = nil
        owed = false
    }

    /// Tell the user where a version is which could not stay in the file.
    public func noteKeptCopy(_ url: URL) {
        noticeFile = url
        errorMessage = SafeReplace.keptMessage(url)
    }

    // MARK: Changes by others

    /// Another application is about to write the file: put our unsaved ink aside first.
    public func keepBeforeYielding() async {
        await settle()
        guard isDirty else { return }
        keptRevision = contentRevision
        await writeDraft(force: true)
    }

    /// The content now on disk. After `.reload` the shell loads it and calls `replace`.
    /// - Parameter base: what was known about the file when `disk` was read, if a write of our own
    ///   can have happened since.
    public func fileChanged(disk: Data, base: String? = nil) async -> ChangeStep {
        await settle()
        // A large file takes longer to hash than the pen can wait.
        let hash = await Task.detached { contentHash(disk) }.value
        // Back again, unchanged.
        if isDeleted, hash == writeGuard.base {
            isDeleted = false
            return .ignore
        }
        let step = status.changeStep(
            disk: hash, base: base ?? writeGuard.base, kept: keptRevision != nil)
        if step == .conflict {
            foreign = hash
            isDeleted = false
            conflict = true
            markRecovered()
            await writeDraft(force: true)
        }
        return step
    }

    /// Before the content is replaced by what was opened. A file which holds something else than
    /// we know is a conflict to ask about, not the new base.
    public func mayRevert(disk: Data?) async -> Bool {
        await settle()
        guard let disk else {
            await fileDeleted()
            return false
        }
        let hash = await Task.detached { contentHash(disk) }.value
        guard hash != writeGuard.base else { return true }
        foreign = hash
        isDeleted = false
        conflict = true
        // Even unchanged, this window is now the only place with our content.
        markRecovered()
        await writeDraft(force: true)
        return false
    }

    /// The user is being asked about the file as last noticed: the answer is about that content.
    public func questionShown() { asked = .some(foreign) }

    /// A write was refused because the file holds something else than we know.
    public func writeWasRefused(disk: Data? = nil) async {
        if let disk { foreign = contentHash(disk) }
        guard !conflict else { return }
        conflict = true
        await writeDraft(force: true)
    }

    /// Someone who asked to read the file is done with it. Unlike a writer it replaces nothing, so
    /// what was set aside for it is not needed once the file has it.
    public func readerFinished(disk: Data?) async {
        await settle()
        guard keptRevision != nil, !conflict,
            isDirty || disk.map(contentHash) == writeGuard.base
        else { return }
        keptRevision = nil
        if !isDirty { removeDraft() }
    }

    /// The file is gone. Nothing writes it again before the user says so.
    public func fileDeleted() async {
        guard !isDeleted else { return }
        isDeleted = true
        foreign = nil
        await settle()
        // The content in memory may be the only copy, saved or not.
        markRecovered()
        await writeDraft(force: true)
    }

    /// Before the engine's content is replaced on the user's word: what was drawn after they gave
    /// it goes into a draft of its own, which is offered as an untitled copy.
    public func keepAside(since revision: UInt64) async throws -> Bool {
        await settle()
        guard contentRevision > revision else { return false }
        let result = try await engine.saveBytes(fileName: name)
        var info = draftInfo
        info.id = UUID()
        info.name = "\(name) (late strokes)"
        // Matches no file, so it never goes into one.
        info.baseHash = ""
        try drafts.write(Draft(info: info, data: result.data))
        return true
    }

    /// `discard`, unless something was drawn after `revision`.
    public func discard(upTo revision: UInt64) async -> Bool {
        await settle()
        guard contentRevision <= revision else { return false }
        discard()
        return true
    }



    /// Keep Mine: the next save may replace `disk`.
    /// - Returns: false if the file has content the question was not about; ask again.
    @discardableResult public func keepMine(over disk: Data?) -> Bool {
        let hash = disk.map(contentHash)
        if let asked, let hash, hash != asked, hash != writeGuard.base {
            foreign = hash
            self.asked = nil
            isDeleted = false
            conflict = true
            return false
        }
        asked = nil
        isDeleted = false
        conflict = false
        keptRevision = nil
        writeGuard.base = hash
        markRecovered()
        return true
    }

    /// The file and our content agree, or the content lives elsewhere now.
    public func release() {
        isDeleted = false
        keptRevision = nil
        conflict = false
        if !isDirty { removeDraft() }
    }

    /// The user chose to have none of the unsaved content.
    public func discard() {
        isDeleted = false
        isRecovered = false
        conflict = false
        keptRevision = nil
        draftTimer?.cancel()
        schedule.written()
        savedRevision = contentRevision
        removeDraft()
    }

    /// The engine holds content which is in a draft but not in the file.
    public func markRecovered() {
        isRecovered = true
        onContentChange?()
    }

    /// Adopt the content of a draft: dirty, and already in that draft.
    public func adopted(_ draft: Draft) {
        writeGuard.base = draft.info.baseHash
        draftRevision = contentRevision
        markRecovered()
    }

    // MARK: Drafts

    /// The first draft comes at once: until then a crash of the engine loses everything.
    @ObservationIgnored private var drafted = false
    @ObservationIgnored private var firstDue: ContinuousClock.Instant?

    private func armDraftTimer() {
        draftTimer?.cancel()
        guard var due = schedule.due else { return }
        if !drafted {
            firstDue = firstDue ?? .now + .milliseconds(300)
            due = min(due, firstDue!)
        }
        draftTimer = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.writeDraft()
        }
    }

    public var needsDraft: Bool {
        isDirty && (owed || draftRevision.map { contentRevision > $0 } ?? true)
    }

    private var draftInfo: Draft.Info {
        Draft.Info(
            id: draftID, name: name, filePath: fileURL?.path(percentEncoded: false),
            bookmark: fileURL.flatMap { try? $0.bookmarkData(options: Self.bookmarkOptions) },
            gate: gate, baseHash: writeGuard.base)
    }

    private static var bookmarkOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
            .withSecurityScope
        #else
            []
        #endif
    }

    /// Write the draft now if something is not in it yet. One write at a time, off the main thread.
    public func writeDraft(force: Bool = false) async {
        await draftWrite?.value
        if force, isDirty { owed = true }
        guard needsDraft else { return }
        draftTimer?.cancel()
        schedule.written()
        let engine = engine
        let drafts = drafts
        let info = draftInfo
        let newest = newest
        let task = Task {
            do {
                let revision = try await Self.writeDraft(
                    engine: engine, info: info, to: drafts, newest: newest)
                // A save or discard may have finished meanwhile.
                let older =
                    revision < self.savedRevision
                    || revision == self.savedRevision && !self.isDirty
                if older, self.keptRevision == nil, !self.conflict, !self.isDeleted {
                    self.removeDraft()
                } else {
                    self.draftRevision = revision
                    self.owed = false
                    self.drafted = true
                }
            } catch {
                self.errorMessage = "The draft could not be written: \(error.localizedDescription)"
                // Try again.
                self.schedule.changed(at: .now + .seconds(7))
                self.armDraftTimer()
            }
        }
        draftWrite = task
        await task.value
    }

    /// Apply what the engine has not told yet, strokes still in its queue included.
    public func settle() async {
        if let new = try? await engine.flushedState() { apply(new) }
    }

    /// The revision of what the user sees now, strokes still in the engine's queue included. At
    /// once, so that nothing drawn after a choice counts as seen when it was made.
    public func seenRevision() -> UInt64 {
        if let new = try? blocking({ [engine] in try await engine.flushedState() }) { apply(new) }
        return contentRevision
    }

    /// For quit: like `flushDraft` without blocking.
    public func keepForQuit() async throws {
        await settle()
        await draftWrite?.value
        guard needsDraft else { return }
        draftRevision = try await Self.writeDraft(
            engine: engine, info: draftInfo, to: drafts, newest: newest)
        owed = false
    }

    /// The document is closed: its draft, if any, is free to be recovered.
    public func end() {
        draftTimer?.cancel()
        events?.cancel()
        claim = nil
    }

    /// Block writes while the content is being replaced, e.g. a revert.
    public func holdWrites(_ hold: Bool) {
        if hold { writeGuard.blocked = true } else { updateGuard() }
    }

    /// For resign-active and background: returns after the draft is on disk.
    public func flushDraft() throws {
        let engine = engine
        // Strokes still in the queue count too.
        if let new = try? blocking({ try await engine.flushedState() }) { apply(new) }
        guard needsDraft else { return }
        let drafts = drafts
        let info = draftInfo
        let newest = newest
        draftRevision = try blocking {
            try await Self.writeDraft(engine: engine, info: info, to: drafts, newest: newest)
        }
        owed = false
    }

    private nonisolated static func writeDraft(
        engine: any DocumentEngine, info: Draft.Info, to drafts: DraftStore, newest: Box<UInt64>
    ) async throws -> UInt64 {
        let result = try await engine.saveBytes(fileName: info.name)
        try newest.withLock { written in
            guard result.contentRevision >= written else { return }
            try drafts.write(Draft(info: info, data: result.data))
            written = result.contentRevision
        }
        return result.contentRevision
    }

    // MARK: Crash of the engine

    private func recover(_ message: String) async {
        isRecovering = true
        defer { isRecovering = false }
        await draftWrite?.value
        // Only a draft written since the last save: one which the save could not remove is older
        // than the file.
        let draft = draftRevision == nil ? nil : drafts.read(draftID)
        guard let data = draft?.data ?? savedData else {
            errorMessage = "The document engine stopped and there is nothing to reopen. \(message)"
            return
        }
        do {
            let engine = try await reopen(data)
            let dirty = draft != nil
            attach(engine)
            // What was written and not yet reported may be newer than what was reopened: a save
            // must not replace it unasked.
            writeGuard.base = fileURL == nil ? nil : draft.map(\.info.baseHash) ?? contentHash(data)
            // The draft holds content the file does not have.
            if dirty {
                draftRevision = contentRevision
                markRecovered()
            }
            generation += 1
            errorMessage =
                "The document engine stopped and the document was reopened from the last "
                + (dirty ? "draft." : "save.") + " Changes made after it are lost."
        } catch {
            errorMessage = "The document could not be reopened: \(error.localizedDescription)"
        }
    }
}
