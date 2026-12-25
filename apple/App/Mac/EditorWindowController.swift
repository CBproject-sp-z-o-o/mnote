#if os(macOS)
    import AppKit
    import MnoteCore
    import SwiftUI

    /// The editor, or a placeholder while the file is being read.
    private struct DocumentContent: View {
        let model: EditorModel

        var body: some View {
            if let session = model.session {
                EditorView(session: session)
            } else {
                ProgressView("Opening…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    final class EditorWindowController: NSWindowController, NSWindowDelegate, NSMenuItemValidation {
        private let model: EditorModel
        private var session: DocumentSession? { model.session }

        init(model: EditorModel) {
            self.model = model
            let hosting = NSHostingController(rootView: DocumentContent(model: model))
            hosting.sceneBridgingOptions = [.toolbars]
            let window = NSWindow(contentViewController: hosting)
            window.styleMask = [
                .titled, .closable, .miniaturizable, .resizable, .fullSizeContentView,
            ]
            window.setContentSize(NSSize(width: 900, height: 700))
            window.tabbingIdentifier = "document"
            window.isRestorable = false
            window.center()
            super.init(window: window)
            window.delegate = self
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        func windowDidBecomeKey(_ notification: Notification) {
            guard let document = document as? MnoteDocument else { return }
            Task { await document.checkExternalChange() }
        }

        /// The "+" of the tab bar and File > New Tab.
        override func newWindowForTab(_ sender: Any?) {
            guard let new = try? NSDocumentController.shared.openUntitledDocumentAndDisplay(false)
            else { return }
            new.makeWindowControllers()
            if let tab = new.windowControllers.first?.window {
                window?.addTabbedWindow(tab, ordered: .above)
                tab.makeKeyAndOrderFront(sender)
            }
        }

        @objc func undo(_ sender: Any?) { session?.undo() }
        @objc func redo(_ sender: Any?) { session?.redo() }

        @objc func useAsDefault(_ sender: Any?) {
            Task { await session?.useAsDefault() }
        }

        func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
            switch menuItem.action {
            case #selector(undo(_:)): session?.state?.canUndo ?? false
            case #selector(redo(_:)): session?.state?.canRedo ?? false
            default: true
            }
        }
    }
#endif
