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

    static func deleted(
        _ name: String, saveAgain: @escaping () -> Void, saveCopy: @escaping () -> Void,
        discard: @escaping () -> Void, cancel: @escaping () -> Void
    ) -> DocumentPrompt {
        DocumentPrompt(
            title: "“\(name)” was deleted",
            message: "Its content is still here.",
            buttons: [
                Button(title: "Save Again", action: saveAgain),
                Button(title: "Save a Copy…", action: saveCopy),
                Button(title: "Cancel", role: .cancel, action: cancel),
                Button(title: "Discard Changes", role: .destructive, action: discard),
            ])
    }

    /// Neither the file nor a draft has the ink, so the document is not closed.
    static func unsecured(
        _ name: String, reason: String, tryAgain: @escaping () -> Void,
        saveCopy: @escaping () -> Void, keepOpen: @escaping () -> Void,
        discard: (() -> Void)?
    ) -> DocumentPrompt {
        var buttons = [
            Button(title: "Try Again", action: tryAgain),
            Button(title: "Save a Copy…", action: saveCopy),
            Button(title: "Keep Open", role: .cancel, action: keepOpen),
        ]
        if let discard {
            buttons.append(Button(title: "Discard Changes", role: .destructive, action: discard))
        }
        return DocumentPrompt(
            title: "Your changes to “\(name)” could not be saved",
            message: reason + " They are only in memory until you save them.", buttons: buttons)
    }

    /// The file does not take the content: a read-only file or folder, a full disk.
    static func unwritable(
        _ name: String, reason: String, saveCopy: @escaping () -> Void,
        cancel: @escaping () -> Void
    ) -> DocumentPrompt {
        DocumentPrompt(
            title: "“\(name)” could not be saved",
            message: reason + " Save a copy somewhere else to have your changes in a file.",
            buttons: [
                Button(title: "Save a Copy…", action: saveCopy),
                Button(title: "Cancel", role: .cancel, action: cancel),
            ])
    }

    static func revert(_ name: String, revert: @escaping () -> Void) -> DocumentPrompt {
        DocumentPrompt(
            title: "Revert “\(name)” to how it was when opened?",
            message: "Changes made since then are lost.",
            buttons: [
                Button(title: "Cancel", role: .cancel, action: {}),
                Button(title: "Revert", role: .destructive, action: revert),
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
