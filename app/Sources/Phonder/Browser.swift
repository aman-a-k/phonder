import AppKit
import Quartz
import SwiftUI

/// A Finder-style window.
@MainActor
final class Browser: NSWindowController, NSWindowDelegate, NSMenuItemValidation, NSToolbarItemValidation,
    NSSearchFieldDelegate {
    private struct Stop {
        let folder: Node
        var search: String?
    }

    private static var open: [Browser] = []

    private let split = NSSplitViewController()
    private let sidebar = SidebarViewController()
    private let content = ContentViewController()
    private var stop: Stop?
    private var back: [Stop] = []
    private var forward: [Stop] = []
    private var results: [Node] = []
    private var loading: Task<Void, Never>?
    private(set) var mode = ViewMode(rawValue: UserDefaults.standard.integer(forKey: Preference.viewMode)) ?? .icons
    private var viewPicker: NSToolbarItemGroup?
    private var searchItem: NSSearchToolbarItem?

    var folder: Node? { stop?.folder }
    var isSearching: Bool { stop?.search != nil }
    var phone: Phone? { folder.flatMap { PhoneStore.shared.phone($0.key.phone) } }
    var fileView: FileView? { content.fileView }
    var focusTarget: NSView? { fileView?.focusTarget }
    /// Nothing while the files are covered, so that no command changes something out of sight.
    var selected: [Node] { isOverview ? [] : fileView?.selected ?? [] }
    /// Whether the storage overview covers the files.
    private(set) var isOverview = false

    var groupKey = UserDefaults.standard.string(forKey: Preference.groupKey).flatMap(GroupKey.init) ?? .none {
        didSet {
            guard groupKey != oldValue else { return }
            UserDefaults.standard.set(groupKey.rawValue, forKey: Preference.groupKey)
            refreshView()
        }
    }

    var order: Order = {
        let defaults = UserDefaults.standard
        return Order(key: defaults.string(forKey: Preference.sortKey).flatMap(SortKey.init) ?? .name,
                     ascending: defaults.bool(forKey: Preference.sortAscending))
    }() {
        didSet {
            guard order != oldValue else { return }
            UserDefaults.standard.set(order.key.rawValue, forKey: Preference.sortKey)
            UserDefaults.standard.set(order.ascending, forKey: Preference.sortAscending)
            refreshView()
        }
    }

    var iconSize: CGFloat = CGFloat(UserDefaults.standard.double(forKey: Preference.iconSize)) {
        didSet {
            UserDefaults.standard.set(Double(iconSize), forKey: Preference.iconSize)
            (fileView as? IconsViewController)?.applySize()
        }
    }

    // Opening windows

    @discardableResult
    static func openWindow(at folder: Node? = nil, tabbedWith other: Browser? = nil) -> Browser {
        let browser = Browser()
        open.append(browser)
        if let window = browser.window, let host = other?.window {
            host.addTabbedWindow(window, ordered: .above)
        } else if open.count > 1, let window = browser.window, let last = open.dropLast().last?.window {
            window.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 24, y: last.frame.maxY - 24))
        }
        browser.showWindow(nil)
        if let folder { browser.go(to: folder) } else { browser.phonesChanged() }
        return browser
    }

    /// Every folder that is on screen in some window.
    static var shownFolders: [Node] { open.flatMap { $0.fileView?.visibleFolders ?? [] } }
    static var front: Browser? { open.first { $0.window?.isMainWindow == true } ?? open.last }

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1060, height: 660),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        super.init(window: window)
        window.delegate = self
        window.isReleasedWhenClosed = false
        window.title = "Phonder"
        window.minSize = NSSize(width: 640, height: 380)
        window.tabbingIdentifier = "browser"
        window.toolbarStyle = .unified
        sidebar.browser = self
        content.browser = self
        let left = NSSplitViewItem(sidebarWithViewController: sidebar)
        left.minimumThickness = 190
        left.maximumThickness = 320
        split.addSplitViewItem(left)
        let right = NSSplitViewItem(viewController: content)
        right.minimumThickness = 400
        split.addSplitViewItem(right)
        split.splitView.autosaveName = "Browser 1"
        window.contentViewController = split
        window.setContentSize(NSSize(width: 1060, height: 660))
        window.center()
        window.setFrameAutosaveName("Browser")
        let toolbar = NSToolbar(identifier: "Browser")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true
        window.toolbar = toolbar
        content.setMode(mode)
        sidebar.reload()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(phonesChanged), name: .phonesChanged, object: nil)
        center.addObserver(self, selector: #selector(filesChanged), name: .filesChanged, object: nil)
        center.addObserver(self, selector: #selector(filesKnown), name: .filesKnown, object: nil)
        center.addObserver(self, selector: #selector(preferencesChanged), name: .preferencesChanged, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func windowWillClose(_ notification: Notification) {
        loading?.cancel()
        NotificationCenter.default.removeObserver(self)
        Self.open.removeAll { $0 === self }
    }

    // Following the phones

    @objc private func phonesChanged() {
        if let stop, PhoneStore.shared.phone(stop.folder.key.phone)?.state != .ready {
            self.stop = nil
            loading?.cancel()
        }
        let store = PhoneStore.shared
        back.removeAll { store.phone($0.folder.key.phone)?.state != .ready }
        forward.removeAll { store.phone($0.folder.key.phone)?.state != .ready }
        if stop == nil {
            if let root = store.phones.first(where: { $0.state == .ready })?.roots.first {
                go(to: root, remember: false)
            } else {
                showWelcome()
            }
        }
        sidebar.reload()
        updateStatus()
    }

    /// Shows what takes up space on a phone, and what can go.
    func showOverview(_ phone: Phone) {
        guard phone.state == .ready, let root = phone.roots.first else { return }
        if folder?.key.phone != phone.id { go(to: root) }
        isOverview = true
        content.show(OverviewView(model: .of(phone), browser: self), as: "overview-\(phone.id)")
        updateChrome()
    }

    private func leaveOverview() {
        guard isOverview else { return }
        isOverview = false
        content.showFiles()
        updateChrome()
        focusFiles()
    }

    @objc func openOverview(_ sender: Any?) {
        guard let phone = phone ?? PhoneStore.shared.phones.first(where: { $0.state == .ready }) else { return }
        showOverview(phone)
    }

    /// Goes to an item's folder and selects it there.
    func locate(_ node: Node) {
        guard let parent = node.parent else { return }
        go(to: parent)
        Task { await reveal([node.key.handle], in: parent) }
    }

    func showWelcome() {
        stop = nil
        isOverview = false
        content.showWelcome()
        updateChrome()
    }

    @objc private func filesChanged(_ notification: Notification) {
        guard let id = notification.object as? String, folder?.key.phone == id, !isSearching else { return }
        reloadVisible()
    }

    @objc private func filesKnown(_ notification: Notification) {
        if let id = notification.object as? String, folder?.key.phone == id { refreshView() }
    }

    @objc private func preferencesChanged() { refreshView() }

    private func reloadVisible() {
        guard let folders = fileView?.visibleFolders else { return }
        Task {
            for folder in folders { _ = try? await PhoneStore.shared.load(folder) }
            refreshView()
        }
    }

    // Going places

    func go(to folder: Node, remember: Bool = true) {
        visit(Stop(folder: folder), remember: remember)
    }

    private func visit(_ next: Stop, remember: Bool) {
        leaveOverview()
        if let stop, stop.folder.key == next.folder.key, stop.search == next.search { return refreshView() }
        if remember, let stop {
            back.append(stop)
            forward = []
        }
        stop = next
        loading?.cancel()
        results = []
        if next.search == nil { searchItem?.searchField.stringValue = "" }
        updateChrome()
        if next.search != nil { search() } else { list() }
    }

    private func list() {
        guard let folder else { return }
        content.showFiles()
        fileView?.display(folder, items: arrange(folder.children ?? []))
        focusFiles()
        content.setMessage(folder.children == nil ? .loading : folder.children!.isEmpty ? .text("This folder is empty.") : nil)
        updateStatus()
        let wasKnown = folder.children != nil
        loading = Task {
            do {
                try await PhoneStore.shared.load(folder)
                guard !Task.isCancelled, self.folder === folder else { return }
                if wasKnown { refreshView() } else {
                    fileView?.display(folder, items: arrange(folder.children ?? []))
                    showEmptiness()
                    updateStatus()
                }
            } catch {
                guard !Task.isCancelled, self.folder === folder else { return }
                if (error as? EngineError)?.code == "missing", !folder.isRoot {
                    let again = await PhoneStore.shared.findAgain(folder)
                    guard !Task.isCancelled, self.folder === folder else { return }
                    if let next = again ?? folder.parent { return visit(Stop(folder: next), remember: false) }
                }
                content.setMessage(.text(error.localizedDescription))
            }
        }
    }

    private func search() {
        guard let stop, let text = stop.search else { return }
        content.showFiles()
        if mode == .columns { content.setMode(.list) }
        fileView?.display(nil, items: [])
        content.setMessage(.loading)
        updateStatus()
        let top = stop.folder
        loading = Task {
            do {
                try await Engine.shared.call(
                    "search", ["phone": top.key.phone, "storage": top.key.storage, "folder": top.key.handle, "text": text]
                ) { [weak self] message in
                    guard let self, self.stop?.search == text, let found = message["found"] as? JSON else { return }
                    let parent = found.list("path").reduce(top) { above, step in
                        let node = Node(key: .init(phone: top.key.phone, storage: top.key.storage, handle: step.id("handle")),
                                        name: step.text("name"), isFolder: true, parent: above)
                        return node
                    }
                    self.results += found.list("items").map { Node($0, in: parent) }
                    self.content.setMessage(nil)
                    self.refreshView()
                }
                guard !Task.isCancelled else { return }
                if results.isEmpty { content.setMessage(.text("No results for “\(text)”")) }
            } catch {
                guard !Task.isCancelled else { return }
                content.setMessage(.text(error.localizedDescription))
            }
            loading = nil
            updateStatus()
        }
    }

    /// Column view moves to another folder by itself. This follows along.
    func adopt(_ folder: Node) {
        guard let stop, stop.search == nil, stop.folder.key != folder.key else { return }
        self.stop = Stop(folder: folder)
        content.setMessage(nil)
        updateChrome()
    }

    func arrange(_ nodes: [Node]) -> [Node] {
        let showHidden = Preference.flag(Preference.showHidden)
        let shown = nodes.filter { (showHidden || !$0.isHidden) && !PhoneStore.shared.isLeaving($0) }
        return order.sort(shown, foldersFirst: Preference.flag(Preference.foldersFirst))
    }

    var shownItems: [Node] { arrange(isSearching ? results : folder?.children ?? []) }

    /// For the self-test.
    var shownCount: Int { shownItems.count }

    private func refreshView() {
        fileView?.refresh(items: shownItems)
        if !isSearching { showEmptiness() }
        updateStatus()
    }

    private func showEmptiness() {
        guard let folder, folder.children != nil, !isOverview else { return }
        content.setMessage(shownItems.isEmpty && mode != .columns ? .text("This folder is empty.") : nil)
    }

    func focusFiles() {
        guard let focus = focusTarget, focus.window != nil else { return }
        window?.makeFirstResponder(focus)
    }

    /// Selects items that were just added, if their folder is still on screen.
    func reveal(_ handles: [UInt64], in folder: Node, rename: Bool = false) async {
        guard !handles.isEmpty else { return }
        let known = Set((folder.children ?? []).map(\.key.handle))
        if !handles.allSatisfy(known.contains), (try? await PhoneStore.shared.load(folder)) == nil { return }
        guard fileView?.visibleFolders.contains(where: { $0.key == folder.key }) == true else { return }
        refreshView()
        let new = (folder.children ?? []).filter { handles.contains($0.key.handle) }
        fileView?.select(Set(new.map(\.key)))
        if rename, let first = new.first { fileView?.beginRename(first) }
    }

    // Window furniture

    private func updateChrome() {
        guard let window else { return }
        if let stop {
            window.title = stop.search == nil ? stop.folder.name : "Searching “\(stop.folder.name)”"
        } else {
            window.title = "Phonder"
        }
        if isOverview { window.title = "Overview" }
        sidebar.highlight()
        content.path.show(folder?.trail ?? [], phone: phone)
        updateStatus()
        window.toolbar?.validateVisibleItems()
    }

    func updateStatus() {
        guard folder != nil else { return content.status.show("", sizeSlider: false) }
        let items = shownItems
        let chosen = selected
        var text = chosen.isEmpty
            ? Show.count(items.count, "item")
            : "\(chosen.count.formatted()) of \(items.count.formatted()) selected"
        if mode == .columns, !chosen.isEmpty { text = "\(Show.count(chosen.count, "item")) selected" }
        let bytes = chosen.filter { !$0.isFolder }.reduce(0) { $0 + $1.size }
        if bytes > 0 { text += " (\(Show.size(bytes)))" }
        if isSearching, loading != nil { text = "Searching… " + text }
        if let storage = folder.flatMap({ phone?.storage($0.key.storage) }) { text += ", \(Show.size(storage.free)) available" }
        content.status.show(text, sizeSlider: mode == .icons)
    }

    func selectionChanged() {
        updateStatus()
        QuickLook.shared.selectionChanged(selected, in: self)
        content.showPreview(selected.count == 1 ? selected[0] : nil)
        window?.toolbar?.validateVisibleItems()
        if mode != .columns, !isSearching {
            let one = selected.count == 1 ? selected[0] : nil
            content.path.show(one?.trail ?? folder?.trail ?? [], phone: phone)
        } else if isSearching, let one = selected.first {
            content.path.show(one.trail, phone: phone)
        }
    }

    func setMode(_ new: ViewMode) {
        leaveOverview()
        guard new != mode else { return }
        let kept = Set(selected.map(\.key))
        mode = new
        UserDefaults.standard.set(new.rawValue, forKey: Preference.viewMode)
        content.setMode(isSearching && new == .columns ? .list : new)
        viewPicker?.selectedIndex = new.rawValue
        guard folder != nil else { return }
        content.showFiles()
        fileView?.display(isSearching ? nil : folder, items: shownItems)
        if !kept.isEmpty { fileView?.select(kept) }
        focusFiles()
        showEmptiness()
        updateStatus()
    }

    // Keys

    /// Keys that work the same in every view. Returns whether the key was used.
    func handleKey(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
        switch event.keyCode {
        case 49: // space
            QuickLook.shared.toggle(selected, in: self)
        case 36, 76: // return, enter
            guard selected.count == 1 else { return true }
            renameItem(nil)
        default:
            return false
        }
        return true
    }

    // Quick Look. Without these, the panel opens but has nothing to show.

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        QuickLook.shared.takeControl(of: panel, for: self)
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        QuickLook.shared.giveUpControl(of: panel)
    }

    // Undo

    /// Files have their own history, so that ⌘Z never undoes typing and a move together.
    private let undo: UndoManager = {
        let manager = UndoManager()
        // Otherwise commands that finish close together would be undone as one.
        manager.groupsByEvent = false
        return manager
    }()
    private let textUndo = UndoManager()
    /// For the self-test.
    var undoManagerForTest: UndoManager { undo }

    func windowWillReturnUndoManager(_ window: NSWindow) -> UndoManager? {
        window.firstResponder is NSText ? textUndo : undo
    }

    /// Adds one step to what ⌘Z takes back.
    private func canUndo(_ name: String, _ action: @escaping (Browser) -> Void) {
        // While undoing, the manager groups this by itself and keeps it for Redo.
        let isNew = !undo.isUndoing && !undo.isRedoing
        if isNew { undo.beginUndoGrouping() }
        undo.registerUndo(withTarget: self, handler: action)
        undo.setActionName(name)
        if isNew { undo.endUndoGrouping() }
    }

    /// Items that were moved, and where each one has to go to take that back.
    private final class Moved {
        var steps: [(item: DraggedItem, origin: Node.Key)] = []
        /// Runs until `steps` is known.
        var work: Task<Void, Never>?
    }

    /// Lets Undo put moved items back where they came from.
    func canUndoMove(of items: [DraggedItem], now handles: [UInt64], in folder: Node, as name: String = "Move") {
        // After a partial move it isn't certain which item is which.
        guard !handles.isEmpty, handles.count == items.count, Set(items.map(\.key.phone)) == [folder.key.phone] else { return }
        let moved = Moved()
        moved.steps = Self.steps(items, handles, in: folder.key)
        canTakeBack(moved, name)
    }

    private static func steps(
        _ items: [DraggedItem], _ handles: [UInt64], in folder: Node.Key
    ) -> [(item: DraggedItem, origin: Node.Key)] {
        zip(items, handles).compactMap { item, handle in
            guard let origin = item.parent else { return nil }
            let key = Node.Key(phone: folder.phone, storage: folder.storage, handle: handle)
            return (DraggedItem(key: key, parent: folder, name: item.name, isFolder: item.isFolder), origin)
        }
    }

    private func canTakeBack(_ moved: Moved, _ name: String) {
        canUndo(name) { browser in
            // Registered now, not when the move is done, so that it counts as Redo.
            let reverse = Moved()
            browser.canTakeBack(reverse, name)
            reverse.work = Task {
                await moved.work?.value
                for (origin, group) in Dictionary(grouping: moved.steps, by: \.origin) {
                    let items = group.map(\.item)
                    let place = Node(key: origin, name: "its old place", isFolder: true, parent: nil)
                    let handles = await FileActions.relocate(items, to: place, copy: false)
                    guard handles.count == items.count else { continue }
                    await FileActions.restoreNames(items, handles, in: place)
                    reverse.steps += Self.steps(items, handles, in: origin)
                }
                browser.reloadVisible()
            }
        }
    }

    // Commands

    /// Command opens folders in a new tab. Option replaces this window.
    func doubleClicked() {
        let nodes = selected
        if NSEvent.modifierFlags.contains(.command), nodes.contains(where: \.isFolder) { return openInNewTab(nil) }
        openSelection()
    }

    func openSelection() {
        let nodes = selected
        if nodes.count == 1, nodes[0].isFolder { return go(to: nodes[0]) }
        for folder in nodes.filter(\.isFolder).prefix(8) { Browser.openWindow(at: folder, tabbedWith: self) }
        Opener.shared.open(nodes)
    }

    func rename(_ node: Node, to name: String) {
        let old = node.name
        let isNew = !undo.isUndoing && !undo.isRedoing
        if !isNew { canUndo("Rename") { $0.rename(node, to: old) } }
        Task {
            if await FileActions.rename(node, to: name), isNew {
                canUndo("Rename") { $0.rename(node, to: old) }
            }
            if let parent = node.parent { _ = try? await PhoneStore.shared.load(parent) }
            refreshView()
        }
    }

    private var destination: Node? { isSearching || isOverview ? nil : fileView?.activeFolder }

    @objc func openItem(_ sender: Any?) { openSelection() }

    @objc func openInNewTab(_ sender: Any?) {
        for folder in selected.filter(\.isFolder) { Browser.openWindow(at: folder, tabbedWith: self) }
    }

    @objc func showEnclosing(_ sender: Any?) {
        if isSearching, let one = selected.first, let parent = one.parent {
            go(to: parent)
            Task { await reveal([one.key.handle], in: parent) }
        } else if let folder, let parent = folder.parent {
            go(to: parent)
            Task { await reveal([folder.key.handle], in: parent) }
        }
    }

    @objc func showEnclosingInNewWindow(_ sender: Any?) {
        if let parent = folder?.parent { Browser.openWindow(at: parent) }
    }

    @objc func goToStorage(_ sender: Any?) {
        if let root = (phone ?? PhoneStore.shared.phones.first)?.roots.first { go(to: root) }
    }

    @objc func goToFolder(_ sender: Any?) {
        guard let window, let phone, let first = phone.roots.first else { return }
        let alert = NSAlert()
        alert.messageText = "Go to the folder:"
        let field = NSTextField(string: "")
        field.placeholderString = "/sdcard/DCIM/Camera"
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Go")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .alertFirstButtonReturn else { return }
            let path = field.stringValue.trimmingCharacters(in: .whitespaces)
            Task { await self?.go(toPath: path, on: phone, default: first) }
        }
    }

    func go(toPath path: String, on phone: Phone, default first: Node) async {
        var root = first
        var rest = path
        let prefixes = [("/sdcard", first), ("/storage/emulated/0", first)] + phone.roots.map { ("/\($0.name)", $0) }
        for (prefix, node) in prefixes where rest == prefix || rest.hasPrefix(prefix + "/") {
            root = node
            rest.removeFirst(prefix.count)
            break
        }
        if let found = await PhoneStore.shared.resolve(rest, from: root) {
            go(to: found)
        } else {
            Problems.alert("The folder can’t be found.", "There is no folder “\(path)” on \(phone.name).")
        }
    }

    @objc func copyPath(_ sender: Any?) {
        let nodes = selected.isEmpty ? [folder].compactMap { $0 } : selected
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(nodes.map(\.path).joined(separator: "\n"), forType: .string)
    }

    @objc func deselectEverything(_ sender: Any?) { fileView?.select([]) }

    @objc func biggerIcons(_ sender: Any?) { content.setIconSize(min(256, iconSize + 16)) }

    @objc func smallerIcons(_ sender: Any?) { content.setIconSize(max(32, iconSize - 16)) }

    @objc func togglePreview(_ sender: Any?) {
        flip(Preference.showPreview)
        content.updateBars()
        content.showPreview(selected.count == 1 ? selected[0] : nil)
    }

    @objc func goBack(_ sender: Any?) {
        if isOverview { return leaveOverview() }
        guard let last = back.popLast() else { return }
        if let stop { forward.append(stop) }
        travel(last)
    }

    @objc func goForward(_ sender: Any?) {
        guard let next = forward.popLast() else { return }
        if let stop { back.append(stop) }
        travel(next)
    }

    private func travel(_ next: Stop) {
        searchItem?.searchField.stringValue = next.search ?? ""
        if next.search == nil, mode == .columns { content.setMode(.columns) }
        visit(next, remember: false)
    }

    @objc func goToFavorite(_ sender: NSMenuItem) {
        guard let phone = phone ?? PhoneStore.shared.phones.first,
              let favorite = phone.favorites.first(where: { $0.title == sender.title }) else { return }
        go(to: favorite.node)
    }

    @objc func newFolder(_ sender: Any?) {
        guard let folder = destination else { return }
        Task {
            guard let handle = await FileActions.newFolder(in: folder) else { return }
            await reveal([handle], in: folder, rename: true)
        }
    }

    @objc func renameItem(_ sender: Any?) {
        guard selected.count == 1, let node = selected.first, !node.isRoot else { return }
        fileView?.beginRename(node)
    }

    @objc func duplicateItems(_ sender: Any?) {
        guard let folder = selected.first?.parent else { return }
        let items = selected.map(DraggedItem.init)
        Task { await reveal(await FileActions.duplicate(items, in: folder), in: folder) }
    }

    /// Moves the selection to the Deleted folder at once. What is in there already is deleted for good.
    @objc func deleteItems(_ sender: Any?) {
        let nodes = FileActions.topmost(selected).filter { !$0.isRoot }
        guard !nodes.isEmpty else { return }
        if nodes.contains(where: Deleted.holds) { return deleteImmediately(sender) }
        // The items leave the window right away. Any that couldn't be moved come back.
        let gone = Set(nodes.map(\.key))
        let items = nodes.map(DraggedItem.init)
        let next = neighbour(of: nodes)
        results.removeAll { gone.contains($0.key) }
        PhoneStore.shared.startLeaving(items)
        if let next { fileView?.select([next.key]) } else { selectionChanged() }
        Task {
            let handles = await Deleted.add(nodes)
            PhoneStore.shared.stopLeaving(items, gone: handles.count == nodes.count ? gone : [])
            if handles.count < nodes.count { if isSearching { search() } else { reloadVisible() } }
            let root = nodes[0].trail[0]
            if nodes.allSatisfy({ $0.key.storage == root.key.storage }),
               let folder = root.children?.first(where: Deleted.isFolder) {
                canUndoMove(of: items, now: handles, in: folder, as: "Move to Deleted")
            }
        }
    }

    /// What to select after these are gone: the next item, or else the one before.
    private func neighbour(of nodes: [Node]) -> Node? {
        let gone = Set(nodes.map(\.key))
        var items = isSearching ? shownItems : arrange(nodes.last?.parent?.children ?? [])
        if mode == .icons || mode == .list { items = groupKey.split(items).flatMap(\.nodes) }
        guard let last = items.lastIndex(where: { gone.contains($0.key) }) else { return nil }
        return items[(last + 1)...].first ?? items[..<last].last { !gone.contains($0.key) }
    }

    @objc func putBack(_ sender: Any?) {
        let nodes = selected
        Task {
            await Deleted.putBack(nodes)
            reloadVisible()
        }
    }

    @objc func emptyDeleted(_ sender: Any?) {
        guard let phone = phone ?? PhoneStore.shared.phones.first else { return }
        Task {
            // Steps that would bring back what is now gone can't work any more.
            if await Deleted.empty(phone) { undo.removeAllActions() }
            reloadVisible()
        }
    }

    /// Finder's Option-Command-Delete.
    @objc func deleteImmediately(_ sender: Any?) {
        let nodes = selected
        guard !nodes.isEmpty, FileActions.confirmDelete(nodes) else { return }
        let next = neighbour(of: nodes)
        Task {
            let gone = await FileActions.delete(nodes)
            results.removeAll { gone.contains($0.key) }
            refreshView()
        }
        if let next { DispatchQueue.main.async { self.fileView?.select([next.key]) } }
    }

    @objc func saveToMac(_ sender: Any?) {
        let nodes = selected
        Task {
            let saved = await FileActions.save(nodes, to: Preference.destination)
            if !saved.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(saved) }
        }
    }

    @objc func saveToMacAs(_ sender: Any?) {
        let nodes = selected
        guard !nodes.isEmpty, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Copy Here"
        panel.message = "Choose where to put \(nodes.count == 1 ? "“\(nodes[0].name)”" : Show.count(nodes.count, "item"))."
        panel.directoryURL = Preference.destination
        panel.beginSheetModal(for: window) { answer in
            guard answer == .OK, let url = panel.url else { return }
            Task {
                let saved = await FileActions.save(nodes, to: url)
                if !saved.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(saved) }
            }
        }
    }

    @objc func addFromMac(_ sender: Any?) {
        guard let folder = destination, let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Copy to Phone"
        panel.message = "Choose files and folders to copy to “\(folder.name)”."
        panel.beginSheetModal(for: window) { [weak self] answer in
            guard answer == .OK else { return }
            let urls = panel.urls
            Task { await self?.reveal(await FileActions.add(urls, to: folder), in: folder) }
        }
    }

    @objc func copy(_ sender: Any?) {
        let nodes = selected
        if !nodes.isEmpty { Clipboard.put(nodes) }
    }

    /// Opens macOS's share menu, with WhatsApp, Mail, AirDrop and so on.
    @objc func shareItems(_ sender: Any?) {
        let nodes = selected
        guard !nodes.isEmpty else { return }
        Task {
            let urls = await Handover.bring(nodes)
            guard !urls.isEmpty, let view = focusTarget, view.window != nil else { return }
            let icon = QuickLook.shared.icon(of: nodes[0], in: self)
            NSSharingServicePicker(items: urls).show(
                relativeTo: (icon ?? view).bounds.intersection((icon ?? view).visibleRect), of: icon ?? view, preferredEdge: .maxY)
        }
    }

    @objc func paste(_ sender: Any?) {
        guard let folder = destination else { return }
        Drop.take(.general, into: folder, copy: true, browser: self)
    }

    /// Finder's Option-Command-V.
    @objc func pasteMoving(_ sender: Any?) {
        guard let folder = destination else { return }
        Drop.take(.general, into: folder, copy: false, browser: self)
    }

    @objc func getInfo(_ sender: Any?) {
        let nodes = selected.isEmpty ? [folder].compactMap { $0 } : selected
        nodes.prefix(10).forEach(InfoWindow.show)
    }

    @objc func previewItems(_ sender: Any?) { QuickLook.shared.toggle(selected, in: self) }

    @objc func addToSidebar(_ sender: Any?) {
        for node in selected.isEmpty ? [folder].compactMap({ $0 }) : selected where node.isFolder {
            PhoneStore.shared.addFavorite(node)
        }
    }

    @objc func refreshFolder(_ sender: Any?) {
        guard !isSearching else { return search() }
        reloadVisible()
        if let phone { Task { await PhoneStore.shared.refreshStorages(phone.id) } }
    }

    @objc func ejectPhone(_ sender: Any?) {
        if let phone { PhoneStore.shared.eject(phone) }
    }

    @objc func changeView(_ sender: Any?) {
        let index = (sender as? NSToolbarItemGroup)?.selectedIndex ?? (sender as? NSMenuItem)?.tag ?? 0
        if let mode = ViewMode(rawValue: index) { setMode(mode) }
    }

    @objc func changeSort(_ sender: NSMenuItem) {
        guard let key = (sender.representedObject as? String).flatMap(SortKey.init) else { return }
        order = Order(key: key, ascending: key == order.key ? !order.ascending : key.startsAscending)
    }

    @objc func changeGroup(_ sender: NSMenuItem) {
        if let key = (sender.representedObject as? String).flatMap(GroupKey.init) { groupKey = key }
    }

    private func flip(_ key: String) {
        UserDefaults.standard.set(!Preference.flag(key), forKey: key)
        NotificationCenter.default.post(name: .preferencesChanged, object: nil)
    }

    @objc func toggleHidden(_ sender: Any?) { flip(Preference.showHidden) }

    @objc func togglePathBar(_ sender: Any?) {
        flip(Preference.showPathBar)
        content.updateBars()
    }

    @objc func toggleStatusBar(_ sender: Any?) {
        flip(Preference.showStatusBar)
        content.updateBars()
    }

    @objc func find(_ sender: Any?) { searchItem?.beginSearchInteraction() }

    override func newWindowForTab(_ sender: Any?) { Browser.openWindow(at: folder, tabbedWith: self) }

    @objc func showTransfers(_ sender: Any?) { TransferCenter.shared.showWindow() }

    @objc func searchChanged(_ sender: NSSearchField) {
        let text = sender.stringValue.trimmingCharacters(in: .whitespaces)
        guard let stop else { return }
        if text.isEmpty {
            guard stop.search != nil else { return }
            content.setMode(mode)
            // Leaving a search isn't a step in the history.
            if let last = back.last, last.folder.key == stop.folder.key, last.search == nil { back.removeLast() }
            visit(Stop(folder: stop.folder), remember: false)
        } else {
            visit(Stop(folder: stop.folder, search: text), remember: stop.search == nil)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(changeView): item.state = item.tag == mode.rawValue ? .on : .off
        case #selector(changeGroup): item.state = item.representedObject as? String == groupKey.rawValue ? .on : .off
        case #selector(changeSort): item.state = item.representedObject as? String == order.key.rawValue ? .on : .off
        case #selector(toggleHidden): item.title = Preference.flag(Preference.showHidden) ? "Hide Hidden Files" : "Show Hidden Files"
        case #selector(togglePathBar): item.title = Preference.flag(Preference.showPathBar) ? "Hide Path Bar" : "Show Path Bar"
        case #selector(togglePreview): item.title = Preference.flag(Preference.showPreview) ? "Hide Preview" : "Show Preview"
        case #selector(toggleStatusBar): item.title = Preference.flag(Preference.showStatusBar) ? "Hide Status Bar" : "Show Status Bar"
        case #selector(deleteItems):
            item.title = selected.contains(where: Deleted.holds) ? "Delete Immediately…" : "Move to Deleted"
        case #selector(goToFavorite):
            return (phone ?? PhoneStore.shared.phones.first)?.favorites.contains { $0.title == item.title } ?? false
        default: break
        }
        return can(item.action)
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool { can(item.action) }

    private func can(_ action: Selector?) -> Bool {
        let nodes = selected
        let writable = destination.map(Drop.isWritable) ?? false
        switch action {
        case #selector(goBack): return isOverview || !back.isEmpty
        case #selector(goForward): return !forward.isEmpty
        case #selector(showEnclosing): return isSearching ? !nodes.isEmpty : folder?.parent != nil
        case #selector(newFolder), #selector(addFromMac): return writable
        case #selector(paste):
            return writable && NSPasteboard.general.availableType(from: Drop.types) != nil
        case #selector(pasteMoving):
            return writable && NSPasteboard.general.availableType(from: [.phoneItem]) != nil
        case #selector(renameItem): return nodes.count == 1
        case #selector(openOverview): return phone != nil
        case #selector(shareItems): return !nodes.isEmpty
        case #selector(putBack): return !nodes.isEmpty && nodes.allSatisfy(Deleted.isTopItem)
        case #selector(emptyDeleted): return PhoneStore.shared.phones.contains { $0.state == .ready }
        case #selector(openInNewTab): return nodes.contains(where: \.isFolder)
        case #selector(previewItems): return nodes.contains { !$0.isFolder }
        case #selector(biggerIcons), #selector(smallerIcons): return folder != nil && mode == .icons
        case #selector(showEnclosingInNewWindow): return folder?.parent != nil
        case #selector(goToStorage): return PhoneStore.shared.phones.first?.roots.isEmpty == false
        case #selector(openItem), #selector(duplicateItems), #selector(deleteItems), #selector(deleteImmediately), #selector(saveToMac),
             #selector(saveToMacAs), #selector(copy(_:)), #selector(deselectEverything):
            return !nodes.isEmpty
        case #selector(getInfo), #selector(refreshFolder), #selector(ejectPhone), #selector(addToSidebar), #selector(find),
             #selector(goToFolder), #selector(copyPath):
            return folder != nil
        default: return true
        }
    }

    // Menus

    func contextMenu() -> NSMenu {
        let menu = NSMenu()
        func add(_ title: String, _ action: Selector) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        let nodes = selected
        if nodes.isEmpty {
            if let folder, Deleted.holds(folder) {
                add("Empty Deleted…", #selector(emptyDeleted))
                menu.addItem(.separator())
            }
            add("New Folder", #selector(newFolder))
            add("Copy Files from Mac…", #selector(addFromMac))
            menu.addItem(.separator())
            add("Paste", #selector(paste))
            menu.addItem(.separator())
            add("Get Info", #selector(getInfo))
            menu.addItem(.separator())
            let sort = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
            sort.submenu = sortMenu()
            menu.addItem(sort)
            menu.addItem(groupItem())
            return menu
        }
        add("Open", #selector(openItem))
        if nodes.contains(where: \.isFolder) { add("Open in New Tab", #selector(openInNewTab)) }
        if nodes.count == 1, !nodes[0].isFolder { menu.addItem(openWith(nodes[0])) }
        if isSearching { add("Show in Enclosing Folder", #selector(showEnclosing)) }
        menu.addItem(.separator())
        add("Save to “\(FileManager.default.displayName(atPath: Preference.destination.path))”", #selector(saveToMac))
        add("Save to…", #selector(saveToMacAs))
        add("Share…", #selector(shareItems))
        menu.addItem(.separator())
        add("Get Info", #selector(getInfo))
        if nodes.count == 1 { add("Rename", #selector(renameItem)) }
        add("Duplicate", #selector(duplicateItems))
        add("Quick Look", #selector(previewItems))
        menu.addItem(.separator())
        add("Copy", #selector(copy(_:)))
        if nodes.count == 1, nodes[0].isFolder { add("Add to Sidebar", #selector(addToSidebar)) }
        menu.addItem(.separator())
        if nodes.contains(where: Deleted.holds) {
            if nodes.allSatisfy(Deleted.isTopItem) { add("Put Back", #selector(putBack)) }
            add("Delete Immediately…", #selector(deleteImmediately))
        } else {
            add("Move to Deleted", #selector(deleteItems))
        }
        return menu
    }

    private func openWith(_ node: Node) -> NSMenuItem {
        let item = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for app in NSWorkspace.shared.urlsForApplications(toOpen: node.type).prefix(12) {
            let name = FileManager.default.displayName(atPath: app.path)
            let entry = ActionItem(name) { Opener.shared.open([node], with: app) }
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            entry.image = icon
            menu.addItem(entry)
        }
        if menu.items.isEmpty {
            let none = NSMenuItem(title: "No Apps", action: nil, keyEquivalent: "")
            menu.addItem(none)
        }
        item.submenu = menu
        return item
    }

    private func groupItem() -> NSMenuItem {
        let holder = NSMenuItem(title: "Group By", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        for key in GroupKey.allCases {
            let item = NSMenuItem(title: key.title, action: #selector(changeGroup), keyEquivalent: "")
            item.representedObject = key.rawValue
            item.target = self
            menu.addItem(item)
        }
        holder.submenu = menu
        return holder
    }

    private func sortMenu() -> NSMenu {
        let menu = NSMenu()
        for key in SortKey.allCases {
            let item = NSMenuItem(title: key.title, action: #selector(changeSort), keyEquivalent: "")
            item.representedObject = key.rawValue
            item.target = self
            menu.addItem(item)
        }
        return menu
    }
}

// Toolbar

private extension NSToolbarItem.Identifier {
    static let history = Self("history")
    static let views = Self("views")
    static let sort = Self("sort")
    static let newFolder = Self("newFolder")
    static let save = Self("save")
    static let delete = Self("delete")
    static let share = Self("share")
    static let search = Self("search")
}

extension Browser: NSToolbarDelegate {
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [.toggleSidebar, .sidebarTrackingSeparator, .history, .flexibleSpace, .views, .sort, .space,
         .save, .share, .newFolder, .delete, .space, .search]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(
        _ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar: Bool
    ) -> NSToolbarItem? {
        func image(_ symbol: String, _ label: String) -> NSImage {
            NSImage(systemSymbolName: symbol, accessibilityDescription: label) ?? NSImage()
        }
        func button(_ label: String, _ symbol: String, _ action: Selector, tip: String? = nil) -> NSToolbarItem {
            let item = NSToolbarItem(itemIdentifier: id)
            item.label = label
            item.toolTip = tip ?? label
            item.image = image(symbol, label)
            item.isBordered = true
            item.target = self
            item.action = action
            return item
        }
        switch id {
        case .history:
            let group = NSToolbarItemGroup(itemIdentifier: id)
            let back = NSToolbarItem(itemIdentifier: .init("back"))
            let forward = NSToolbarItem(itemIdentifier: .init("forward"))
            for (item, label, symbol, action) in [
                (back, "Back", "chevron.left", #selector(goBack)),
                (forward, "Forward", "chevron.right", #selector(goForward)),
            ] {
                item.label = label
                item.toolTip = label
                item.image = image(symbol, label)
                item.isBordered = true
                item.target = self
                item.action = action
            }
            group.subitems = [back, forward]
            group.label = "Back/Forward"
            group.isNavigational = true
            return group
        case .views:
            let group = NSToolbarItemGroup(
                itemIdentifier: id, images: ViewMode.allCases.map { image($0.symbol, $0.title) },
                selectionMode: .selectOne, labels: ViewMode.allCases.map(\.title),
                target: self, action: #selector(changeView))
            group.label = "View"
            group.toolTip = "Change how items are shown"
            group.selectedIndex = mode.rawValue
            viewPicker = group
            return group
        case .sort:
            let item = NSMenuToolbarItem(itemIdentifier: id)
            item.label = "Sort"
            item.toolTip = "Change how items are sorted"
            item.image = image("arrow.up.arrow.down", "Sort")
            let menu = sortMenu()
            menu.addItem(.separator())
            menu.addItem(groupItem())
            item.menu = menu
            return item
        case .newFolder: return button("New Folder", "folder.badge.plus", #selector(newFolder))
        case .save:
            return button("Save to Mac", "square.and.arrow.down", #selector(saveToMac), tip: "Copy the selected items to this Mac")
        case .share: return button("Share", "square.and.arrow.up", #selector(shareItems), tip: "Send the selected items with another app")
        case .delete: return button("Delete", "trash", #selector(deleteItems), tip: "Move the selected items to the Deleted folder")
        case .search:
            let item = NSSearchToolbarItem(itemIdentifier: id)
            item.searchField.target = self
            item.searchField.action = #selector(searchChanged)
            item.searchField.sendsWholeSearchString = false
            item.searchField.placeholderString = "Search"
            searchItem = item
            return item
        default: return nil
        }
    }
}
