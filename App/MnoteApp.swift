// mnote — GPL-3.0-or-later. A native macOS and iPadOS port of Rnote.
import SwiftUI

@main
struct MnoteApp: App {
    #if os(macOS)
    init() { SaveGuard.install() }
    #endif
    var body: some Scene {
        DocumentGroup(editor: { (document: MnoteDocument) in
            EditorWindow(document: document)
        }, makeDocument: { _, _ in
            let document = MnoteDocument()
            AppPrefs.shared.configure(document.engine, isNew: true)
            return document
        })
        .commands { MnoteCommands() }

        #if os(macOS)
        Window("Tablet Tester", id: "tablet-tester") { TabletTesterView() }

        Settings { SettingsView() }
        #endif
    }
}
