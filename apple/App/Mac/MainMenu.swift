#if os(macOS)
    import AppKit

    /// The menu bar. Actions go down the responder chain, so AppKit enables them itself.
    enum MainMenu {
        static func make() -> NSMenu {
            let main = NSMenu()

            func menu(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
                let submenu = NSMenu(title: title)
                submenu.items = items
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.submenu = submenu
                main.addItem(item)
                return submenu
            }
            func item(
                _ title: String, _ action: String?, _ key: String = "",
                _ modifiers: NSEvent.ModifierFlags = .command
            ) -> NSMenuItem {
                let item = NSMenuItem(
                    title: title, action: action.map { Selector($0) }, keyEquivalent: key)
                item.keyEquivalentModifierMask = modifiers
                return item
            }
            var line: NSMenuItem { .separator() }

            _ = menu(
                "mnote",
                [
                    item("About mnote", "orderFrontStandardAboutPanel:"), line,
                    item("Settings…", "showSettings:", ","), line,
                    item("Hide mnote", "hide:", "h"),
                    item("Hide Others", "hideOtherApplications:", "h", [.command, .option]),
                    item("Show All", "unhideAllApplications:"), line,
                    item("Quit mnote", "terminate:", "q"),
                ])

            let recent = item("Open Recent", nil)
            recent.submenu = NSMenu(title: "Open Recent")
            recent.submenu?.addItem(item("Clear Menu", "clearRecentDocuments:"))
            _ = menu(
                "File",
                [
                    item("New", "newDocument:", "n"),
                    item("New Tab", "newWindowForTab:", "t"),
                    item("Open…", "openDocument:", "o"),
                    recent, line,
                    item("Close", "performClose:", "w"),
                    item("Save…", "saveDocument:", "s"),
                    item("Duplicate", "duplicateDocument:", "s", [.command, .shift]),
                    item("Save As…", "saveDocumentAs:", "s", [.command, .option, .shift]),
                    item("Rename…", "renameDocument:"),
                    item("Move To…", "moveDocument:"),
                    item("Revert to Saved", "revertDocumentToSaved:"),
                ])
            _ = menu(
                "Edit",
                [
                    item("Undo", "undo:", "z"),
                    item("Redo", "redo:", "z", [.command, .shift]), line,
                    item("Cut", "cut:", "x"), item("Copy", "copy:", "c"),
                    item("Paste", "paste:", "v"), item("Select All", "selectAll:", "a"),
                ])
            _ = menu(
                "Document",
                [
                    item("Use as Default for New Documents", "useAsDefault:"),
                    item("Reset Default Settings", "resetDefaults:"),
                ])
            _ = menu(
                "View",
                [
                    item("Show Toolbar", "toggleToolbarShown:", "t", [.command, .option]),
                    item("Enter Full Screen", "toggleFullScreen:", "f", [.command, .control]),
                ])
            NSApp.windowsMenu = menu(
                "Window",
                [
                    item("Minimize", "performMiniaturize:", "m"), item("Zoom", "performZoom:"), line,
                    item("Bring All to Front", "arrangeInFront:"),
                ])
            NSApp.helpMenu = menu("Help", [])
            return main
        }
    }
#endif
