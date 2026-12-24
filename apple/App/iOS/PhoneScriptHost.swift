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
            let url = URL.free(in: .temporaryDirectory, named: "Untitled")
            try await DocumentViewController.createDocument(at: url)
            try await controller.show(url)
        }

        func scriptOpen(_ url: URL) async throws { try await controller.show(url) }

        func scriptSaveAs(_ url: URL) async throws {
            let document = try need()
            guard await document.save(to: url, for: .forCreating) else {
                throw CocoaError(.fileWriteUnknown)
            }
            document.session?.discard()
            try await controller.show(url)
        }

        func scriptSave() async throws {
            try await controller.performSave()
            try await Task.sleep(for: .milliseconds(300))
        }

        // What the system's back button does.
        func scriptClose() async throws { await controller.closeCurrent() }

        func scriptQuit() { exit(0) }

        func scriptActivate() {
            guard let document = controller.mnoteDocument else { return }
            Task { await document.checkExternalChange() }
        }

        var windowSummary: String { "scenes=\(UIApplication.shared.connectedScenes.count)" }
        func scriptNewTab() {}
        // `simctl io screenshot` does it on the simulator.
        func scriptScreenshot() async throws -> Data { throw CocoaError(.featureUnsupported) }

        func scriptCommand(_ name: String) async throws { throw CocoaError(.featureUnsupported) }

        func scriptMove(to url: URL) async throws {
            let document = try need()
            let from = document.fileURL
            // As the Files app renames: coordinated, telling the presenters.
            await Task.detached {
                let coordinator = NSFileCoordinator()
                var error: NSError?
                coordinator.coordinate(
                    writingItemAt: from, options: .forMoving, writingItemAt: url,
                    options: .forReplacing, error: &error
                ) { source, target in
                    try? FileManager.default.moveItem(at: source, to: target)
                    coordinator.item(at: source, didMoveTo: target)
                }
            }.value
        }
    }
#endif
