// mnote — GPL-3.0-or-later. A native macOS port of Rnote.
import SwiftUI

@main
struct MnoteApp: App {
    init() { SaveGuard.install() }
    var body: some Scene {
        DocumentGroup(editor: { (document: MnoteDocument) in
            EditorWindow(document: document)
        }, makeDocument: { _, _ in
            let document = MnoteDocument()
            AppPrefs.shared.configure(document.engine, isNew: true)
            return document
        })
        .commands { MnoteCommands() }

        Window("Tablet Tester", id: "tablet-tester") { TabletTesterView() }

        Settings { SettingsView() }
    }
}
