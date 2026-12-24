#if os(iOS)
    import MnoteCore
    import MnoteEngine
    import SwiftUI
    import UIKit
    import UniformTypeIdentifiers

    struct DocumentRoot: UIViewControllerRepresentable {
        func makeUIViewController(context: Context) -> UINavigationController {
            UINavigationController(rootViewController: DocumentViewController())
        }

        func updateUIViewController(_ controller: UINavigationController, context: Context) {}
    }

    /// The launch experience and the editor of one window.
    final class DocumentViewController: UIDocumentViewController,
        UIDocumentBrowserViewControllerDelegate
    {
        private var host: UIViewController?
        /// Drafts are offered once per process, not once per window.
        private static var offeredRecovery = false

        var mnoteDocument: MnoteUIDocument? { document as? MnoteUIDocument }

        override func viewDidLoad() {
            super.viewDidLoad()
            let rnote = UTType(DocumentTypes.rnote) ?? .data
            let browser = UIDocumentBrowserViewController(
                forOpening: [rnote, UTType(DocumentTypes.xopp) ?? .data])
            browser.delegate = self
            browser.allowsDocumentCreation = true
            launchOptions.browserViewController = browser
            launchOptions.title = "mnote"
            launchOptions.primaryAction = LaunchOptions.createDocumentAction(withIntent: .default)

            NotificationCenter.default.addObserver(
                self, selector: #selector(saveDrafts),
                name: UIApplication.willResignActiveNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(saveDrafts),
                name: UIApplication.didEnterBackgroundNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(saveDrafts),
                name: UIApplication.willTerminateNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(becameActive),
                name: UIApplication.didBecomeActiveNotification, object: nil)
            Task { await start() }
        }

        /// Not from `viewDidAppear`: the launch view covers this controller, which then never
        /// appears by itself.
        private func start() async {
            while view.window == nil {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard !Self.offeredRecovery else { return }
            Self.offeredRecovery = true
            await offerRecovery()
            #if DEBUG
                if Testing.argument != nil {
                    Testing.run(PhoneScriptHost(controller: self))
                } else if let name = UserDefaults.standard.string(forKey: "mnoteOpen") {
                    // For XCUITest, which cannot drive the system browser reliably.
                    let url = URL.documentsDirectory.appending(path: name)
                    if !FileManager.default.fileExists(atPath: url.path) {
                        try? await Self.createDocument(at: url)
                    }
                    _ = try? await show(url)
                }
            #endif
        }

        /// Where an alert can be presented: above the launch view, if it is up.
        private var top: UIViewController {
            var controller: UIViewController = view.window?.rootViewController ?? self
            while let presented = controller.presentedViewController { controller = presented }
            return controller
        }

        @objc private func becameActive() {
            mnoteDocument?.checkExternalChange()
        }

        @objc private func saveDrafts() {
            guard let session = mnoteDocument?.session else { return }
            // Synchronous: the process may be suspended or gone right after.
            do { try session.flushDraft() } catch {
                session.errorMessage = error.localizedDescription
            }
        }

        // MARK: Documents

        static func createDocument(at url: URL) async throws {
            let engine = try EngineDocument(configJSON: DefaultsStore.shared.newDocumentConfigJSON)
            let result = try await engine.saveBytes(fileName: url.lastPathComponent)
            try AtomicFile.write(result.data, to: url)
        }

        @discardableResult
        func show(_ url: URL, recovering draft: Draft? = nil) async throws -> MnoteUIDocument {
            await closeCurrent()
            let new = MnoteUIDocument(fileURL: url)
            guard await new.open() else {
                let alert = UIAlertController(
                    title: "The document could not be opened",
                    message: "It may be damaged or not an rnote file. Nothing was changed.",
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                top.present(alert, animated: true)
                throw CocoaError(.fileReadCorruptFile)
            }
            if let draft {
                try new.recover(draft)
                new.updateChangeCount(.done)
            } else {
                try new.makeSession()
            }
            new.onConflict = { [weak self] _ in self?.askAboutConflict() }
            document = new
            showEditor()
            return new
        }

        override func documentDidOpen() {
            super.documentDidOpen()
            showEditor()
        }

        private func showEditor() {
            guard isViewLoaded, let session = mnoteDocument?.session else { return }
            host?.willMove(toParent: nil)
            host?.view.removeFromSuperview()
            host?.removeFromParent()
            let new = UIHostingController(rootView: IOSEditor(session: session, controller: self))
            addChild(new)
            new.view.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(new.view)
            // Below the document's navigation bar.
            NSLayoutConstraint.activate([
                new.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
                new.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
                new.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                new.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            ])
            new.didMove(toParent: self)
            host = new
        }

        func closeCurrent() async {
            guard let current = mnoteDocument else { return }
            if current.session?.gate.isLocked == true {
                await current.session?.writeDraft()
            }
            _ = await current.close()
            document = nil
        }

        func hideEditor() {
            host?.willMove(toParent: nil)
            host?.view.removeFromSuperview()
            host?.removeFromParent()
            host = nil
        }

        // MARK: Choices

        func askAboutOlderFile() {
            guard let document = mnoteDocument, let session = document.session else { return }
            let alert = UIAlertController(
                title: olderTitle(session.gate.origin),
                message: "Until you choose, changes are kept only as a draft.",
                preferredStyle: .alert)
            for option in SaveChoice.options(for: session.gate.origin) {
                switch option {
                case .upgradeKeepingBackup:
                    alert.addAction(
                        UIAlertAction(title: "Save as 0.15", style: .default) { _ in
                            self.perform { try await document.resolve(.upgradeKeepingBackup) }
                        })
                case .saveCopy:
                    alert.addAction(
                        UIAlertAction(title: "Save a Copy", style: .default) { _ in
                            self.perform {
                                try await self.resolve(.saveCopy, copyURL: self.copyURL())
                            }
                        })
                // M3: the 0.14 export makes this an option.
                case .keepOlderFormat: break
                }
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            top.present(alert, animated: true)
        }

        /// Carry out the choice for an older file. After "Save a Copy" the window shows the copy.
        func resolve(_ choice: SaveChoice, copyURL: URL?) async throws {
            guard let document = mnoteDocument else { return }
            try await document.resolve(choice, copyURL: copyURL)
            if choice == .saveCopy, let copyURL { try await show(copyURL) }
        }

        private func olderTitle(_ origin: FileOrigin) -> String {
            if case .olderRnote(let version) = origin {
                "This document was made with rnote \(version)"
            } else {
                "Save this document as a new .rnote file"
            }
        }

        private func askAboutConflict() {
            guard let document = mnoteDocument else { return }
            let alert = UIAlertController(
                title: "The document was changed by another application",
                message: "You also have unsaved changes.", preferredStyle: .alert)
            alert.addAction(
                UIAlertAction(title: "Keep Mine", style: .default) { _ in document.keepMine() })
            alert.addAction(
                UIAlertAction(title: "Reload", style: .destructive) { _ in
                    self.perform { await document.reload() }
                })
            alert.addAction(
                UIAlertAction(title: "Save a Copy", style: .default) { _ in
                    self.perform {
                        try await document.resolve(.saveCopy, copyURL: self.copyURL())
                        await document.keptAsCopy()
                    }
                })
            top.present(alert, animated: true)
        }

        /// A free name in the app's own documents.
        private func copyURL() -> URL {
            let base = mnoteDocument?.localizedName ?? "Note"
            var url = URL.documentsDirectory.appending(path: "\(base) copy.rnote")
            var n = 2
            while FileManager.default.fileExists(atPath: url.path) {
                url = URL.documentsDirectory.appending(path: "\(base) copy \(n).rnote")
                n += 1
            }
            return url
        }

        private func perform(_ body: @escaping () async throws -> Void) {
            Task {
                do { try await body() } catch {
                    mnoteDocument?.session?.errorMessage = error.localizedDescription
                }
            }
        }

        // MARK: Recovery

        private func offerRecovery() async {
            for draft in DraftStore().all() {
                switch await answer(for: draft) {
                case .recover:
                    do { try await recover(draft) } catch {
                        mnoteDocument?.session?.errorMessage = error.localizedDescription
                    }
                    // One window shows one document; the others are offered next launch.
                    return
                case .discard: DraftStore().remove(draft.id)
                case .later: break
                }
            }
        }

        private enum Answer { case recover, discard, later }

        private func answer(for draft: Draft) async -> Answer {
            switch UserDefaults.standard.string(forKey: "mnoteRecover") {
            case "yes": return .recover
            case "no": return .later
            default: break
            }
            return await withCheckedContinuation { continuation in
                let alert = UIAlertController(
                    title: "Recover unsaved changes in “\(draft.info.name)”?",
                    message: "Last kept "
                        + draft.info.date.formatted(date: .abbreviated, time: .shortened),
                    preferredStyle: .alert)
                alert.addAction(
                    UIAlertAction(title: "Recover", style: .default) { _ in
                        continuation.resume(returning: .recover)
                    })
                alert.addAction(
                    UIAlertAction(title: "Later", style: .cancel) { _ in
                        continuation.resume(returning: .later)
                    })
                alert.addAction(
                    UIAlertAction(title: "Discard", style: .destructive) { _ in
                        continuation.resume(returning: .discard)
                    })
                top.present(alert, animated: true)
            }
        }

        private func recover(_ draft: Draft) async throws {
            if let url = fileURL(of: draft.info) {
                try await show(url, recovering: draft)
            } else {
                // The file is gone: a new one with the draft's content.
                var url = URL.documentsDirectory.appending(path: "\(draft.info.name) recovered.rnote")
                if FileManager.default.fileExists(atPath: url.path) {
                    url = URL.documentsDirectory.appending(path: "\(draft.id.uuidString).rnote")
                }
                try AtomicFile.write(draft.data, to: url)
                try await show(url)
                DraftStore().remove(draft.id)
            }
        }

        private func fileURL(of info: Draft.Info) -> URL? {
            var stale = false
            if let bookmark = info.bookmark,
                let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale),
                FileManager.default.fileExists(atPath: url.path)
            {
                // Kept open: the document lives as long as the window.
                _ = url.startAccessingSecurityScopedResource()
                return url
            }
            return nil
        }

        // MARK: Browser

        func documentBrowser(
            _ controller: UIDocumentBrowserViewController, didPickDocumentsAt documentURLs: [URL]
        ) {
            guard let url = documentURLs.first else { return }
            perform {
                _ = url.startAccessingSecurityScopedResource()
                try await self.show(url)
            }
        }

        func documentBrowser(
            _ controller: UIDocumentBrowserViewController,
            didRequestDocumentCreationWithHandler importHandler: @escaping (
                URL?, UIDocumentBrowserViewController.ImportMode
            ) -> Void
        ) {
            let url = URL.temporaryDirectory.appending(path: "Note.rnote")
            Task {
                do {
                    try await Self.createDocument(at: url)
                    importHandler(url, .move)
                } catch {
                    importHandler(nil, .none)
                }
            }
        }

        func documentBrowser(
            _ controller: UIDocumentBrowserViewController, didImportDocumentAt sourceURL: URL,
            toDestinationURL destinationURL: URL
        ) {
            perform { try await self.show(destinationURL) }
        }
    }

    /// The editor with its tools at the bottom; the bar at the top is the document view controller's.
    private struct IOSEditor: View {
        let session: DocumentSession
        weak var controller: DocumentViewController?

        var body: some View {
            NavigationStack {
                EditorView(session: session)
                    .toolbarVisibility(.hidden, for: .navigationBar)
                    .toolbar {
                        if session.gate.isLocked, session.isDirty {
                            ToolbarItem(placement: .bottomBar) {
                                Button("Save…") { controller?.askAboutOlderFile() }
                            }
                        }
                    }
            }
        }
    }
#endif
