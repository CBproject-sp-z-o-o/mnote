import Foundation
import MnoteCore

/// A question about a document. Both shells show these, and scripted tests press their buttons.
struct DocumentPrompt {
    enum Role { case normal, cancel, destructive }
    struct Button {
        let title: String
        var role: Role = .normal
        let action: () -> Void
    }
    let title: String
    let message: String
    let buttons: [Button]

    static func olderFile(
        _ origin: FileOrigin, upgrade: @escaping () -> Void, saveCopy: @escaping () -> Void,
        discard: (() -> Void)?, cancel: @escaping () -> Void
    ) -> DocumentPrompt {
        let title: String
        let message: String
        if case .olderRnote(let version) = origin {
            title = "This document was made with rnote \(version)"
            message =
                "Saving in the current format means rnote \(version) may show it wrongly. "
                + "A backup of the original is kept."
        } else {
            title = "Save this document as a new .rnote file"
            message = "The original file is not changed."
        }
        var buttons: [Button] = []
        for option in SaveChoice.options(for: origin) {
            switch option {
            case .upgradeKeepingBackup:
                buttons.append(Button(title: "Save as 0.15", action: upgrade))
            case .saveCopy: buttons.append(Button(title: "Save a Copy…", action: saveCopy))
            // M3: the 0.14 export makes this an option.
            case .keepOlderFormat: break
            }
        }
        buttons.append(Button(title: "Cancel", role: .cancel, action: cancel))
        if let discard {
            buttons.append(Button(title: "Discard Changes", role: .destructive, action: discard))
        }
        return DocumentPrompt(title: title, message: message, buttons: buttons)
    }

    static func conflict(
        _ name: String, keepMine: @escaping () -> Void, reload: @escaping () -> Void,
        saveCopy: @escaping () -> Void, cancel: @escaping () -> Void
    ) -> DocumentPrompt {
        DocumentPrompt(
            title: "“\(name)” was changed by another application",
            message: "You also have unsaved changes.",
            buttons: [
                Button(title: "Keep Mine", action: keepMine),
                Button(title: "Reload", role: .destructive, action: reload),
                Button(title: "Save a Copy…", action: saveCopy),
                Button(title: "Cancel", role: .cancel, action: cancel),
            ])
    }

    static func large(
        _ name: String, memory: String, open: @escaping () -> Void, cancel: @escaping () -> Void
    ) -> DocumentPrompt {
        DocumentPrompt(
            title: "Open “\(name)” anyway?",
            message: "This document needs \(memory) of memory. The app may be closed by the "
                + "system if there is not enough.",
            buttons: [
                Button(title: "Open Anyway", action: open),
                Button(title: "Cancel", role: .cancel, action: cancel),
            ])
    }

    static func untitled(
        _ name: String, save: @escaping () -> Void, delete: @escaping () -> Void,
        cancel: @escaping () -> Void
    ) -> DocumentPrompt {
        DocumentPrompt(
            title: "Do you want to keep “\(name)”?",
            message: "Your changes are lost if you delete it.",
            buttons: [
                Button(title: "Save…", action: save),
                Button(title: "Cancel", role: .cancel, action: cancel),
                Button(title: "Delete", role: .destructive, action: delete),
            ])
    }
}
