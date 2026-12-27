import AppKit
import SwiftUI

@main
enum Main {
    @MainActor static let delegate = AppDelegate()

    @MainActor
    static func main() {
        let app = NSApplication.shared
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var settings: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Preference.register()
        NSApp.mainMenu = MainMenu.build()
        LocalCopies.shared.tidy()
        let environment = ProcessInfo.processInfo.environment
        PhoneStore.shared.start(demo: environment["PHONDER_DEMO"])
        let browser = Browser.openWindow()
        NSApp.activate(ignoringOtherApps: true)
        QuickLook.shared.warmUp()
        if let report = environment["PHONDER_SELFTEST"] {
            Task { await SelfTest(browser, output: URL(fileURLWithPath: report, isDirectory: true)).run() }
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        Task { await Clipboard.makeReady() }
    }

    func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows visible: Bool) -> Bool {
        if !visible { Browser.openWindow() }
        return true
    }

    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard !TransferCenter.shared.active.isEmpty, Problems.log == nil else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "Files are still being copied."
        alert.informativeText = "If you quit now, the copy stops and unfinished files are left out."
        alert.addButton(withTitle: "Keep Copying")
        alert.addButton(withTitle: "Quit Anyway")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        TransferCenter.shared.stopAll()
        // Gives the engine time to remove what it had only partly copied.
        Task {
            for _ in 0..<30 where !TransferCenter.shared.active.isEmpty {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            app.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    @objc func newWindow(_ sender: Any?) { Browser.openWindow(at: Browser.front?.folder) }

    @objc func showTransfers(_ sender: Any?) { TransferCenter.shared.showWindow() }

    @objc func showSettings(_ sender: Any?) {
        if settings == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView()))
            window.title = "Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.center()
            settings = window
        }
        settings?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func openWebsite(_ sender: Any?) {
        NSWorkspace.shared.open(URL(string: "https://github.com/aman-a-k/phonder")!)
    }
}

/// The menu bar, with Finder's names and shortcuts.
@MainActor
enum MainMenu {
    private static func item(
        _ title: String, _ action: Selector?, _ key: String = "", _ modifiers: NSEvent.ModifierFlags = .command, tag: Int = 0
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.tag = tag
        return item
    }

    private static func menu(_ title: String, _ items: [NSMenuItem?]) -> NSMenuItem {
        let menu = NSMenu(title: title)
        for item in items { menu.addItem(item ?? .separator()) }
        let holder = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        holder.submenu = menu
        return holder
    }

