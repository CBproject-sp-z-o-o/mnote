#if os(macOS) && DEBUG
    import AppKit
    import MnoteCore
    import ScreenCaptureKit

    final class MacScriptHost: ScriptHost {
        private var document: MnoteDocument?

        private var current: MnoteDocument? {
            document ?? NSDocumentController.shared.documents.last as? MnoteDocument
        }

        var currentSession: DocumentSession? { current?.session }
        var allSessions: [DocumentSession] {
            NSDocumentController.shared.documents.compactMap { ($0 as? MnoteDocument)?.session }
        }
        // AppKit gives one document per file.
        func scriptSecond(_ args: [String]) async throws -> String? {
            throw CocoaError(.featureUnsupported)
        }

        private func need() throws -> MnoteDocument {
            guard let current else { throw CocoaError(.featureUnsupported) }
            return current
        }

        func scriptNew() async throws {
            NSDocumentController.shared.newDocument(nil)
            document = NSDocumentController.shared.documents.last as? MnoteDocument
        }

        func scriptOpen(_ url: URL) async throws {
            Testing.lastError = nil
            let (opened, _) = try await NSDocumentController.shared.openDocument(
                withContentsOf: url, display: true)
            document = opened as? MnoteDocument
            // A question while loading waits for `click`.
            let ready = Task { try await document?.ready() }
            var done = false
            Task {
                _ = await ready.result
                done = true
            }
            while !done, Testing.prompt == nil {
                try await Task.sleep(for: .milliseconds(50))
            }
            if done { try await ready.value }
        }

        func scriptSaveAs(_ url: URL) async throws {
            try await need().save(to: url, ofType: DocumentTypes.rnote, for: .saveAsOperation)
        }

        /// The Save command itself. A question it raises waits for `click`.
        func scriptSave() async throws {
            let document = try need()
            Task { await document.performSave() }
            try await settle()
        }

        /// The close button itself. A question it raises waits for `click`.
        func scriptClose() async throws {
            guard let window = try need().windowControllers.first?.window
            else { throw CocoaError(.featureUnsupported) }
            window.performClose(nil)
            try await settle()
        }

        /// Until the question is up, or the work is done.
        private func settle() async throws {
            for _ in 0..<40 where Testing.prompt == nil {
                try await Task.sleep(for: .milliseconds(50))
                if let document, !NSDocumentController.shared.documents.contains(document) {
                    self.document = nil
                }
            }
        }

        func scriptQuit() {
            // From the run loop: terminating inside a task would block the replies to it.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
        }

        func scriptActivate() {
            guard let current else { return }
            Task { await current.checkExternalChange() }
        }

        func scriptCommand(_ name: String) async throws {
            let document = try need()
            switch name {
            case "revert":
                guard let url = document.fileURL else { throw CocoaError(.fileNoSuchFile) }
                guard await document.mayRevert() else { return }
                try document.revert(toContentsOf: url, ofType: DocumentTypes.rnote)
                try await document.ready()
            case "duplicate":
                self.document = try document.duplicate() as? MnoteDocument
            default: throw CocoaError(.featureUnsupported)
            }
        }

        func scriptMove(to url: URL) async throws {
            try await need().move(to: url)
        }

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

        /// A picture of the app's own window, which needs no screen recording permission.
        /// Printed as base64, as the test script cannot reach into the container.
        func scriptScreenshot() async throws -> Data {
            guard let number = try need().windowControllers.first?.window?.windowNumber
            else { throw CocoaError(.featureUnsupported) }
            let content = try await SCShareableContent.currentProcess
            guard let window = content.windows.first(where: { Int($0.windowID) == number })
            else { throw CocoaError(.featureUnsupported) }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let configuration = SCStreamConfiguration()
            configuration.width = Int(filter.contentRect.width * 2)
            configuration.height = Int(filter.contentRect.height * 2)
            let image = try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: configuration)
            guard
                let png = NSBitmapImageRep(cgImage: image)
                    .representation(using: .png, properties: [:])
            else { throw CocoaError(.fileWriteUnknown) }
            return png
        }
    }
#endif
