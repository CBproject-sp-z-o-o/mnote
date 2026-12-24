#if os(iOS) && DEBUG
    import MnoteCore
    import UIKit

    final class PhoneScriptHost: ScriptHost {
        private unowned let controller: DocumentViewController

        init(controller: DocumentViewController) {
            self.controller = controller
        }

        var currentSession: DocumentSession? { controller.mnoteDocument?.session }

        private func need() throws -> MnoteUIDocument {
            guard let document = controller.mnoteDocument else {
                throw CocoaError(.featureUnsupported)
            }
            return document
        }

        func scriptNew() async throws {
            let url = URL.temporaryDirectory.appending(path: "Untitled \(UUID().uuidString).rnote")
            try await DocumentViewController.createDocument(at: url)
            try await controller.show(url)
        }

        func scriptOpen(_ url: URL) async throws { try await controller.show(url) }

        func scriptSaveAs(_ url: URL) async throws {
            let document = try need()
            guard await document.save(to: url, for: .forCreating) else {
                throw CocoaError(.fileWriteUnknown)
            }
            try await controller.show(url)
        }

        func scriptSave() async throws {
            let document = try need()
            guard await document.save(to: document.fileURL, for: .forOverwriting) else {
                throw CocoaError(.fileWriteUnknown)
            }
        }

        func scriptClose() async throws {
            await controller.closeCurrent()
            controller.hideEditor()
        }

        func scriptQuit() { exit(0) }

        func scriptActivate() { controller.mnoteDocument?.checkExternalChange() }

        var windowSummary: String { "scenes=\(UIApplication.shared.connectedScenes.count)" }
        func scriptNewTab() {}
        func scriptScreenshot(_ url: URL) throws { throw CocoaError(.featureUnsupported) }

        func scriptChoose(_ choice: SaveChoice, copy: URL?) async throws {
            try await controller.resolve(choice, copyURL: copy)
        }
    }
#endif