    static func build() -> NSMenu {
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        let delete = "\u{8}"
        /// A second shortcut for something that is already in the menu.
        func also(_ action: Selector, _ key: String, _ modifiers: NSEvent.ModifierFlags) -> NSMenuItem {
            let extra = item("", action, key, modifiers)
            extra.isHidden = true
            extra.allowsKeyEquivalentWhenHidden = true
            return extra
        }
        let services = menu("Services", [])
        NSApp.servicesMenu = services.submenu

        let sort = menu("Sort By", SortKey.allCases.map { key in
            let entry = item(key.title, #selector(Browser.changeSort))
            entry.representedObject = key.rawValue
            // Finder's numbers. It has none for the date created.
            if let digit = [SortKey.name: "1", .kind: "2", .modified: "5", .size: "6"][key] {
                entry.keyEquivalent = digit
                entry.keyEquivalentModifierMask = [.command, .option, .control]
            }
            return entry
        })
        let group = menu("Group By", GroupKey.allCases.map { key in
            let entry = item(key.title, #selector(Browser.changeGroup), key.digit, [.command, .control])
            entry.representedObject = key.rawValue
            return entry
        })
        let window = menu("Window", [
            item("Minimize", #selector(NSWindow.performMiniaturize), "m"),
            item("Zoom", #selector(NSWindow.performZoom)),
            nil,
            item("Copy Progress", #selector(AppDelegate.showTransfers), "0", [.command, .option]),
            nil,
            item("Bring All to Front", #selector(NSApplication.arrangeInFront)),
        ])
        NSApp.windowsMenu = window.submenu
        let help = menu("Help", [item("Phonder on GitHub", #selector(AppDelegate.openWebsite))])
        NSApp.helpMenu = help.submenu

        let main = NSMenu()
        for entry in [
            menu("Phonder", [
                item("About Phonder", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
                nil,
                item("Settings…", #selector(AppDelegate.showSettings), ","),
                nil,
                services,
                nil,
                item("Hide Phonder", #selector(NSApplication.hide), "h"),
                item("Hide Others", #selector(NSApplication.hideOtherApplications), "h", [.command, .option]),
                item("Show All", #selector(NSApplication.unhideAllApplications)),
                nil,
                item("Quit Phonder", #selector(NSApplication.terminate), "q"),
            ]),
            menu("File", [
                item("New Window", #selector(AppDelegate.newWindow), "n"),
                item("New Folder", #selector(Browser.newFolder), "n", [.command, .shift]),
                item("New Tab", #selector(NSResponder.newWindowForTab(_:)), "t"),
                item("Open", #selector(Browser.openItem), "o"),
                item("Open in New Tab", #selector(Browser.openInNewTab), "o", [.command, .control]),
                item("Close Window", #selector(NSWindow.performClose), "w"),
                item("Close All", Selector(("closeAll:")), "w", [.command, .option]),
                nil,
                item("Save to Mac", #selector(Browser.saveToMac), "s"),
                item("Save to…", #selector(Browser.saveToMacAs), "s", [.command, .shift]),
                item("Share…", #selector(Browser.shareItems)),
                item("Copy Files from Mac…", #selector(Browser.addFromMac), "u"),
                nil,
                item("Get Info", #selector(Browser.getInfo), "i"),
                item("Rename", #selector(Browser.renameItem), "", []),
                item("Duplicate", #selector(Browser.duplicateItems), "d"),
                item("Quick Look", #selector(Browser.previewItems), "y"),
                item("Add to Sidebar", #selector(Browser.addToSidebar), "t", [.command, .control]),
                nil,
                item("Move to Deleted", #selector(Browser.deleteItems), delete),
                item("Put Back", #selector(Browser.putBack)),
                item("Delete Immediately…", #selector(Browser.deleteImmediately), delete, [.command, .option]),
                item("Empty Deleted…", #selector(Browser.emptyDeleted), delete, [.command, .shift]),
                item("Eject Phone", #selector(Browser.ejectPhone), "e"),
                nil,
                item("Find", #selector(Browser.find), "f"),
            ]),
            menu("Edit", [
                item("Undo", Selector(("undo:")), "z"),
                item("Redo", Selector(("redo:")), "z", [.command, .shift]),
                nil,
                item("Cut", #selector(NSText.cut), "x"),
                item("Copy", #selector(NSText.copy(_:)), "c"),
                item("Paste", #selector(NSText.paste), "v"),
                item("Move Item Here", #selector(Browser.pasteMoving), "v", [.command, .option]),
                item("Copy as Pathname", #selector(Browser.copyPath), "c", [.command, .option]),
                item("Select All", #selector(NSResponder.selectAll), "a"),
                item("Deselect All", #selector(Browser.deselectEverything), "a", [.command, .option]),
            ]),
            menu("View", ViewMode.allCases.map {
                item($0.title, #selector(Browser.changeView), "\($0.rawValue + 1)", tag: $0.rawValue)
            } + [
                nil,
                group,
                sort,
                nil,
                item("Bigger Icons", #selector(Browser.biggerIcons), "+"),
                also(#selector(Browser.biggerIcons), "=", .command),
                item("Smaller Icons", #selector(Browser.smallerIcons), "-"),
                nil,
                item("Show Preview", #selector(Browser.togglePreview), "p", [.command, .shift]),
                item("Show Path Bar", #selector(Browser.togglePathBar), "p", [.command, .option]),
                item("Show Status Bar", #selector(Browser.toggleStatusBar), "/"),
                item("Show Sidebar", #selector(NSSplitViewController.toggleSidebar), "s", [.command, .control]),
                also(#selector(NSSplitViewController.toggleSidebar), "s", [.command, .option]),
                item("Show Toolbar", #selector(NSWindow.toggleToolbarShown), "t", [.command, .option]),
                item("Show Hidden Files", #selector(Browser.toggleHidden), ".", [.command, .shift]),
                nil,
                item("Refresh", #selector(Browser.refreshFolder), "r"),
                item("Customize Toolbar…", #selector(NSWindow.runToolbarCustomizationPalette)),
                item("Enter Full Screen", #selector(NSWindow.toggleFullScreen), "f", [.command, .control]),
            ]),
            menu("Go", [
                item("Back", #selector(Browser.goBack), "["),
                item("Forward", #selector(Browser.goForward), "]"),
                item("Enclosing Folder", #selector(Browser.showEnclosing), up),
                item("Enclosing Folder in New Window", #selector(Browser.showEnclosingInNewWindow), up, [.command, .control]),
                item("Open Selected Item", #selector(Browser.openItem), down),
                nil,
                item("Overview", #selector(Browser.openOverview), "o", [.command, .option]),
                item("Phone Storage", #selector(Browser.goToStorage), "h", [.command, .shift]),
                also(#selector(Browser.goToStorage), "c", [.command, .shift]),
                item("Documents", #selector(Browser.goToFavorite), "o", [.command, .shift]),
                item("Downloads", #selector(Browser.goToFavorite), "l", [.command, .option]),
            ] + ["Camera", "Screenshots", "Pictures", "Movies", "Music", "WhatsApp"].map {
                item($0, #selector(Browser.goToFavorite))
            } + [
                nil,
                item("Go to Folder…", #selector(Browser.goToFolder), "g", [.command, .shift]),
            ]),
            window,
            help,
        ] { main.addItem(entry) }
        return main
    }
}
