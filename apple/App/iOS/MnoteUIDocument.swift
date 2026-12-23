#if os(iOS)
    import MnoteCore
    import MnoteEngine
    import UIKit
    import UniformTypeIdentifiers

    /// The UIKit side of one document. Content, undo and drafts live in `session`.
    final class MnoteUIDocument: UIDocument {
        private(set) var session: DocumentSession?

        nonisolated private let loaded = Box<LoadedDocument?>(nil)
        nonisolated private let diskData = Box<Data?>(nil)
        nonisolated private let protected = Box(false)
        private(set) var hasConflict = false {
            didSet { updateProtection() }
        }
        /// Asked to show the conflict choice.
        var onConflict: ((Data) -> Void)?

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
            loaded.value = try LoadedDocument.load(
                data: data, isRnote: url.pathExtension.lowercased() != "xopp")
            diskData.value = data
        }

        /// After `open` or `revert` succeeded.
        func makeSession(draftID: UUID = UUID()) throws -> DocumentSession {
            guard let loaded = loaded.value else { throw CocoaError(.fileReadCorruptFile) }
            if let session {
                if session.engine !== loaded.engine {
                    session.discard()
                    session.replace(engine: loaded.engine, savedData: loaded.data, gate: loaded.gate)
                }
                return session
            }
            let session = DocumentSession(
                engine: loaded.engine, name: localizedName, fileURL: fileURL, gate: loaded.gate,
                draftID: draftID, savedData: loaded.data)
            self.session = session
            session.onContentChange = { [weak self] in self?.updateChangeCount(.done) }
            updateProtection()
            return session
        }

        /// Take over the content of a draft, as unsaved changes.
        func recover(_ draft: Draft) throws {
            let content = try LoadedDocument.load(data: draft.data, isRnote: true)
            session?.discard()
            session = nil
            loaded.value = LoadedDocument(
                engine: content.engine, gate: draft.info.gate, data: diskData.value ?? draft.data)
            try makeSession(draftID: draft.id).markRecovered()
        }

        private var isProtected: Bool { (session?.gate.isLocked ?? false) || hasConflict }

        private func updateProtection() {
            protected.value = isProtected
        }

        // MARK: Writing

        override func contents(forType typeName: String) throws -> Any {
            guard let engine = session?.engine as? EngineDocument else {
                throw CocoaError(.fileWriteUnknown)
            }
            // Encoded later, on the writing queue.
            return PendingSave(engine: engine, name: fileURL.lastPathComponent)
        }

        /// Runs in the background.
        override nonisolated func writeContents(
            _ contents: Any, to url: URL, for saveOperation: UIDocument.SaveOperation,
            originalContentsURL: URL?
        ) throws {
            guard !protected.value, let pending = contents as? PendingSave else {
                throw CocoaError(.userCancelled)
            }
            let engine = pending.engine
            let name = pending.name
            let result = try blocking { try await engine.saveBytes(fileName: name) }
            try AtomicFile.writeSynced(result.data, to: url)
            pending.result.value = result
        }

        override func save(
            to url: URL, for saveOperation: UIDocument.SaveOperation,
            completionHandler: ((Bool) -> Void)? = nil
        ) {
            if saveOperation == .forOverwriting { checkExternalChange() }
            guard !isProtected else {
                Task {
                    await session?.writeDraft()
                    completionHandler?(true)
                }
                return
            }
            super.save(to: url, for: saveOperation, completionHandler: completionHandler)
        }

        // The data passed to `writeContents` is the only way to know what reached the disk.
        override nonisolated func writeContents(
            _ contents: Any, andAttributes additionalFileAttributes: [AnyHashable: Any]? = nil,
            safelyTo url: URL, for saveOperation: UIDocument.SaveOperation
        ) throws {
            try super.writeContents(
                contents, andAttributes: additionalFileAttributes, safelyTo: url,
                for: saveOperation)
            guard let result = (contents as? PendingSave)?.result.value else { return }
            diskData.value = result.data
            Task { @MainActor in
                self.session?.saved(result.data, revision: result.contentRevision)
            }
        }

        override var hasUnsavedChanges: Bool {
            isProtected ? false : super.hasUnsavedChanges
        }

        // MARK: Older files

        /// Carry out the choice. `copyURL` is where "Save a Copy" goes.
        func resolve(_ choice: SaveChoice, copyURL: URL? = nil) async throws {
            guard let session, let engine = session.engine as? EngineDocument else { return }
            switch choice {
            case .keepOlderFormat:
                throw CocoaError(.featureUnsupported)
            case .saveCopy:
                guard let copyURL else { throw CocoaError(.fileNoSuchFile) }
                let result = try await engine.saveBytes(fileName: copyURL.lastPathComponent)
                try AtomicFile.write(result.data, to: copyURL)
                session.saved(result.data, revision: result.contentRevision)
            case .upgradeKeepingBackup:
                guard case .olderRnote(let version) = session.gate.origin else { return }
                let backup = try Backup.keep(
                    original: fileURL, version: version, fallback: AppDirectories.backups)
                session.gate.unlock()
                updateProtection()
                updateChangeCount(.done)
                guard await save(to: fileURL, for: .forOverwriting) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                session.errorMessage = "The original was kept as \(backup.lastPathComponent)."
            }
        }

        // MARK: Changes by others

        override nonisolated func presentedItemDidChange() {
            Task { @MainActor in self.checkExternalChange() }
        }

        func checkExternalChange() {
            guard let session, !hasConflict, let data = try? Data(contentsOf: fileURL),
                let known = diskData.value, data != known
            else { return }
            session.refresh()
            if !session.isDirty {
                Task { await reload() }
            } else {
                diskData.value = data
                hasConflict = true
                onConflict?(data)
            }
        }

        func reload() async {
            hasConflict = false
            guard await revert(toContentsOf: fileURL) else {
                session?.errorMessage = "The changed file could not be read. Yours is kept."
                return
            }
            _ = try? makeSession()
            updateProtection()
        }

        func keepMine() {
            fileModificationDate =
                try? fileURL.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            hasConflict = false
            updateChangeCount(.done)
        }

        /// The conflict is over because the content went into a file of its own.
        func keptAsCopy() async {
            await reload()
        }

        override func handleError(_ error: any Error, userInteractionPermitted: Bool) {
            session?.errorMessage = error.localizedDescription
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
