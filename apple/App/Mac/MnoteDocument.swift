#if os(macOS)
    import AppKit
    import MnoteCore
    import MnoteEngine
    import Observation
    import Synchronization

    /// What the window shows: nothing until the file is loaded.
    @Observable final class EditorModel {
        var session: DocumentSession?
    }

    /// The AppKit side of one document. Content, undo and drafts live in `session`, what may be
    /// written or closed is decided by `session.status`.
    @objc(MnoteDocument)
    final class MnoteDocument: NSDocument {
        let model = EditorModel()
        private(set) var session: DocumentSession? {
            get { model.session }
            set { model.session = newValue }
        }
        private var loading: Task<Void, any Error>?
        private var checking: Task<Void, Never>?
        /// The last of the queued writes of the file.
        private var writing: Task<Void, Never>?
        /// How many writes of the file have begun.
        private var writes = 0

        // Read by the nonisolated read and write callbacks.
        nonisolated private let engineBox = Box<EngineDocument?>(nil)
        nonisolated private let guardBox = Box<WriteGuard?>(nil)
        /// What was last written to the file.
        nonisolated private let written = Box<SaveResult?>(nil)
        /// Read from the file and not loaded into an engine yet.
        nonisolated private let unread = Box<(data: Data, isRnote: Bool)?>(nil)
        nonisolated private let refused = Box(false)
        nonisolated private let vanished = Box(false)
        nonisolated private let versions = Box<Date?>(nil)

        nonisolated private var keeping: InPlaceWrite.Keeping {
            InPlaceWrite.Keeping(versions: versions) { [weak self] copy in
                Task { @MainActor in self?.session?.noteKeptCopy(copy) }
            }
        }

        override nonisolated class var autosavesInPlace: Bool { true }
        // Unsaved documents are kept by `DraftStore`, not by AppKit's own autosave.
        override nonisolated class var autosavesDrafts: Bool { false }

        // MARK: Session

        private func makeSession(
            engine: EngineDocument, gate: SaveGate, data: Data?, draftID: UUID = UUID()
        ) -> DocumentSession {
            let session = DocumentSession(
                engine: engine, name: displayName, fileURL: fileURL, gate: gate, draftID: draftID,
                savedData: data)
            engineBox.value = engine
            guardBox.value = session.writeGuard
            hasUndoManager = false
            session.onContentChange = { [weak self] in self?.contentChanged() }
            self.session = session
            return session
        }

        private func contentChanged() {
            engineBox.value = session?.engine as? EngineDocument
            updateChangeCount(.changeDone)
        }

        override nonisolated var fileURL: URL? {
            get { super.fileURL }
            set {
                // Another file has versions of its own.
                if newValue != super.fileURL { versions.value = nil }
                super.fileURL = newValue
                Task { @MainActor in
                    self.session?.fileURL = self.fileURL
                    self.session?.name = self.displayName
                }
            }
        }

        override func makeWindowControllers() {
            if session == nil {
                if unread.value != nil {
                    startLoading()
                } else {
                    do {
                        let engine = try EngineDocument(
                            configJSON: DefaultsStore.shared.newDocumentConfigJSON)
                        _ = makeSession(engine: engine, gate: SaveGate(), data: nil)
                    } catch {
                        report(error)
                        return
                    }
                }
            }
            addWindowController(EditorWindowController(model: model))
        }

        // MARK: Reading

        override nonisolated func read(from data: Data, ofType typeName: String) throws {
            unread.value = (data, typeName != DocumentTypes.xopp)
            // Not concurrent, so this is the main thread.
            MainActor.assumeIsolated {
                if session != nil { revertContent() }
            }
        }

        private func startLoading() {
            guard loading == nil, let (data, isRnote) = unread.value else { return }
            loading = Task {
                do {
                    let loaded = try await loadAsking(data, isRnote: isRnote)
                    unread.value = nil
                    _ = makeSession(engine: loaded.engine, gate: loaded.gate, data: loaded.data)
                } catch {
                    // Declined by the user needs no alert.
                    if !(error is CancellationError) { report(error) }
                    close()
                    throw error
                }
            }
        }

        private func loadAsking(_ data: Data, isRnote: Bool) async throws -> LoadedDocument {
            do {
                return try await LoadedDocument.loadAsync(data: data, isRnote: isRnote)
            } catch let error where LoadedDocument.memoryNeeded(error) != nil {
                let agreed = await withCheckedContinuation { continuation in
                    ask(
                        .large(
                            displayName, memory: LoadedDocument.memoryNeeded(error)!,
                            open: { continuation.resume(returning: true) },
                            cancel: { continuation.resume(returning: false) }))
                }
                guard agreed else { throw CancellationError() }
                return try await LoadedDocument.loadAsync(
                    data: data, isRnote: isRnote, allowLarge: true)
            }
        }

        /// Returns when the document has its content.
        func ready() async throws {
            startLoading()
            try await loading?.value
        }

        /// The user's Revert: theirs replaces ours, but only once it could be read.
        private func revertContent() {
            guard let (data, isRnote) = unread.value, let session else { return }
            // Nothing may write the old content over the version being loaded.
            session.holdWrites(true)
            let chosen = session.seenRevision()
            loading = Task {
                do {
                    let loaded = try await LoadedDocument.loadAsync(
                        data: data, isRnote: isRnote, allowLarge: true)
                    try await keepLateStrokes(since: chosen)
                    session.discard()
                    install(loaded)
                } catch {
                    session.holdWrites(false)
                    report(error)
                }
                unread.value = nil
            }
        }

        /// Revert To, before AppKit replaces anything.
        override func revertToSaved(_ sender: Any?) {
            Task {
                guard await mayRevert() else { return }
                superRevertToSaved(sender)
            }
        }

        private func superRevertToSaved(_ sender: Any?) {
            super.revertToSaved(sender)
        }

        /// Not over a file which holds something else than we know: that is asked about.
        func mayRevert() async -> Bool {
            guard let session, let fileURL else { return true }
            await writing?.value
            switch await coordinatedRead(fileURL, presenter: Presenter(value: self)) {
            case .data(let disk):
                if await session.mayRevert(disk: disk) { return true }
                askAboutConflict()
            case .missing: await fileWasDeleted()
            case .unreadable: report(CocoaError(.fileReadNoPermission))
            }
            return false
        }

        /// Reload and Revert drop what the user saw when choosing, not what they drew since.
        private func keepLateStrokes(since revision: UInt64) async throws {
            guard let session, try await session.keepAside(since: revision) else { return }
            session.errorMessage =
                "What you drew while the file was loading is kept and offered at the next start."
        }

        private func install(_ loaded: LoadedDocument) {
            guard let session else { return }
            session.replace(engine: loaded.engine, savedData: loaded.data, gate: loaded.gate)
            engineBox.value = loaded.engine
            versions.value = nil
            updateChangeCount(.changeCleared)
            adoptModificationDate()
        }

        /// Take over the content of a draft, as unsaved changes. Never over other unsaved content.
        func recover(_ draft: Draft, asCopy: Bool) async throws {
            // A large draft asks like a file; declined, it stays on disk.
            let content = try await loadAsking(draft.data, isRnote: true)
            var disk: Data?
            if !asCopy, let fileURL { disk = await fileData(fileURL) }
            if let session, !session.status.isUnchanged { throw CocoaError(.featureUnsupported) }
            let session = makeSession(
                engine: content.engine, gate: asCopy ? SaveGate() : draft.info.gate, data: disk,
                draftID: draft.id)
            session.adopted(draft)
        }

        // MARK: Writing

        override nonisolated func canAsynchronouslyWrite(
            to url: URL, ofType typeName: String,
            for saveOperation: NSDocument.SaveOperationType
        ) -> Bool {
            true
        }

        override nonisolated func writeSafely(
            to url: URL, ofType typeName: String,
            for saveOperation: NSDocument.SaveOperationType
        ) throws {
            // At once: nothing below needs the main thread.
            unblockUserInteraction()
            let isOwnFile = url.standardizedFileURL == fileURL?.standardizedFileURL
            let writeGuard = guardBox.value
            // Another file is AppKit's to create; our own is only replaced if it is as we know it.
            guard isOwnFile, let writeGuard else {
                return try super.writeSafely(to: url, ofType: typeName, for: saveOperation)
            }
            guard let engine = engineBox.value else { throw CocoaError(.fileWriteUnknown) }
            switch try InPlaceWrite.write(
                url, engine: engine, writeGuard: writeGuard, keepVersion: false, keeping: keeping)
            {
            case .done(let done): written.value = done.saved
            case .refused:
                refused.value = true
                throw CocoaError(.userCancelled)
            case .deleted:
                vanished.value = true
                throw CocoaError(.userCancelled)
            }
        }

        /// Runs in the background: only here the document is encoded and written.
        override nonisolated func write(to url: URL, ofType typeName: String) throws {
            guard let engine = engineBox.value else { throw CocoaError(.fileWriteUnknown) }
            let name = url.lastPathComponent
            let result = try blocking { try await engine.saveBytes(fileName: name) }
            try AtomicFile.writeSynced(result.data, to: url)
            written.value = result
        }

        override func save(
            to url: URL, ofType typeName: String,
            for saveOperation: NSDocument.SaveOperationType,
            completionHandler: @escaping ((any Error)?) -> Void
        ) {
            let isNewFile = url.standardizedFileURL != fileURL?.standardizedFileURL
            if !isNewFile, fileType == DocumentTypes.rnote,
                saveOperation == .saveOperation || saveOperation == .autosaveInPlaceOperation,
                InPlaceWrite.allowed(url)
            {
                // Writes queue behind each other, and nothing else: AppKit calls this while it
                // holds file access or an activity of its own, and either of those, asked for
                // again here, would never be granted.
                let previous = writing
                writing = Task {
                    await previous?.value
                    let error = await writeInPlace(url, saveOperation)
                    completionHandler(error)
                    if (error as? CocoaError)?.code == .userCancelled { await writeWasRefused() }
                }
                return
            }
            refused.value = false
            vanished.value = false
            let engine = engineBox.value
            super.save(to: url, ofType: typeName, for: saveOperation) { [weak self] error in
                MainActor.assumeIsolated {
                    guard let self else { return completionHandler(error) }
                    if error == nil, saveOperation != .saveToOperation,
                        saveOperation != .autosaveElsewhereOperation,
                        let result = self.written.value
                    {
                        self.didSave(result, from: engine, toNewFile: isNewFile)
                    } else if self.vanished.value {
                        Task { await self.fileWasDeleted() }
                    } else if self.refused.value, self.session?.gate.isLocked == false {
                        // Someone else's content is in the file.
                        Task { await self.writeWasRefused() }
                    }
                    completionHandler(error)
                }
            }
        }

        private func writeInPlace(
            _ url: URL, _ operation: NSDocument.SaveOperationType
        ) async -> (any Error)? {
            guard let session, let engine = engineBox.value else {
                return CocoaError(.fileWriteUnknown)
            }
            writes += 1
            let changes = changeCountToken(for: operation)
            do {
                let done: InPlaceWrite.Done
                switch try await InPlaceWrite.replace(
                    url, engine: engine, writeGuard: session.writeGuard, presenter: self,
                    keepVersion: operation == .saveOperation, keeping: keeping)
                {
                case .done(let result): done = result
                case .refused: return CocoaError(.userCancelled)
                case .deleted:
                    await fileWasDeleted()
                    return CocoaError(.userCancelled)
                }
                fileModificationDate = done.modified
                updateChangeCount(withToken: changes, for: operation)
                didSave(done.saved, hash: done.hash, from: engine, toNewFile: false)
                return nil
            } catch {
                return error
            }
        }

        private func didSave(
            _ result: SaveResult, hash: String? = nil, from engine: EngineDocument?,
            toNewFile: Bool
        ) {
            guard let session else { return }
            // The content now lives in a file of the current format.
            if toNewFile {
                session.release()
                session.gate = SaveGate()
            }
            session.saved(result.data, revision: result.contentRevision, hash: hash, from: engine)
            session.refresh()
            // Drawn while the save ran.
            if session.isDirty { updateChangeCount(.changeDone) }
        }

        private func writeWasRefused() async {
            guard let session, !session.conflict, !session.isDeleted, !session.gate.isLocked
            else { return }
            var disk: Data?
            if let fileURL { disk = await fileData(fileURL) }
            await session.writeWasRefused(disk: disk)
            askAboutConflict()
        }

        override nonisolated func writableTypes(
            for saveOperation: NSDocument.SaveOperationType
        ) -> [String] {
            [DocumentTypes.rnote]
        }

        // Untitled documents are kept by `DraftStore` only: an AppKit autosave of them would be
        // reopened after a crash beside the recovered draft.
        override var hasUnautosavedChanges: Bool {
            (session?.writeGuard.blocked ?? true) || fileURL == nil
                ? false : super.hasUnautosavedChanges
        }

        override func autosave(
            withImplicitCancellability implicitlyCancellable: Bool,
            completionHandler: @escaping ((any Error)?) -> Void
        ) {
            // Synchronously when the file is as we left it: AppKit saves for a coordinated reader
            // or writer while it holds the document, and waits for this.
            if let session, !session.writeGuard.blocked, let fileURL,
                modificationDate(of: fileURL) == fileModificationDate
            {
                superAutosave(implicitlyCancellable, completionHandler)
                return
            }
            Task {
                await checkExternalChange()
                if let session, !session.writeGuard.blocked, fileURL != nil {
                    superAutosave(implicitlyCancellable, completionHandler)
                } else {
                    // Only the draft, until the user chose.
                    do {
                        try await session?.keepForQuit()
                        completionHandler(nil)
                    } catch {
                        // An error stops a quit or close which is under way. Claiming success
                        // there would lose the ink, and AppKit hangs on it.
                        completionHandler(CocoaError(.userCancelled))
                        askAboutUnsecured(error)
                    }
                }
            }
        }

        private func superAutosave(
            _ implicitlyCancellable: Bool, _ completionHandler: @escaping ((any Error)?) -> Void
        ) {
            super.autosave(
                withImplicitCancellability: implicitlyCancellable,
                completionHandler: completionHandler)
        }

        // MARK: Save

        override func save(_ sender: Any?) {
            Task { await performSave() }
        }

        /// What Save does in every state. Returns whether the file has the content now.
        @discardableResult func performSave() async -> Bool {
            guard let session else { return false }
            // Another application may have written the file without telling anyone.
            await checkExternalChange()
            await session.settle()
            switch session.status.saveStep(hasFile: fileURL != nil) {
            case .write:
                return await withCheckedContinuation { continuation in
                    Task { await writeOwnFile { continuation.resume(returning: $0) } }
                }
            case .askWhere:
                return await saveToChosenFile()
            case .askConflict:
                askAboutConflict()
                return false
            case .askDeleted:
                askAboutDeletion()
                return false
            case .askOlderFile:
                return await withCheckedContinuation { continuation in
                    askAboutOlderFile(allowingDiscard: false) { continuation.resume(returning: $0) }
                }
            case .nothing:
                if session.gate.isLocked {
                    session.errorMessage = "Nothing has changed, so the file stays as it is."
                }
                return true
            }
        }

        private func write(to url: URL, _ operation: NSDocument.SaveOperationType) async -> Bool {
            let error = await saveError(url, operation)
            // A refusal is answered by its own question.
            if let error, (error as? CocoaError)?.code != .userCancelled { report(error) }
            return error == nil
        }

        private func saveError(
            _ url: URL, _ operation: NSDocument.SaveOperationType
        ) async -> (any Error)? {
            await withCheckedContinuation { continuation in
                save(to: url, ofType: DocumentTypes.rnote, for: operation) {
                    continuation.resume(returning: $0)
                }
            }
        }

        /// Save into the document's file. If it does not take the content, a copy is offered.
        private func writeOwnFile(then: @escaping (Bool) -> Void) async {
            guard let fileURL else { return then(false) }
            guard let error = await saveError(fileURL, .saveOperation) else { return then(true) }
            guard (error as? CocoaError)?.code != .userCancelled else { return then(false) }
            #if DEBUG
                if Testing.argument != nil { Testing.lastError = error.localizedDescription }
            #endif
            ask(
                .unwritable(
                    displayName, reason: error.localizedDescription,
                    saveCopy: { Task { then(await self.saveToChosenFile()) } },
                    cancel: { then(false) }))
        }

        /// The save panel. The conflict or older file stays until the new file is written.
        private func saveToChosenFile() async -> Bool {
            guard let url = await chooseFile() else { return false }
            return await write(to: url, .saveAsOperation)
        }

        private func chooseFile() async -> URL? {
            #if DEBUG
                if Testing.argument != nil { return Testing.takePanelAnswer() }
            #endif
            guard let window = windowForSheet else { return nil }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [.init(DocumentTypes.rnote) ?? .data]
            panel.nameFieldStringValue = "\(displayName ?? "Note").rnote"
            return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
        }

        // MARK: Questions

        private func ask(_ prompt: DocumentPrompt) {
            #if DEBUG
                if Testing.argument != nil {
                    Testing.prompt = prompt
                    return
                }
            #endif
            let alert = NSAlert()
            alert.messageText = prompt.title
            alert.informativeText = prompt.message
            for button in prompt.buttons {
                alert.addButton(withTitle: button.title).hasDestructiveAction =
                    button.role == .destructive
            }
            let respond = { (response: NSApplication.ModalResponse) in
                let first = NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                let index = response.rawValue - first
                if prompt.buttons.indices.contains(index) { prompt.buttons[index].action() }
            }
            if let window = windowForSheet {
                alert.beginSheetModal(for: window, completionHandler: respond)
            } else {
                respond(alert.runModal())
            }
        }

        private func report(_ error: any Error) {
            #if DEBUG
                if Testing.argument != nil {
                    Testing.lastError = error.localizedDescription
                    return
                }
            #endif
            presentError(error)
        }

        private func askAboutOlderFile(allowingDiscard: Bool, then: @escaping (Bool) -> Void) {
            guard let session else { return then(false) }
            ask(
                .olderFile(
                    session.gate.origin,
                    upgrade: { Task { then(await self.upgrade()) } },
                    saveCopy: { Task { then(await self.saveToChosenFile()) } },
                    discard: allowingDiscard
                        ? {
                            session.discard()
                            then(true)
                        } : nil,
                    cancel: { then(false) }))
        }

        private func upgrade() async -> Bool {
            guard let session, let fileURL, case .olderRnote(let version) = session.gate.origin
            else { return false }
            do {
                let backup = try Backup.keep(
                    original: fileURL, version: version, fallback: AppDirectories.backups)
                session.gate.unlock()
                guard await write(to: fileURL, .saveOperation) else { return false }
                session.noticeFile = backup
                session.errorMessage =
                    "The original was kept as \(backup.path(percentEncoded: false))."
                return true
            } catch {
                report(error)
                return false
            }
        }

        /// `then` tells whether nothing is left unsaved.
        private func askAboutConflict(then: @escaping (Bool) -> Void = { _ in }) {
            guard let session else { return then(false) }
            session.questionShown()
            ask(
                .conflict(
                    displayName,
                    keepMine: { Task { await self.keepMine(then: then) } },
                    reload: { Task { then(await self.reload()) } },
                    saveCopy: { Task { then(await self.saveToChosenFile()) } },
                    cancel: { then(false) }))
        }

        private func keepMine(then: @escaping (Bool) -> Void) async {
            guard let session, let fileURL else { return then(false) }
            guard session.keepMine(over: await fileData(fileURL)) else {
                // Written again since the question: the answer was not about that.
                return askAboutConflict(then: then)
            }
            // What is replaced goes into the versions first.
            versions.value = nil
            adoptModificationDate()
            updateChangeCount(.changeDone)
            if session.gate.isLocked { return then(false) }
            then(await write(to: fileURL, .saveOperation))
        }

        /// The user's choice to have theirs: ours is dropped only once theirs could be read.
        private func reload() async -> Bool {
            guard let session, let fileURL else { return false }
            let chosen = session.seenRevision()
            guard case .data(let data) = await coordinatedRead(fileURL, presenter: Presenter(value: self)) else {
                return false
            }
            do {
                let loaded = try await LoadedDocument.loadAsync(
                    data: data, isRnote: fileType != DocumentTypes.xopp, allowLarge: true)
                try await keepLateStrokes(since: chosen)
                session.discard()
                install(loaded)
                return true
            } catch {
                report(error)
                return false
            }
        }

        // MARK: Closing

        override func canClose(
            withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?,
            contextInfo: UnsafeMutableRawPointer?
        ) {
            let reply = { (should: Bool) in
                // -(void)document:shouldClose:contextInfo:
                guard let shouldCloseSelector, let object = delegate as? NSObject else { return }
                typealias Callback = @convention(c) (
                    NSObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?
                ) -> Void
                let callback = unsafeBitCast(
                    object.method(for: shouldCloseSelector), to: Callback.self)
                callback(object, shouldCloseSelector, self, should, contextInfo)
            }
            Task { await decideClose(reply) }
        }

        private func decideClose(_ reply: @escaping (Bool) -> Void) async {
            guard let session else { return reply(true) }
            await checkExternalChange()
            await session.settle()
            let done = { (saved: Bool) in
                if saved { self.updateChangeCount(.changeCleared) }
                reply(saved)
            }
            switch session.status.closeStep(hasFile: fileURL != nil) {
            case .close:
                done(true)
            case .writeThenClose:
                await writeOwnFile { saved in done(saved && session.status == .clean) }
            case .askConflict:
                askAboutConflict(then: done)
            case .askDeleted:
                askAboutDeletion(then: done)
            case .askOlderFile:
                askAboutOlderFile(allowingDiscard: true, then: done)
            case .askUntitled:
                ask(
                    .untitled(
                        displayName,
                        save: { Task { done(await self.saveToChosenFile()) } },
                        delete: {
                            session.discard()
                            done(true)
                        },
                        cancel: { done(false) }))
            }
        }

        /// Closing never discards: what was not written stays in the draft.
        override func close() {
            loading?.cancel()
            if let session, session.status != .clean {
                do { try session.flushDraft() } catch {
                    // The only copy of the ink is in memory: the document stays.
                    askAboutUnsecured(error)
                    return
                }
            }
            super.close()
        }

        private var askingUnsecured = false

        /// Neither file nor draft has the ink.
        func askAboutUnsecured(_ error: any Error) {
            guard let session, !askingUnsecured else { return }
            askingUnsecured = true
            if windowControllers.isEmpty { makeWindowControllers() }
            showWindows()
            ask(
                .unsecured(
                    displayName, reason: error.localizedDescription,
                    tryAgain: {
                        self.askingUnsecured = false
                        self.close()
                    },
                    saveCopy: {
                        self.askingUnsecured = false
                        Task { if await self.saveToChosenFile() { self.close() } }
                    },
                    keepOpen: { self.askingUnsecured = false },
                    discard: {
                        self.askingUnsecured = false
                        session.discard()
                        session.holdWrites(true)
                        self.close()
                    }))
        }

        // Not `super`: its copy counts as saved, would close without a question, and AppKit
        // reopens it beside our drafts.
        override func duplicate() throws -> NSDocument {
            guard let session else { throw CocoaError(.fileWriteUnknown) }
            try session.flushDraft()
            let engine = engineBox.value!
            let data = try blocking { try await engine.saveBytes(fileName: "copy.rnote") }.data
            let copy = MnoteDocument()
            let loaded = try LoadedDocument.load(data: data, isRnote: true)
            let copySession = copy.makeSession(engine: loaded.engine, gate: SaveGate(), data: nil)
            copy.fileType = DocumentTypes.rnote
            NSDocumentController.shared.addDocument(copy)
            copy.makeWindowControllers()
            copy.showWindows()
            copySession.markRecovered()
            Task { await copySession.writeDraft(force: true) }
            return copy
        }

        // MARK: Changes by others

        // Not `super`: it closes the document.
        override nonisolated func accommodatePresentedItemDeletion(
            completionHandler: @escaping @Sendable ((any Error)?) -> Void
        ) {
            completionHandler(nil)
            // A writer which replaces the file asks this too. The read waits until it is done and
            // finds either new content or nothing.
            Task { @MainActor in await self.checkExternalChange() }
        }

        private func fileWasDeleted() async {
            guard let session, !session.isDeleted else { return }
            await session.fileDeleted()
            updateChangeCount(.changeDone)
            askAboutDeletion()
        }

        /// `then` tells whether nothing is left unsaved.
        private func askAboutDeletion(then: @escaping (Bool) -> Void = { _ in }) {
            guard let session else { return then(false) }
            session.questionShown()
            ask(
                .deleted(
                    displayName,
                    saveAgain: { Task { await self.keepMine(then: then) } },
                    saveCopy: { Task { then(await self.saveToChosenFile()) } },
                    discard: {
                        session.discard()
                        session.holdWrites(true)
                        then(true)
                        self.close()
                    },
                    cancel: { then(false) }))
        }

        // Not `super`: it reverts the document without asking.
        override nonisolated func presentedItemDidChange() {
            Task { @MainActor in await self.checkExternalChange() }
        }

        // A writer asks for our changes before it replaces or merges the file, or a reader for the
        // current content: keep a draft, then write. Not `super`, which queues behind our own
        // writes while they may be waiting for that very writer.
        override nonisolated func savePresentedItemChanges(
            completionHandler: @escaping @Sendable ((any Error)?) -> Void
        ) {
            Task { @MainActor in
                await self.session?.keepBeforeYielding()
                guard let url = self.fileURL, self.fileType == DocumentTypes.rnote,
                    self.session?.status.mayAutosave == true, InPlaceWrite.allowed(url)
                else { return completionHandler(nil) }
                completionHandler(await self.writeInPlace(url, .autosaveInPlaceOperation))
            }
        }

        /// A reader took the file and is done: nothing was replaced.
        override nonisolated func relinquishPresentedItem(
            toReader reader: @escaping @Sendable ((@Sendable () -> Void)?) -> Void
        ) {
            super.relinquishPresentedItem(toReader: { reacquire in
                reader {
                    reacquire?()
                    Task { @MainActor in
                        guard let url = self.fileURL else { return }
                        await self.writing?.value
                        await self.session?.readerFinished(disk: await fileData(url))
                    }
                }
            })
        }

        /// Looks at the file; asks if both sides changed. One look at a time.
        func checkExternalChange() async {
            let previous = checking
            let task = Task {
                await previous?.value
                await lookAtFile()
            }
            checking = task
            await task.value
        }

        private func lookAtFile() async {
            guard let fileURL, let session, loading == nil || unread.value == nil else { return }
            let wasConflict = session.conflict
            var read = FileRead.unreadable
            var base: String?
            // Not while a write of our own is replacing the file.
            var writesBefore: Int
            repeat {
                await writing?.value
                writesBefore = writes
                base = session.writeGuard.base
                read = await coordinatedRead(fileURL, presenter: Presenter(value: self))
            } while writesBefore != writes
            guard case .data(let data) = read else {
                if case .missing = read { await fileWasDeleted() }
                return
            }
            let step = await session.fileChanged(disk: data, base: base)
            switch step {
            case .ignore:
                let hash = await Task.detached { contentHash(data) }.value
                if session.writeGuard.base == hash { adoptModificationDate() }
            case .reload:
                await reloadUnchanged(data)
            case .conflict:
                if !wasConflict { askAboutConflict() }
            }
        }

        /// The file changed and we have nothing of our own, unless something is drawn meanwhile.
        private func reloadUnchanged(_ data: Data) async {
            guard let session else { return }
            let revision = session.contentRevision
            do {
                let loaded = try await LoadedDocument.loadAsync(
                    data: data, isRnote: fileType != DocumentTypes.xopp, allowLarge: true)
                await session.settle()
                if session.contentRevision == revision, !session.isDirty {
                    install(loaded)
                } else if await session.fileChanged(disk: data) == .conflict {
                    askAboutConflict()
                }
            } catch {
                // Keep what is in memory; the file cannot be saved over without asking.
                report(error)
            }
        }

        private func modificationDate(of url: URL) -> Date? {
            var url = url
            url.removeAllCachedResourceValues()
            return try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
        }

        /// Else AppKit asks on its own at the next save.
        private func adoptModificationDate() {
            guard let fileURL else { return }
            fileModificationDate = modificationDate(of: fileURL)
        }
    }
#endif
