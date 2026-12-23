#if os(macOS)
    import AppKit
    import MnoteCore
    import MnoteEngine
    import Synchronization

    /// The AppKit side of one document. Content, undo and drafts live in `session`.
    @objc(MnoteDocument)
    final class MnoteDocument: NSDocument {
        private(set) var session: DocumentSession?

        // Read by the nonisolated read and write callbacks.
        nonisolated private let engineBox = Box<EngineDocument?>(nil)
        /// What was last read from or written to the file.
        nonisolated private let written = Box<SaveResult?>(nil)
        nonisolated private let diskData = Box<Data?>(nil)
        /// The file must not be written now: older format, or an unresolved conflict.
        nonisolated private let protected = Box(false)

        private var hasConflict = false

        override nonisolated class var autosavesInPlace: Bool { true }
        // Unsaved documents are kept by `DraftStore`, not by AppKit's own autosave.
        override nonisolated class var autosavesDrafts: Bool { false }

        // MARK: Session

        /// The session of a new document, with the user's defaults.
        private func ensureSession() throws -> DocumentSession {
            if let session { return session }
            let engine = try EngineDocument(configJSON: DefaultsStore.shared.newDocumentConfigJSON)
            return makeSession(engine: engine, gate: SaveGate(), data: nil)
        }

        private func makeSession(
            engine: EngineDocument, gate: SaveGate, data: Data?, draftID: UUID = UUID()
        ) -> DocumentSession {
            let session = DocumentSession(
                engine: engine, name: displayName, fileURL: fileURL, gate: gate, draftID: draftID,
                savedData: data)
            self.session = session
            engineBox.value = engine
            hasUndoManager = false
            session.onContentChange = { [weak self] in self?.contentChanged() }
            updateProtection()
            return session
        }

        private func contentChanged() {
            engineBox.value = session?.engine as? EngineDocument
            updateChangeCount(.changeDone)
        }

        private var isProtected: Bool { (session?.gate.isLocked ?? false) || hasConflict }

        private func updateProtection() {
            protected.value = isProtected
        }

        override nonisolated var fileURL: URL? {
            get { super.fileURL }
            set {
                super.fileURL = newValue
                Task { @MainActor in
                    self.session?.fileURL = self.fileURL
                    self.session?.name = self.displayName
                }
            }
        }

        override func makeWindowControllers() {
            do {
                addWindowController(EditorWindowController(session: try ensureSession()))
            } catch {
                presentError(error)
            }
        }

        // MARK: Reading

        override nonisolated class func canConcurrentlyReadDocuments(ofType typeName: String)
            -> Bool
        {
            false
        }

        override nonisolated func read(from data: Data, ofType typeName: String) throws {
            let loaded = try LoadedDocument.load(data: data, isRnote: typeName != DocumentTypes.xopp)
            diskData.value = data
            // Not concurrent (see above), so this is the main thread.
            MainActor.assumeIsolated { adopt(loaded) }
        }

        private func adopt(_ loaded: LoadedDocument) {
            engineBox.value = loaded.engine
            if let session {
                // Revert.
                hasConflict = false
                session.discard()
                session.replace(engine: loaded.engine, savedData: loaded.data, gate: loaded.gate)
                updateProtection()
            } else {
                _ = makeSession(engine: loaded.engine, gate: loaded.gate, data: loaded.data)
            }
        }

        /// Take over the content of a draft, as unsaved changes.
        func recover(_ draft: Draft) throws {
            let loaded = try LoadedDocument.load(data: draft.data, isRnote: true)
            session?.discard()
            session = nil
            let session = makeSession(
                engine: loaded.engine, gate: draft.info.gate, data: diskData.value,
                draftID: draft.id)
            for controller in windowControllers {
                removeWindowController(controller)
                controller.close()
            }
            session.markRecovered()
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
            guard !protected.value || url.standardizedFileURL != fileURL?.standardizedFileURL else {
                throw CocoaError(.userCancelled)
            }
            try super.writeSafely(to: url, ofType: typeName, for: saveOperation)
        }

        /// Runs in the background: only here the document is encoded and written.
        override nonisolated func write(to url: URL, ofType typeName: String) throws {
            guard let engine = engineBox.value else { throw CocoaError(.fileWriteUnknown) }
            let name = url.lastPathComponent
            unblockUserInteraction()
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
            super.save(to: url, ofType: typeName, for: saveOperation) { [weak self] error in
                MainActor.assumeIsolated {
                    if error == nil, saveOperation != .saveToOperation,
                        saveOperation != .autosaveElsewhereOperation
                    {
                        self?.didSave(toNewFile: isNewFile)
                    }
                    completionHandler(error)
                }
            }
        }

        private func didSave(toNewFile: Bool) {
            guard let session, let result = written.value else { return }
            diskData.value = result.data
            // The content now lives in a file of the current format.
            if toNewFile {
                session.gate = SaveGate()
                hasConflict = false
                updateProtection()
            }
            session.saved(result.data, revision: result.contentRevision)
            session.refresh()
            // Drawn while the save ran.
            if session.isDirty { updateChangeCount(.changeDone) }
        }

        // MARK: Older files

        // Untitled documents are kept by `DraftStore` only: an AppKit autosave of them would be
        // reopened after a crash beside the recovered draft.
        override var hasUnautosavedChanges: Bool {
            isProtected || fileURL == nil ? false : super.hasUnautosavedChanges
        }

        override func autosave(
            withImplicitCancellability implicitlyCancellable: Bool,
            completionHandler: @escaping ((any Error)?) -> Void
        ) {
            checkExternalChange()
            guard isProtected || fileURL == nil else {
                super.autosave(
                    withImplicitCancellability: implicitlyCancellable,
                    completionHandler: completionHandler)
                return
            }
            // Only the draft, until the user chose.
            Task {
                await session?.writeDraft()
                completionHandler(nil)
            }
        }

        override func save(_ sender: Any?) {
            // Another application may have written the file without telling anyone.
            checkExternalChange()
            guard !hasConflict else { return }
            guard let session, session.gate.isLocked else { return super.save(sender) }
            session.refresh()
            // Nothing changed: the file stays as it is.
            guard session.isDirty else { return }
            askForOlderFile(then: { _ in })
        }

        override func duplicate() throws -> NSDocument {
            guard isProtected, let session else { return try super.duplicate() }
            // AppKit would autosave into the file first.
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
            return copy
        }

        override func canClose(
            withDelegate delegate: Any, shouldClose shouldCloseSelector: Selector?,
            contextInfo: UnsafeMutableRawPointer?
        ) {
            session?.refresh()
            guard let session, session.gate.isLocked, session.isDirty else {
                super.canClose(
                    withDelegate: delegate, shouldClose: shouldCloseSelector,
                    contextInfo: contextInfo)
                return
            }
            askForOlderFile(allowingDiscard: true) { [weak self] proceed in
                guard let self else { return }
                if proceed {
                    updateChangeCount(.changeCleared)
                    superCanClose(delegate, shouldCloseSelector, contextInfo)
                } else if let shouldCloseSelector, let object = delegate as? NSObject {
                    // -(void)document:shouldClose:contextInfo: with NO.
                    typealias Callback = @convention(c) (
                        NSObject, Selector, NSDocument, Bool, UnsafeMutableRawPointer?
                    ) -> Void
                    let callback = unsafeBitCast(
                        object.method(for: shouldCloseSelector), to: Callback.self)
                    callback(object, shouldCloseSelector, self, false, contextInfo)
                }
            }
        }

        private func superCanClose(
            _ delegate: Any, _ shouldCloseSelector: Selector?, _ contextInfo: UnsafeMutableRawPointer?
        ) {
            super.canClose(
                withDelegate: delegate, shouldClose: shouldCloseSelector, contextInfo: contextInfo)
        }

        private func askForOlderFile(
            allowingDiscard: Bool = false, then: @escaping (Bool) -> Void
        ) {
            guard let session, let window = windowForSheet else { return then(false) }
            let options = SaveChoice.options(for: session.gate.origin)
            let alert = NSAlert()
            switch session.gate.origin {
            case .olderRnote(let version):
                alert.messageText = "This document was made with rnote \(version)"
                alert.informativeText =
                    "Saving in the current format means rnote \(version) may show it wrongly. "
                    + "A backup of the original is kept."
            default:
                alert.messageText = "Save this document as a new .rnote file"
                alert.informativeText = "The original file is not changed."
            }
            var actions: [() -> Void] = []
            for option in options {
                switch option {
                case .upgradeKeepingBackup:
                    alert.addButton(withTitle: "Save as 0.15")
                    actions.append { [weak self] in
                        self?.resolve(.upgradeKeepingBackup, then: then)
                    }
                case .saveCopy:
                    alert.addButton(withTitle: "Save a Copy…")
                    actions.append { [weak self] in self?.resolve(.saveCopy, then: then) }
                // M3: the 0.14 export makes this an option.
                case .keepOlderFormat: break
                }
            }
            alert.addButton(withTitle: "Cancel")
            actions.append { then(false) }
            if allowingDiscard {
                alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
                actions.append { [weak self] in
                    self?.session?.discard()
                    then(true)
                }
            }
            alert.beginSheetModal(for: window) { response in
                let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
                actions[index]()
            }
        }

        /// Carry out the choice. `copyURL` skips the save panel (scripted tests).
        func resolve(_ choice: SaveChoice, copyURL: URL? = nil, then: @escaping (Bool) -> Void) {
            guard let session else { return then(false) }
            switch choice {
            case .keepOlderFormat:
                then(false)
            case .saveCopy:
                if let copyURL {
                    save(to: copyURL, ofType: DocumentTypes.rnote, for: .saveAsOperation) { error in
                        if let error { self.presentError(error) }
                        then(error == nil)
                    }
                } else {
                    runModalSavePanel(for: .saveAsOperation, delegate: nil, didSave: nil, contextInfo: nil)
                    then(false)
                }
            case .upgradeKeepingBackup:
                guard let fileURL, case .olderRnote(let version) = session.gate.origin else {
                    return then(false)
                }
                do {
                    let backup = try Backup.keep(
                        original: fileURL, version: version, fallback: AppDirectories.backups)
                    session.gate.unlock()
                    updateProtection()
                    save(to: fileURL, ofType: DocumentTypes.rnote, for: .saveOperation) { error in
                        if let error {
                            self.presentError(error)
                        } else {
                            self.session?.errorMessage =
                                "The original was kept as \(backup.path(percentEncoded: false))."
                        }
                        then(error == nil)
                    }
                } catch {
                    presentError(error)
                    then(false)
                }
            }
        }

        override nonisolated func writableTypes(for saveOperation: NSDocument.SaveOperationType) -> [String] {
            [DocumentTypes.rnote]
        }

        override func close() {
            // Closing with unsaved content only happens after "Don't Save" or "Delete".
            if let session, session.isDirty { session.discard() }
            super.close()
        }

        // MARK: Changes by others

        override nonisolated func presentedItemDidChange() {
            super.presentedItemDidChange()
            Task { @MainActor in self.checkExternalChange() }
        }

        func checkExternalChange() {
            guard let fileURL, let session, !hasConflict,
                let data = try? Data(contentsOf: fileURL), let known = diskData.value,
                data != known, data != written.value?.data
            else { return }
            session.refresh()
            if !session.isDirty {
                reload(data)
                return
            }
            hasConflict = true
            updateProtection()
            #if DEBUG
                if Testing.argument != nil { return }
            #endif
            guard let window = windowForSheet else { return }
            let alert = NSAlert()
            alert.messageText = "“\(displayName ?? "")” was changed by another application"
            alert.informativeText = "You also have unsaved changes."
            alert.addButton(withTitle: "Keep Mine")
            alert.addButton(withTitle: "Reload")
            alert.addButton(withTitle: "Save a Copy…")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard let self else { return }
                diskData.value = data
                switch response {
                case .alertFirstButtonReturn:
                    hasConflict = false
                    // Else AppKit asks again at the next save.
                    fileModificationDate = modificationDate(of: fileURL)
                    updateProtection()
                    updateChangeCount(.changeDone)
                case .alertSecondButtonReturn:
                    reload(data)
                default:
                    // The conflict stays until the copy is saved, so nothing overwrites theirs.
                    runModalSavePanel(
                        for: .saveAsOperation, delegate: nil, didSave: nil, contextInfo: nil)
                }
            }
        }

        private func reload(_ data: Data) {
            guard let fileURL else { return }
            do {
                try revert(toContentsOf: fileURL, ofType: fileType ?? DocumentTypes.rnote)
            } catch {
                // Keep what is in memory, and tell why the file cannot be read.
                diskData.value = data
                presentError(error)
            }
        }

        private func modificationDate(of url: URL) -> Date? {
            try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
    }
#endif
