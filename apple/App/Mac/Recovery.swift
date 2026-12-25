#if os(macOS)
    import AppKit
    import MnoteCore

    /// Offers the drafts left behind by a crash or kill.
    enum Recovery {
        static func offer() async {
            let store = DraftStore()
            store.quarantineUnreadable()
            for left in SafeReplace.leftovers(
                rescue: AppDirectories.backups, journal: AppDirectories.pending)
            {
                tell(left)
            }
            for draft in store.orphans() {
                switch answer(for: draft) {
                case .recover:
                    do {
                        try await recover(draft)
                    } catch is CancellationError {
                        // Declined: the draft stays.
                    } catch {
                        NSAlert(error: error).runModal()
                    }
                case .discard:
                    store.remove(draft.id)
                case .later:
                    break
                }
            }
        }

        private static func tell(_ left: SafeReplace.Leftover) {
            #if DEBUG
                if Testing.argument != nil {
                    Testing.lastError = left.message
                    return
                }
            #endif
            let alert = NSAlert()
            alert.messageText = "A version of a file was kept"
            alert.informativeText = left.message
            alert.addButton(withTitle: "OK")
            alert.addButton(withTitle: "Show in Finder")
            NSApp.activate()
            if alert.runModal() == .alertSecondButtonReturn {
                NSWorkspace.shared.activateFileViewerSelecting([left.copy])
            }
        }

        private enum Answer { case recover, discard, later }

        private static func answer(for draft: Draft) -> Answer {
            #if DEBUG
                // For scripted tests: -mnoteRecover yes|no.
                switch UserDefaults.standard.string(forKey: "mnoteRecover") {
                case "yes": return .recover
                case "no": return .later
                default: break
                }
            #endif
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

        /// Never discards: what cannot go back into its file opens as a copy.
        private static func recover(_ draft: Draft) async throws {
            let controller = NSDocumentController.shared
            let url = fileURL(of: draft.info)
            var disk: Data?
            if let url { disk = await fileData(url) }
            var step = RecoveryStep(draft: draft, disk: disk)
            if step != .asCopy, let url {
                let (document, _) = try await controller.openDocument(
                    withContentsOf: url, display: false)
                guard let document = document as? MnoteDocument else { return }
                if document.windowControllers.isEmpty { document.makeWindowControllers() }
                try await document.ready()
                document.showWindows()
                if step == .redundant {
                    DraftStore().remove(draft.id)
                    return
                }
                // Another draft of this file went in already.
                if document.session?.status.isUnchanged == true {
                    try await document.recover(draft, asCopy: false)
                    return
                }
                step = .asCopy
            }
            let document = MnoteDocument()
            document.fileType = DocumentTypes.rnote
            try await document.recover(draft, asCopy: true)
            if draft.info.filePath != nil {
                document.displayName = "\(draft.info.name) (recovered)"
                document.session?.name = document.displayName
            }
            controller.addDocument(document)
            document.makeWindowControllers()
            document.showWindows()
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
