#if os(iOS) && DEBUG
    import MnoteCore
    import UIKit

    final class PhoneScriptHost: ScriptHost {
        private unowned let controller: DocumentViewController
        private var second: MnoteUIDocument?

        init(controller: DocumentViewController) {
            self.controller = controller
        }

        var currentSession: DocumentSession? { controller.mnoteDocument?.session }
        var allSessions: [DocumentSession] {
            [currentSession, second?.session].compactMap { $0 }
        }

        // second open <path> | draw <n> | save | report
        func scriptSecond(_ args: [String]) async throws -> String? {
            if args.first == "open" {
                let document = MnoteUIDocument(fileURL: Testing.url(args[1]))
                guard await document.open() else { throw CocoaError(.fileReadCorruptFile) }
                try document.makeSession()
                second = document
                return nil
            }
            // window <path> <other>: a window of its own, as from the system, is asked for a file.
            if args.first == "window" {
                let before = DocumentViewController.windows
                UIApplication.shared.activateSceneSession(
                    for: UISceneSessionActivationRequest())
                var new: DocumentViewController?
                for _ in 0..<100 where new?.view.window == nil {
                    try await Task.sleep(for: .milliseconds(100))
                    new = DocumentViewController.windows.first { !before.contains($0) }
                }
                guard let new else { throw CocoaError(.featureUnsupported) }
                try await Task.sleep(for: .seconds(2))
                new.openFromOutside(Testing.url(args[1]))
                try await Task.sleep(for: .seconds(4))
                let others = DocumentViewController.windows.filter {
                    !before.contains($0) && $0.view.window?.windowScene != nil
                }
                // The system may keep the window: it then has to work like any other.
                var then = "closed"
                if let left = others.first, args.count > 2 {
                    let document = try await left.show(Testing.url(args[2]))
                    then = document.localizedName
                }
                return "scenes=\(UIApplication.shared.connectedScenes.count) "
                    + "sessions=\(UIApplication.shared.openSessions.count) "
                    + "then=\(then) "
                    + others.map {
                        "other(document=\($0.mnoteDocument != nil) "
                            + "presented=\($0.view.window?.rootViewController?.presentedViewController.map { String(describing: type(of: $0)) } ?? "none"))"
                    }.joined()
            }
            // show <path>: another window asks for a file.
            if args.first == "show" {
                let window = DocumentViewController()
                window.loadViewIfNeeded()
                do {
                    let document = try await window.show(Testing.url(args[1]))
                    let shared = document === controller.mnoteDocument
                    return shared ? "opened shared" : "opened another instance"
                } catch is CancellationError {
                    return "brought the open one forward"
                }
            }
            guard let second, let session = second.session else {
                throw CocoaError(.featureUnsupported)
            }
            switch args.first {
            case "draw": Testing.drawStrokes(Int(args[1]) ?? 1, in: session)
            case "save": _ = await second.save(to: second.fileURL, for: .forOverwriting)
            case "report": return await Testing.describe(session)
            default: throw CocoaError(.featureUnsupported)
            }
            return nil
        }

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
            // Nothing of the old document is written any more.
            document.session?.holdWrites(true)
            // The document has the new name now; opened afresh, as by a person.
            await controller.closeCurrent()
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

        func scriptCommand(_ name: String) async throws {
            switch name {
            case "revert": try await need().revert()
            case "duplicate": try await controller.duplicate()
            default: throw CocoaError(.featureUnsupported)
            }
        }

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
