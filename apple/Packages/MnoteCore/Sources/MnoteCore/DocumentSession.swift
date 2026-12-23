public import Foundation
public import MnoteEngine
public import Observation

/// One open document: the engine, the state the UI shows, what is saved, and the draft.
@MainActor @Observable
public final class DocumentSession {
    public private(set) var engine: any DocumentEngine
    public private(set) var state: UiState?
    /// Errors of posted commands, shown to the user.
    public var errorMessage: String?
    /// The pen the toolbar shows: the choice at once, the engine's value once it has applied it.
    public var penStyle: PenStyle { pendingPenStyle?.style ?? state?.penStyle ?? .brush }

    private var pendingPenStyle: (command: UInt64, style: PenStyle)?
    private var savedRevision: UInt64 = 0
    public private(set) var contentRevision: UInt64 = 0
    /// Revision held by the draft on disk.
    private var draftRevision: UInt64 = 0

    /// Whether there is content which the file does not have.
    public var isDirty: Bool { isRecovered || contentRevision > savedRevision }
    /// The content came from a draft or a crash: the file does not have it.
    private var isRecovered = false

    public var gate: SaveGate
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
            try await EngineDocument.open(data: $0)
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
        attach(engine)
    }

    private func attach(_ engine: any DocumentEngine) {
        self.engine = engine
        state = try? engine.currentState()
        let base = state?.contentRevision ?? 0
        contentRevision = base
        savedRevision = base
        draftRevision = base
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
    public func saved(_ data: Data, revision: UInt64) {
        savedData = data
        isRecovered = false
        savedRevision = max(savedRevision, revision)
        if revision >= contentRevision {
            drafts.remove(draftID)
            draftRevision = revision
            schedule.written()
            draftTimer?.cancel()
        }
    }

    /// The user wants none of the unsaved content.
    public func discard() {
        isRecovered = false
        draftTimer?.cancel()
        schedule.written()
        savedRevision = contentRevision
        drafts.remove(draftID)
    }

    /// The engine holds content which is in a draft but not in the file.
    public func markRecovered() {
        isRecovered = true
        onContentChange?()
    }

    // MARK: Drafts

    private func armDraftTimer() {
        draftTimer?.cancel()
        guard let due = schedule.due else { return }
        draftTimer = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            guard !Task.isCancelled else { return }
            await self?.writeDraft()
        }
    }

    public var needsDraft: Bool { isDirty && contentRevision > draftRevision }

    private var draftInfo: Draft.Info {
        Draft.Info(
            id: draftID, name: name, filePath: fileURL?.path(percentEncoded: false),
            bookmark: fileURL.flatMap { try? $0.bookmarkData(options: Self.bookmarkOptions) },
            gate: gate)
    }

    private static var bookmarkOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
            .withSecurityScope
        #else
            []
        #endif
    }

    /// Write the draft now if something is not in it yet. One write at a time, off the main thread.
    public func writeDraft() async {
        await draftWrite?.value
        guard needsDraft else { return }
        draftTimer?.cancel()
        schedule.written()
        let engine = engine
        let drafts = drafts
        let info = draftInfo
        let task = Task {
            do {
                let revision = try await Self.writeDraft(engine: engine, info: info, to: drafts)
                // A save or discard may have finished meanwhile.
                if revision <= self.savedRevision {
                    drafts.remove(info.id)
                } else {
                    self.draftRevision = revision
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

    /// For quit, resign-active and background: returns after the draft is on disk.
    public func flushDraft() throws {
        let engine = engine
        // Strokes still in the queue count too.
        if let new = try? blocking({ try await engine.flushedState() }) { apply(new) }
        guard needsDraft else { return }
        let drafts = drafts
        let info = draftInfo
        draftRevision = try blocking {
            try await Self.writeDraft(engine: engine, info: info, to: drafts)
        }
    }

    private nonisolated static func writeDraft(
        engine: any DocumentEngine, info: Draft.Info, to drafts: DraftStore
    ) async throws -> UInt64 {
        let result = try await engine.saveBytes(fileName: info.name)
        try drafts.write(Draft(info: info, data: result.data))
        return result.contentRevision
    }

    // MARK: Crash of the engine

    private func recover(_ message: String) async {
        let draft = drafts.read(draftID)
        guard let data = draft?.data ?? savedData else {
            errorMessage = "The document engine stopped and there is nothing to reopen. \(message)"
            return
        }
        do {
            let engine = try await reopen(data)
            let dirty = draft != nil
            attach(engine)
            // The draft holds content the file does not have.
            if dirty { markRecovered() }
            generation += 1
            errorMessage =
                "The document engine stopped and the document was reopened from the last "
                + (dirty ? "draft." : "save.") + " Changes made after it are lost."
        } catch {
            errorMessage = "The document could not be reopened: \(error.localizedDescription)"
        }
    }
}
