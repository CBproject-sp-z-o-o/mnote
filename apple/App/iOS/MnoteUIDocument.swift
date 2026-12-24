#if os(iOS)
    import MnoteCore
    import MnoteEngine
    import UIKit
    import UniformTypeIdentifiers

    /// The UIKit side of one document. Content, undo and drafts live in `session`, what may be
    /// written is decided by `session.status`.
    /// What the background callbacks touch is in `Box`es, the rest is on the main actor.
    final class MnoteUIDocument: UIDocument {
        @MainActor private(set) var session: DocumentSession?

        nonisolated private let loaded = Box<LoadedDocument?>(nil)
        nonisolated private let guardBox = Box<WriteGuard?>(nil)
        nonisolated private let refused = Box(false)
        nonisolated private let vanished = Box(false)
        /// Why the file could not be read.
        nonisolated let readFailure = Box<String?>(nil)
        /// The memory the file needs, if the user has to agree first.
        nonisolated let memoryNeeded = Box<String?>(nil)
        nonisolated let allowLarge = Box(false)
        @MainActor private var checking: Task<Void, Never>?
        /// Asked to show the conflict choice.
        @MainActor var onConflict: (() -> Void)?
        @MainActor var onDeleted: (() -> Void)?
        /// Neither the file nor a draft could take the ink, so the document stays open.
        @MainActor var onUnsecured: ((any Error) -> Void)?
        /// The content as it was opened, for Revert.
        @MainActor private var opened: Data?

        override var savingFileType: String? { DocumentTypes.rnote }

        // MARK: Reading

        /// Runs in the background.
        override nonisolated func read(from url: URL) throws {
            var coordinationError: NSError?
            var result: Result<Data, any Error> = .failure(CocoaError(.fileReadUnknown))
            NSFileCoordinator(filePresenter: self).coordinate(
                readingItemAt: url, options: .withoutChanges, error: &coordinationError
            ) { url in result = Result { try Data(contentsOf: url) } }
            if let coordinationError { throw coordinationError }
            let data = try result.get()
            let isRnote = url.pathExtension.lowercased() != "xopp"
            let large = allowLarge.value
            do {
                loaded.value = try blocking {
                    try await LoadedDocument.loadAsync(
                        data: data, isRnote: isRnote, allowLarge: large)
                }
            } catch {
                memoryNeeded.value = LoadedDocument.memoryNeeded(error)
                readFailure.value = [
                    error.localizedDescription, (error as NSError).localizedRecoverySuggestion,
                ].compactMap { $0 }.joined(separator: " ")
                throw error
            }
        }

        /// After `open` succeeded.
        @MainActor @discardableResult func makeSession(draftID: UUID = UUID()) throws -> DocumentSession {
            if let session { return session }
            guard let loaded = loaded.value else { throw CocoaError(.fileReadCorruptFile) }
            return adopt(loaded, draftID: draftID)
        }

        @MainActor private func adopt(_ content: LoadedDocument, draftID: UUID) -> DocumentSession {
            session?.end()
            opened = opened ?? content.data
            let session = DocumentSession(
                engine: content.engine, name: localizedName, fileURL: fileURL, gate: content.gate,
                draftID: draftID, savedData: content.data)
            self.session = session
            guardBox.value = session.writeGuard
            session.onContentChange = { [weak self] in self?.updateChangeCount(.done) }
            return session
        }

        /// Take over the content of a draft, as unsaved changes. Never over other unsaved content.
        @MainActor func recover(_ draft: Draft) async throws {
            let content = try await LoadedDocument.loadAsync(
                data: draft.data, isRnote: true, allowLarge: allowLarge.value)
            let disk = await fileData(fileURL)
            if let session, !session.status.isUnchanged { throw CocoaError(.featureUnsupported) }
            adopt(
                LoadedDocument(
                    engine: content.engine, gate: draft.info.gate, data: disk ?? draft.data),
                draftID: draft.id
            ).adopted(draft)
        }

        // MARK: Writing

        override func contents(forType typeName: String) throws -> Any {
            // UIKit asks on the main thread. Encoded later, on the writing queue.
            nonisolated(unsafe) let document = self
            let engine = MainActor.assumeIsolated { document.session?.engine as? EngineDocument }
            guard let engine else { throw CocoaError(.fileWriteUnknown) }
            return PendingSave(engine: engine, name: fileURL.lastPathComponent)
        }

        /// Runs in the background.
        override nonisolated func writeContents(
            _ contents: Any, to url: URL, for saveOperation: UIDocument.SaveOperation,
            originalContentsURL: URL?
        ) throws {
            guard let pending = contents as? PendingSave else { throw CocoaError(.userCancelled) }
            let engine = pending.engine
            let name = pending.name
            let result = try blocking { try await engine.saveBytes(fileName: name) }
            try AtomicFile.writeSynced(result.data, to: url)
            pending.result.value = result
        }

        // The last step before the file is replaced, and the only way to know what reached it.
        override nonisolated func writeContents(
            _ contents: Any, andAttributes additionalFileAttributes: [AnyHashable: Any]? = nil,
            safelyTo url: URL, for saveOperation: UIDocument.SaveOperation
        ) throws {
            let isOwnFile = url.standardizedFileURL == fileURL.standardizedFileURL
            // Another file is UIKit's to create; our own is only replaced if it is as we know it.
            guard isOwnFile, let writeGuard = guardBox.value else {
                return try super.writeContents(
                    contents, andAttributes: additionalFileAttributes, safelyTo: url,
                    for: saveOperation)
            }
            guard let pending = contents as? PendingSave else { throw CocoaError(.userCancelled) }
            let engine = pending.engine
            let name = pending.name
            let result = try blocking { try await engine.saveBytes(fileName: name) }
            nonisolated(unsafe) let document = self
            switch try replaceDocument(
                at: url, with: result.data, guardedBy: writeGuard,
                kept: { copy in Task { @MainActor in document.session?.noteKeptCopy(copy) } })
            {
            case .replaced: break
            case .deleted:
                vanished.value = true
                refused.value = true
                throw CocoaError(.userCancelled)
            case .changedByOthers, .unreadable, .keptAside:
                refused.value = true
                throw CocoaError(.userCancelled)
            }
            Task { @MainActor in
                document.session?.saved(
                    result.data, revision: result.contentRevision, from: engine)
            }
        }

        override func save(
            to url: URL, for saveOperation: UIDocument.SaveOperation,
            completionHandler: (@Sendable (Bool) -> Void)? = nil
        ) {
            // UIKit calls this on the main thread.
            nonisolated(unsafe) let document = self
            Task { @MainActor in
                var saveOperation = saveOperation
                // Save Again after the file was deleted: the user said so, nothing to look at.
                if url == document.fileURL, !FileManager.default.fileExists(atPath: url.path),
                    document.session?.writeGuard.base == nil
                {
                    saveOperation = .forCreating
                }
                if saveOperation == .forOverwriting {
                    await document.checkExternalChange()
                    if document.session?.writeGuard.blocked == true {
                        // Only the draft, until the user chose.
                        await document.session?.writeDraft()
                        completionHandler?(true)
                        return
                    }
                }
                document.superSave(url, saveOperation, completionHandler)
            }
        }

        @MainActor private func superSave(
            _ url: URL, _ saveOperation: UIDocument.SaveOperation,
            _ completionHandler: (@Sendable (Bool) -> Void)?
        ) {
            super.save(to: url, for: saveOperation, completionHandler: completionHandler)
        }

        /// Closing does not save a protected file, so the draft must be on disk first: the system's
        /// back button closes without asking the app.
        override func close(completionHandler: (@Sendable (Bool) -> Void)? = nil) {
            nonisolated(unsafe) let document = self
            Task { @MainActor in
                // The only copy of ink never leaves memory without a choice.
                guard await document.mayClose() else {
                    completionHandler?(false)
                    return
                }
                document.superClose(completionHandler)
            }
        }

        @MainActor private func mayClose() async -> Bool {
            guard let session else { return true }
            if session.status == .deleted {
                onDeleted?()
                return false
            }
            do {
                try await session.keepForQuit()
                return true
            } catch {
                // No draft; the file may still take it.
                if session.status.mayAutosave,
                    await save(to: fileURL, for: .forOverwriting), !session.isDirty
                {
                    return true
                }
                onUnsecured?(error)
                return false
            }
        }

        @MainActor private func superClose(_ completionHandler: (@Sendable (Bool) -> Void)?) {
            super.close(completionHandler: completionHandler)
        }

        override var hasUnsavedChanges: Bool {
            guardBox.value?.blocked == true ? false : super.hasUnsavedChanges
        }

        // MARK: Older files

        /// Rewrite an older file in the current format, keeping the original.
        @MainActor func upgrade() async throws {
            guard let session, case .olderRnote(let version) = session.gate.origin else { return }
            let backup = try Backup.keep(
                original: fileURL, version: version, fallback: AppDirectories.backups)
            session.gate.unlock()
            updateChangeCount(.done)
            guard await save(to: fileURL, for: .forOverwriting) else {
                throw CocoaError(.fileWriteUnknown)
            }
            session.noticeFile = backup
            let folder = backup.deletingLastPathComponent() == fileURL.deletingLastPathComponent()
                ? "beside it" : "in Files, On My device, mnote, Backups"
            session.errorMessage =
                "The original was kept \(folder) as \(backup.lastPathComponent)."
        }

        /// The content into a new file; this one stays as it is.
        @MainActor func writeCopy(to url: URL) async throws {
            guard let engine = session?.engine as? EngineDocument else {
                throw CocoaError(.fileWriteUnknown)
            }
            await session?.settle()
            let result = try await engine.saveBytes(fileName: url.lastPathComponent)
            try AtomicFile.write(result.data, to: url)
        }

        // MARK: Changes by others

        // Not `super`: it reverts the document without asking.
        override nonisolated func presentedItemDidChange() {
            nonisolated(unsafe) let document = self
            Task { @MainActor in await document.checkExternalChange() }
        }

        override nonisolated func accommodatePresentedItemDeletion(
            completionHandler: @escaping @Sendable ((any Error)?) -> Void
        ) {
            nonisolated(unsafe) let document = self
            completionHandler(nil)
            // A writer which replaces the file asks this too. The read waits until it is done and
            // finds either new content or nothing.
            Task { @MainActor in await document.checkExternalChange() }
        }

        @MainActor private func fileWasDeleted() async {
            guard let session, !session.isDeleted else { return }
            await session.fileDeleted()
            onDeleted?()
        }

        /// A reader took the file and is done: nothing was replaced.
        override nonisolated func relinquishPresentedItem(
            toReader reader: @escaping @Sendable ((@Sendable () -> Void)?) -> Void
        ) {
            nonisolated(unsafe) let document = self
            super.relinquishPresentedItem(toReader: { reacquire in
                reader {
                    reacquire?()
                    Task { @MainActor in
                        await document.session?.readerFinished(
                            disk: await fileData(document.fileURL))
                    }
                }
            })
        }

        // A writer asks for our changes before it replaces or merges the file: keep them first.
        override nonisolated func savePresentedItemChanges(
            completionHandler: @escaping @Sendable ((any Error)?) -> Void
        ) {
            nonisolated(unsafe) let document = self
            Task { @MainActor in
                await document.session?.keepBeforeYielding()
                document.superSavePresentedItemChanges(completionHandler)
            }
        }

        @MainActor private func superSavePresentedItemChanges(
            _ completionHandler: @escaping @Sendable ((any Error)?) -> Void
        ) {
            super.savePresentedItemChanges(completionHandler: completionHandler)
        }

        override nonisolated func presentedItemDidMove(to newURL: URL) {
            super.presentedItemDidMove(to: newURL)
            nonisolated(unsafe) let document = self
            Task { @MainActor in
                document.session?.fileURL = newURL
                document.session?.name = document.localizedName
            }
        }

        /// Looks at the file; asks if both sides changed. One look at a time.
        @MainActor func checkExternalChange() async {
            let previous = checking
            let task = Task {
                await previous?.value
                await lookAtFile()
            }
            checking = task
            await task.value
        }

        @MainActor private func lookAtFile() async {
            guard let session else { return }
            let data: Data
            switch await coordinatedRead(fileURL, presenter: Presenter(value: self)) {
            case .data(let read): data = read
            case .missing: return await fileWasDeleted()
            case .unreadable: return
            }
            let wasConflict = session.conflict
            switch await session.fileChanged(disk: data) {
            case .ignore: break
            case .reload:
                let revision = session.contentRevision
                do {
                    let content = try await read(data)
                    await session.settle()
                    if session.contentRevision == revision, !session.isDirty {
                        install(content)
                    } else if await session.fileChanged(disk: data) == .conflict {
                        onConflict?()
                    }
                } catch {
                    session.errorMessage = "The changed file could not be read. Yours is kept."
                }
            case .conflict:
                if !wasConflict { onConflict?() }
            }
        }

        @MainActor private func read(_ data: Data) async throws -> LoadedDocument {
            try await LoadedDocument.loadAsync(
                data: data, isRnote: fileURL.pathExtension.lowercased() != "xopp",
                allowLarge: true)
        }

        @MainActor private func install(_ content: LoadedDocument) {
            session?.replace(engine: content.engine, savedData: content.data, gate: content.gate)
            fileModificationDate = modificationDate
        }

        @MainActor private var modificationDate: Date? {
            try? fileURL.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
        }

        /// The user's choice to have the file's version: ours is dropped only once it is read.
        @MainActor func reload() async throws {
            guard let session else { return }
            let chosen = session.seenRevision()
            guard case .data(let data) = await coordinatedRead(fileURL, presenter: Presenter(value: self)) else {
                throw CocoaError(.fileReadUnknown)
            }
            let content = try await read(data)
            try await keepLateStrokes(since: chosen)
            session.discard()
            install(content)
        }

        /// Reload and Revert drop what the user saw when choosing, not what they drew since.
        @MainActor private func keepLateStrokes(since revision: UInt64) async throws {
            guard let session, try await session.keepAside(since: revision) else { return }
            session.errorMessage =
                "What you drew while the file was loading is kept and offered the next time."
        }

        /// Back to the content the document had when it was opened.
        @MainActor func revert() async throws {
            guard let session, let opened, session.status == .clean || session.status == .dirty
            else { return }
            let chosen = session.seenRevision()
            let content = try await read(opened)
            guard case .data(let disk) = await coordinatedRead(fileURL, presenter: Presenter(value: self)) else {
                throw CocoaError(.fileReadUnknown)
            }
            // Written by someone else and not noticed yet: asked about, not taken over.
            guard await session.mayRevert(disk: disk) else {
                onConflict?()
                return
            }
            try await keepLateStrokes(since: chosen)
            session.discard()
            session.replace(engine: content.engine, savedData: disk, gate: session.gate)
            if disk != opened {
                session.markRecovered()
                updateChangeCount(.done)
                _ = await save(to: fileURL, for: .forOverwriting)
            }
        }

        @MainActor func keepMine() async {
            guard let session else { return }
            guard session.keepMine(over: await fileData(fileURL)) else {
                // Written again since the question: the answer was not about that.
                onConflict?()
                return
            }
            fileModificationDate = modificationDate
            updateChangeCount(.done)
            _ = await save(to: fileURL, for: .forOverwriting)
        }

        override func handleError(_ error: any Error, userInteractionPermitted: Bool) {
            if vanished.value {
                vanished.value = false
                refused.value = false
                finishedHandlingError(error, recovered: false)
                nonisolated(unsafe) let document = self
                Task { @MainActor in await document.fileWasDeleted() }
                return
            }
            if refused.value {
                // Someone else's content is in the file.
                refused.value = false
                finishedHandlingError(error, recovered: false)
                nonisolated(unsafe) let document = self
                Task { @MainActor in
                    guard let session = document.session, !session.conflict, !session.isDeleted,
                        !session.gate.isLocked
                    else { return }
                    await session.writeWasRefused(disk: await fileData(document.fileURL))
                    document.onConflict?()
                }
                return
            }
            let message = error.localizedDescription
            nonisolated(unsafe) let document = self
            Task { @MainActor in document.session?.errorMessage = message }
            super.handleError(error, userInteractionPermitted: userInteractionPermitted)
        }
    }

    private nonisolated final class PendingSave: Sendable {
        let engine: EngineDocument
        let name: String
        let result = Box<SaveResult?>(nil)

        init(engine: EngineDocument, name: String) {
            self.engine = engine
            self.name = name
        }
    }
#endif
