#if os(macOS)
    import AppKit
    import MnoteCore
    import MnoteEngine
    import SwiftUI

    @main
    final class AppDelegate: NSObject, NSApplicationDelegate {
        private var settingsWindow: NSWindow?

        static func main() {
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            // A scripted run must not take the focus from the user.
            #if DEBUG
                app.setActivationPolicy(Testing.argument == nil ? .regular : .accessory)
            #else
                app.setActivationPolicy(.regular)
            #endif
            app.run()
            _ = delegate
        }

        func applicationWillFinishLaunching(_ notification: Notification) {
            Fonts.register()
            EngineDocument.prewarm()
            // Drafts are the one recovery mechanism, so AppKit must not restore windows as well.
            UserDefaults.standard.register(defaults: ["NSQuitAlwaysKeepsWindows": false])
            NSDocumentController.shared.autosavingDelay = 10
            NSApp.mainMenu = MainMenu.make()
        }

        func applicationDidFinishLaunching(_ notification: Notification) {
            Task {
                await Recovery.offer()
                #if DEBUG
                    if Testing.argument != nil {
                        Testing.run(MacScriptHost())
                        return
                    }
                #endif
                NSApp.activate()
                if NSDocumentController.shared.documents.isEmpty {
                    NSDocumentController.shared.newDocument(nil)
                }
            }
        }

        // Recovery first, then the empty document.
        func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool { false }

        func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
            if !hasVisibleWindows { NSDocumentController.shared.newDocument(nil) }
            return false
        }

        private var documents: [MnoteDocument] {
            NSDocumentController.shared.documents.compactMap { $0 as? MnoteDocument }
        }

        func applicationDidResignActive(_ notification: Notification) {
            for document in documents {
                // Strokes still in the engine's queue count too.
                Task {
                    do { try await document.session?.keepForQuit() } catch {
                        document.session?.errorMessage = error.localizedDescription
                    }
                }
            }
        }

        func applicationDidBecomeActive(_ notification: Notification) {
            for document in documents {
                Task { await document.checkExternalChange() }
            }
        }

        func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
            guard !documents.isEmpty else { return .terminateNow }
            Task {
                for document in documents {
                    do {
                        try await document.session?.keepForQuit()
                    } catch {
                        sender.reply(toApplicationShouldTerminate: false)
                        document.askAboutUnsecured(error)
                        return
                    }
                }
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }

        @objc func showSettings(_ sender: Any?) {
            if settingsWindow == nil {
                let window = NSWindow(
                    contentViewController: NSHostingController(rootView: NewDocumentSettingsView()))
                window.title = "New Documents"
                window.styleMask = [.titled, .closable]
                window.isReleasedWhenClosed = false
                window.setContentSize(NSSize(width: 420, height: 320))
                window.center()
                settingsWindow = window
            }
            settingsWindow?.makeKeyAndOrderFront(nil)
        }

        @objc func resetDefaults(_ sender: Any?) {
            DefaultsStore.shared.reset()
        }
    }
#endif
