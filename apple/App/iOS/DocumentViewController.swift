#if os(iOS)
    import MnoteCore
    import MnoteEngine
    import SwiftUI
    import UIKit
    import UniformTypeIdentifiers

    struct DocumentRoot: UIViewControllerRepresentable {
        @Binding var opening: URL?

        func makeUIViewController(context: Context) -> UINavigationController {
            UINavigationController(rootViewController: DocumentViewController())
        }

        func updateUIViewController(_ controller: UINavigationController, context: Context) {
            guard let url = opening,
                let editor = controller.viewControllers.first as? DocumentViewController
            else { return }
            editor.openFromOutside(url)
            Task { opening = nil }
        }
    }

    /// The launch experience and the editor of one window.
    final class DocumentViewController: UIDocumentViewController,
        UIDocumentBrowserViewControllerDelegate, UIDocumentPickerDelegate
    {
        private var host: UIViewController?
        /// The session `host` shows.
        private weak var shown: DocumentSession?
        /// Drafts are offered once per process, not once per window.
        private static var offeredRecovery = false

        /// Recovery is done, files can be opened.
        private var started = false
        private var waiting: URL?
        private var scoped: URL?

        /// Also held here until it is closed: the system can let go of one which refused to.
        private var held: MnoteUIDocument?
        var mnoteDocument: MnoteUIDocument? { document as? MnoteUIDocument ?? held }

        private final class Weak {
            weak var controller: DocumentViewController?
            init(_ controller: DocumentViewController) { self.controller = controller }
        }
        #if DEBUG
            /// A second window must not run the script again.
            private static var scripted = false
            /// For scripted tests.
            static var windows: [DocumentViewController] { all.compactMap(\.controller) }
        #endif
        /// Every window's controller, to find a file which is open already.
        private static var all: [Weak] = []

        /// What could not be kept while the app was in the background.
        private var unsecured: (any Error)?

        /// A file another app or the Files app asks to open, in place.
        func openFromOutside(_ url: URL) {
            guard started else {
                waiting = url
                return
            }
            perform {
                self.access(url)
                try await self.show(url)
            }
        }

        /// One document has one engine with one view of it, so a file which another window shows
        /// is brought to the front there instead of being opened again.
        private func showElsewhere(_ url: URL) -> Bool {
            Self.all.removeAll { $0.controller == nil }
            guard
                let other = Self.all.compactMap(\.controller).first(where: {
                    $0 !== self && $0.mnoteDocument?.fileURL.resolved == url.resolved
                })
            else { return false }
            if let session = other.view.window?.windowScene?.session {
                UIApplication.shared.activateSceneSession(
                    for: UISceneSessionActivationRequest(session: session))
            }
            // A window which was made only for this file has nothing to show.
            if mnoteDocument == nil, let mine = view.window?.windowScene?.session,
                mine !== other.view.window?.windowScene?.session
            {
                UIApplication.shared.requestSceneSessionDestruction(mine, options: nil)
            }
            return true
        }

        private func access(_ url: URL) {
            guard url != scoped, url.startAccessingSecurityScopedResource() else { return }
            scoped?.stopAccessingSecurityScopedResource()
            scoped = url
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            Self.all.append(Weak(self))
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
                self, selector: #selector(saveDraftsNow),
                name: UIApplication.didEnterBackgroundNotification, object: nil)
            NotificationCenter.default.addObserver(
                self, selector: #selector(saveDraftsNow),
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
            if !Self.offeredRecovery {
                Self.offeredRecovery = true
                await offerRecovery()
            }
            started = true
            if let url = waiting {
                waiting = nil
                openFromOutside(url)
            }
            #if DEBUG
                if Testing.argument != nil {
                    if !Self.scripted {
                        Self.scripted = true
                        Testing.run(PhoneScriptHost(controller: self))
                    }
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
            if unsecured != nil {
                unsecured = nil
                perform {
                    do { try await self.mnoteDocument?.session?.keepForQuit() } catch {
                        self.askAboutUnsecured(error, closing: false)
                    }
                }
            }
            guard let document = mnoteDocument else { return }
            Task { await document.checkExternalChange() }
        }

        /// Resign-active: the app is still visible, so without blocking.
        @objc private func saveDrafts() {
            guard let session = mnoteDocument?.session else { return }
            let task = UIApplication.shared.beginBackgroundTask()
            Task {
                do { try await session.keepForQuit() } catch {
                    session.errorMessage = error.localizedDescription
                }
                UIApplication.shared.endBackgroundTask(task)
            }
        }

        /// Background and termination: nobody sees a pause, and the process may be gone right
        /// after.
        @objc private func saveDraftsNow() {
            do { try mnoteDocument?.session?.flushDraft() } catch {
                // The document stays open; said again on return.
                unsecured = error
                mnoteDocument?.session?.errorMessage = error.localizedDescription
            }
        }

        // MARK: Documents

        static func createDocument(at url: URL) async throws {
            let engine = try EngineDocument(configJSON: DefaultsStore.shared.newDocumentConfigJSON)
            let result = try await engine.saveBytes(fileName: url.lastPathComponent)
            try AtomicFile.write(result.data, to: url)
        }

        @discardableResult
        func show(
            _ url: URL, recovering draft: Draft? = nil, allowLarge: Bool = false
        ) async throws -> MnoteUIDocument {
            if draft == nil, url.resolved == mnoteDocument?.fileURL.resolved, let mnoteDocument {
                return mnoteDocument
            }
            if showElsewhere(url) { throw CancellationError() }
            guard await closeCurrent() else { throw CancellationError() }
            let new = MnoteUIDocument(fileURL: url)
            new.allowLarge.value = allowLarge
            guard await new.open() else {
                if let memory = new.memoryNeeded.value {
                    ask(
                        .large(
                            url.deletingPathExtension().lastPathComponent, memory: memory,
                            open: { self.showLarge(url, recovering: draft) }, cancel: {}))
                    throw CancellationError()
                }
                let alert = UIAlertController(
                    title: "The document could not be opened",
                    message: new.readFailure.value ?? "Nothing was changed.",
                    preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "OK", style: .default))
                #if DEBUG
                    Testing.lastError = alert.message
                #endif
                top.present(alert, animated: true)
                throw CocoaError(.fileReadCorruptFile)
            }
            if let draft {
                do { try await new.recover(draft) } catch
                where LoadedDocument.memoryNeeded(error) != nil {
                    // A large draft asks like a file; declined, it stays on disk.
                    _ = await new.close()
                    ask(
                        .large(
                            draft.info.name, memory: LoadedDocument.memoryNeeded(error)!,
                            open: { self.showLarge(url, recovering: draft) }, cancel: {}))
                    throw CancellationError()
                }
            } else {
                try new.makeSession()
                try await lookForDrafts(of: new)
            }
            new.onConflict = { [weak self] in self?.askAboutConflict() }
            new.onDeleted = { [weak self] in self?.askAboutDeletion() }
            new.onUnsecured = { [weak self] in self?.askAboutUnsecured($0, closing: true) }
            held = new
            document = new
            showEditor()
            return new
        }

        private func showLarge(_ url: URL, recovering draft: Draft?) {
            perform { try await self.show(url, recovering: draft, allowLarge: true) }
        }

        /// On every open: changes of this file which never reached it come back. Those made from
        /// another version of it become files of their own.
        private func lookForDrafts(of document: MnoteUIDocument) async throws {
            let store = DraftStore()
            let drafts = store.orphans().filter { fileURL(of: $0.info) == document.fileURL.resolved }
            guard !drafts.isEmpty else { return }
            let disk = await fileData(document.fileURL)
            var copies: [String] = []
            for draft in drafts {
                switch RecoveryStep(draft: draft, disk: disk) {
                case .redundant: store.remove(draft.id)
                case .intoOriginal where document.session?.status.isUnchanged == true:
                    do {
                        try await document.recover(draft)
                        document.session?.errorMessage = "Changes which were not saved are back."
                    } catch where LoadedDocument.memoryNeeded(error) != nil {
                        // Too large to bring back unasked: a file of its own asks when opened.
                        copies.append(
                            try keepAsFile(draft).deletingPathExtension().lastPathComponent)
                    }
                case .intoOriginal, .asCopy:
                    copies.append(try keepAsFile(draft).deletingPathExtension().lastPathComponent)
                }
            }
            if !copies.isEmpty {
                document.session?.errorMessage =
                    "Unsaved changes of another version were kept as "
                    + copies.joined(separator: ", ") + "."
            }
        }

        /// The draft's content as a file in the app's documents. The draft goes once that is
        /// written.
        private func keepAsFile(_ draft: Draft) throws -> URL {
            let url = URL.free(
                in: .documentsDirectory, named: "\(draft.info.name) (recovered)")
            try AtomicFile.write(draft.data, to: url)
            DraftStore().remove(draft.id)
            return url
        }

        override func documentDidOpen() {
            super.documentDidOpen()
            showEditor()
        }

        private func showEditor() {
            guard isViewLoaded, let session = mnoteDocument?.session else { return }
            // `show` and `documentDidOpen` both ask: one canvas per session.
            guard host == nil || shown !== session else { return }
            hideEditor()
            shown = session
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

        /// False if the document stays, because its ink could not be kept anywhere.
        @discardableResult func closeCurrent() async -> Bool {
            guard let current = mnoteDocument else { return true }
            let closed = await current.close()
            // Not closed also means: the last save failed, with a draft to show for it.
            if !closed, current.documentState != .closed { return false }
            current.session?.end()
            held = nil
            document = nil
            hideEditor()
            return true
        }

        override func navigationItemDidUpdate() {
            super.navigationItemDidUpdate()
            // Back must not leave a document which cannot be closed: the system's own goes to the
            // launch view whatever the close says.
            navigationItem.backAction = UIAction { [weak self] _ in
                Task { await self?.closeCurrent() }
            }
            let previous = navigationItem.titleMenuProvider
            let identifier = UIMenu.Identifier("org.cbproject.mnote.document")
            navigationItem.titleMenuProvider = { [weak self] suggested in
                var menu = previous?(suggested) ?? UIMenu(children: suggested)
                guard let self, !menu.children.contains(where: { ($0 as? UIMenu)?.identifier == identifier })
                else { return menu }
                menu = menu.replacingChildren(
                    menu.children + [
                        UIMenu(
                            identifier: identifier, options: .displayInline,
                            children: [
                                UIAction(
                                    title: "Duplicate",
                                    image: UIImage(systemName: "plus.square.on.square")
                                ) { _ in self.perform { try await self.duplicate() } },
                                UIAction(
                                    title: "Revert",
                                    image: UIImage(systemName: "arrow.uturn.backward.circle")
                                ) { _ in self.askToRevert() },
                            ])
                    ])
                return menu
            }
        }

        /// The content as a second file, which the window then shows. This one is saved as usual.
        func duplicate() async throws {
            guard let document = mnoteDocument else { return }
            let url = URL.free(in: .documentsDirectory, named: "\(document.localizedName) copy")
            try await document.writeCopy(to: url)
            try await show(url)
        }

        private func askToRevert() {
            guard let document = mnoteDocument else { return }
            ask(.revert(document.localizedName) { self.perform { try await document.revert() } })
        }

        func hideEditor() {
            host?.willMove(toParent: nil)
            host?.view.removeFromSuperview()
            host?.removeFromParent()
            host = nil
        }

        // MARK: Choices

        private func ask(_ prompt: DocumentPrompt) {
            #if DEBUG
                // -mnoteShowQuestions: XCUITest answers them.
                if Testing.argument != nil,
                    !ProcessInfo.processInfo.arguments.contains("-mnoteShowQuestions")
                {
                    Testing.prompt = prompt
                    return
                }
            #endif
            let alert = UIAlertController(
                title: prompt.title, message: prompt.message, preferredStyle: .alert)
            for button in prompt.buttons {
                let style: UIAlertAction.Style =
                    switch button.role {
                    case .normal: .default
                    case .cancel: .cancel
                    case .destructive: .destructive
                    }
                alert.addAction(
                    UIAlertAction(title: button.title, style: style) { _ in button.action() })
            }
            top.present(alert, animated: true)
        }

        func askAboutOlderFile() {
            guard let document = mnoteDocument, let session = document.session else { return }
            ask(
                .olderFile(
                    session.gate.origin,
                    upgrade: { self.perform { try await document.upgrade() } },
                    saveCopy: { self.perform { try await self.saveCopy() } },
                    discard: { self.perform { try await document.reload() } },
                    cancel: {}))
        }

        func askAboutDeletion() {
            guard let document = mnoteDocument else { return }
            document.session?.questionShown()
            ask(
                .deleted(
                    document.localizedName,
                    saveAgain: { self.perform { await document.keepMine() } },
                    saveCopy: { self.perform { try await self.saveCopy() } },
                    discard: { self.perform { await self.discardAndClose() } },
                    cancel: {}))
        }

        /// `closing`: the user wanted the document closed.
        private func askAboutUnsecured(_ error: any Error, closing: Bool) {
            guard let document = mnoteDocument else { return }
            ask(
                .unsecured(
                    document.localizedName, reason: error.localizedDescription,
                    tryAgain: {
                        self.perform {
                            if closing {
                                await self.closeCurrent()
                            } else {
                                try await document.session?.keepForQuit()
                            }
                        }
                    },
                    saveCopy: { self.perform { try await self.saveCopyElsewhere() } },
                    keepOpen: {},
                    discard: closing ? { self.perform { await self.discardAndClose() } } : nil))
        }

        /// The user's choice: nothing of it is written any more.
        private func discardAndClose() async {
            mnoteDocument?.session?.discard()
            mnoteDocument?.session?.holdWrites(true)
            await closeCurrent()
        }

        /// Into a folder the user picks, writing there directly: the app's own disk may be full.
        private func saveCopyElsewhere() async throws {
            guard let document = mnoteDocument else { return }
            guard let folder = await chooseFolder() else { return }
            let scoped = folder.startAccessingSecurityScopedResource()
            defer { if scoped { folder.stopAccessingSecurityScopedResource() } }
            let url = URL.free(in: folder, named: "\(document.localizedName) copy")
            try await document.writeCopy(to: url)
            await discardAndClose()
        }

        private var folderAnswer: CheckedContinuation<URL?, Never>?

        private func chooseFolder() async -> URL? {
            #if DEBUG
                if Testing.argument != nil { return Testing.takePanelAnswer() }
            #endif
            let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder])
            picker.delegate = self
            return await withCheckedContinuation { continuation in
                folderAnswer = continuation
                top.present(picker, animated: true)
            }
        }

        func documentPicker(
            _ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]
        ) {
            folderAnswer?.resume(returning: urls.first)
            folderAnswer = nil
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            folderAnswer?.resume(returning: nil)
            folderAnswer = nil
        }

        func askAboutConflict() {
            guard let document = mnoteDocument else { return }
            document.session?.questionShown()
            ask(
                .conflict(
                    document.localizedName,
                    keepMine: { self.perform { await document.keepMine() } },
                    reload: { self.perform { try await document.reload() } },
                    saveCopy: { self.perform { try await self.saveCopy() } },
                    cancel: {}))
        }

        /// The content into a file of its own, which the window then shows.
        private func saveCopy() async throws {
            guard let session = mnoteDocument?.session else { return }
            guard let document = mnoteDocument else { return }
            var url = URL.free(in: .documentsDirectory, named: "\(document.localizedName) copy")
            #if DEBUG
                url = Testing.takePanelAnswer() ?? url
            #endif
            // Again, if something was drawn while the copy was written.
            var revision: UInt64
            repeat {
                await session.settle()
                revision = session.contentRevision
                try await document.writeCopy(to: url)
            } while await !session.discard(upTo: revision)
            // What is here now is in the copy; this file is not written.
            session.holdWrites(true)
            try await show(url)
        }

        /// What Save does in every state.
        func performSave() async throws {
            guard let document = mnoteDocument, let session = document.session else { return }
            await document.checkExternalChange()
            await session.settle()
            switch session.status.saveStep(hasFile: true) {
            case .write, .askWhere:
                guard await document.save(to: document.fileURL, for: .forOverwriting) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            case .askConflict: askAboutConflict()
            case .askOlderFile: askAboutOlderFile()
            case .askDeleted: askAboutDeletion()
            case .nothing:
                if session.gate.isLocked {
                    session.errorMessage = "Nothing has changed, so the file stays as it is."
                }
            }
        }

        private func perform(_ body: @escaping () async throws -> Void) {
            Task {
                do { try await body() } catch is CancellationError {
                    // A question was asked instead.
                } catch {
                    #if DEBUG
                        Testing.lastError = error.localizedDescription
                    #endif
                    mnoteDocument?.session?.errorMessage = error.localizedDescription
                }
            }
        }

        // MARK: Recovery

        /// Never discards unless told to. The window shows the first recovered document; further
        /// ones are kept as files.
        private func offerRecovery() async {
            let store = DraftStore()
            store.quarantineUnreadable()
            for left in SafeReplace.leftovers(
                rescue: AppDirectories.backups, journal: AppDirectories.pending)
            {
                await tell(left)
            }
            var shown = false
            for draft in store.orphans() {
                switch await answer(for: draft) {
                case .recover:
                    do {
                        let url = fileURL(of: draft.info)
                        var disk: Data?
                        if let url { disk = await fileData(url) }
                        let step = RecoveryStep(draft: draft, disk: disk)
                        if step == .redundant { store.remove(draft.id) }
                        if step == .intoOriginal, !shown, let url {
                            try await show(url, recovering: draft)
                        } else if step == .redundant, !shown, let url {
                            try await show(url)
                        } else if step != .redundant {
                            let copy = try keepAsFile(draft)
                            if !shown { try await show(copy) }
                        }
                        shown = true
                    } catch is CancellationError {
                        // A question was asked instead; the draft stays until it is answered.
                    } catch {
                        mnoteDocument?.session?.errorMessage = error.localizedDescription
                    }
                case .discard: store.remove(draft.id)
                case .later: break
                }
            }
        }

        private func tell(_ left: SafeReplace.Leftover) async {
            #if DEBUG
                if Testing.argument != nil {
                    Testing.lastError = left.message
                    return
                }
            #endif
            await withCheckedContinuation { continuation in
                let alert = UIAlertController(
                    title: "A version of a file was kept", message: left.message,
                    preferredStyle: .alert)
                alert.addAction(
                    UIAlertAction(title: "OK", style: .default) { _ in continuation.resume() })
                top.present(alert, animated: true)
            }
        }

        private enum Answer { case recover, discard, later }

        private func answer(for draft: Draft) async -> Answer {
            #if DEBUG
                switch UserDefaults.standard.string(forKey: "mnoteRecover") {
                case "yes": return .recover
                case "no": return .later
                default: break
                }
            #endif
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

        private func fileURL(of info: Draft.Info) -> URL? {
            var stale = false
            if let bookmark = info.bookmark,
                let url = try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale),
                FileManager.default.fileExists(atPath: url.path)
            {
                access(url)
                return url.resolved
            }
            guard let path = info.filePath, FileManager.default.fileExists(atPath: path)
            else { return nil }
            return URL(filePath: path).resolved
        }

        // MARK: Browser

        func documentBrowser(
            _ controller: UIDocumentBrowserViewController, didPickDocumentsAt documentURLs: [URL]
        ) {
            guard let url = documentURLs.first else { return }
            perform {
                self.access(url)
                try await self.show(url)
            }
        }

        func documentBrowser(
            _ controller: UIDocumentBrowserViewController,
            didRequestDocumentCreationWithHandler importHandler: @escaping (
                URL?, UIDocumentBrowserViewController.ImportMode
            ) -> Void
        ) {
            // The browser refuses to import over a file of the same name, so take a free one.
            let name = URL.free(in: .documentsDirectory, named: "Untitled").lastPathComponent
            let folder = URL.temporaryDirectory.appending(path: "new-\(UUID().uuidString)")
            let url = folder.appending(path: name)
            Task {
                do {
                    try FileManager.default.createDirectory(
                        at: folder, withIntermediateDirectories: true)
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

    extension URL {
        /// One spelling per file: `/var` and `/private/var`.
        fileprivate var resolved: URL { resolvingSymlinksInPath() }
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
                        if session.status == .deleted {
                            ToolbarItem(placement: .bottomBar) {
                                Button("Deleted…") { controller?.askAboutDeletion() }
                            }
                        } else if session.status == .conflict {
                            ToolbarItem(placement: .bottomBar) {
                                Button("Resolve…") { controller?.askAboutConflict() }
                            }
                        } else if session.status == .olderLocked(dirty: true) {
                            ToolbarItem(placement: .bottomBar) {
                                Button("Save…") { controller?.askAboutOlderFile() }
                            }
                        }
                    }
            }
        }
    }
#endif
