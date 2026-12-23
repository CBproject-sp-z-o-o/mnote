#if os(macOS) && DEBUG
    import AppKit
    import MnoteCore

    final class MacScriptHost: ScriptHost {
        private var document: MnoteDocument?

        private var current: MnoteDocument? {
            document ?? NSDocumentController.shared.documents.last as? MnoteDocument
        }

        var currentSession: DocumentSession? { current?.session }

        private func need() throws -> MnoteDocument {
            guard let current else { throw CocoaError(.featureUnsupported) }
            return current
        }

        func scriptNew() async throws {
            NSDocumentController.shared.newDocument(nil)
            document = NSDocumentController.shared.documents.last as? MnoteDocument
        }

        func scriptOpen(_ url: URL) async throws {
            let (opened, _) = try await NSDocumentController.shared.openDocument(
                withContentsOf: url, display: true)
            document = opened as? MnoteDocument
        }

        private func save(to url: URL, _ operation: NSDocument.SaveOperationType) async throws {
            try await need().save(to: url, ofType: DocumentTypes.rnote, for: operation)
        }

        func scriptSaveAs(_ url: URL) async throws { try await save(to: url, .saveAsOperation) }

        /// What Save does, without its panels.
        func scriptSave() async throws {
            let document = try need()
            guard let url = document.fileURL else { throw CocoaError(.fileNoSuchFile) }
            // As the menu item would: nothing is written while the file is protected.
            if document.session?.gate.isLocked == true {
                try await document.autosave(withImplicitCancellability: false)
            } else {
                try await save(to: url, .saveOperation)
            }
        }

        func scriptClose() async throws {
            let document = try need()
            if document.session?.gate.isLocked != true, document.fileURL != nil {
                try await document.autosave(withImplicitCancellability: false)
            }
            document.close()
            self.document = nil
        }

        func scriptQuit() { NSApp.terminate(nil) }

        func scriptActivate() { current?.checkExternalChange() }

        private var documentWindows: [NSWindow] {
            NSApp.windows.filter { $0.windowController is EditorWindowController }
        }

        var windowSummary: String {
            "documents=\(NSDocumentController.shared.documents.count) "
                + "tabs=\(documentWindows.map { $0.tabbedWindows?.count ?? 1 }.max() ?? 0)"
        }

        func scriptNewTab() {
            current?.windowControllers.first?.newWindowForTab(nil)
            document = NSDocumentController.shared.documents.last as? MnoteDocument
        }

        /// The window as the app draws it itself: no screen recording permission needed.
        func scriptScreenshot(_ url: URL) throws {
            guard let view = try need().windowControllers.first?.window?.contentView?.superview,
                let image = view.bitmapImageRepForCachingDisplay(in: view.bounds)
            else { throw CocoaError(.featureUnsupported) }
            view.cacheDisplay(in: view.bounds, to: image)
            try image.representation(using: .png, properties: [:])?.write(to: url)
            print("@ window \(view.window?.windowNumber ?? 0)")
        }

        func scriptChoose(_ choice: SaveChoice, copy: URL?) async throws {
            let document = try need()
            let done = await withCheckedContinuation { continuation in
                document.resolve(choice, copyURL: copy) { continuation.resume(returning: $0) }
            }
            if !done { throw CocoaError(.fileWriteUnknown) }
        }
    }
#endif
