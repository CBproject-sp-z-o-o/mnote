#if os(macOS)
    import AppKit
    import MnoteCore

    /// Offers the drafts left behind by a crash or kill.
    enum Recovery {
        static func offer() async {
            let drafts = DraftStore().all()
            for draft in drafts {
                switch answer(for: draft) {
                case .recover:
                    do {
                        try await recover(draft)
                    } catch {
                        NSAlert(error: error).runModal()
                    }
                case .discard:
                    DraftStore().remove(draft.id)
                case .later:
                    break
                }
            }
        }

        private enum Answer { case recover, discard, later }

        private static func answer(for draft: Draft) -> Answer {
            // For scripted tests: -mnoteRecover yes|no.
            switch UserDefaults.standard.string(forKey: "mnoteRecover") {
            case "yes": return .recover
            case "no": return .later
            default: break
            }
            let alert = NSAlert()
            alert.messageText = "Recover unsaved changes in “\(draft.info.name)”?"
            alert.informativeText =
                "Last kept \(draft.info.date.formatted(date: .abbreviated, time: .shortened))."
            alert.addButton(withTitle: "Recover")
            alert.addButton(withTitle: "Later")
            alert.addButton(withTitle: "Discard").hasDestructiveAction = true
            NSApp.activate()
            return switch alert.runModal() {
            case .alertFirstButtonReturn: .recover
            case .alertThirdButtonReturn: .discard
            default: .later
            }
        }

        private static func recover(_ draft: Draft) async throws {
            let controller = NSDocumentController.shared
            if let url = fileURL(of: draft.info) {
                let (document, _) = try await controller.openDocument(withContentsOf: url, display: false)
                guard let document = document as? MnoteDocument else { return }
                try document.recover(draft)
                document.makeWindowControllers()
                document.showWindows()
            } else {
                let document = MnoteDocument()
                document.fileType = DocumentTypes.rnote
                try document.recover(draft)
                controller.addDocument(document)
                document.makeWindowControllers()
                document.showWindows()
            }
        }

        private static func fileURL(of info: Draft.Info) -> URL? {
            guard let path = info.filePath else { return nil }
            var stale = false
            if let bookmark = info.bookmark,
                let url = try? URL(
                    resolvingBookmarkData: bookmark, options: .withSecurityScope,
                    bookmarkDataIsStale: &stale),
                url.startAccessingSecurityScopedResource(),
                FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
            {
                return url
            }
            return FileManager.default.isReadableFile(atPath: path) ? URL(filePath: path) : nil
        }
    }
#endif
