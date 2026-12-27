import AppKit

/// Finder's sidebar: useful folders first, then the connected phones and their storages.
final class SidebarViewController: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    weak var browser: Browser?
    private let outline = SidebarOutline()
    private var sections: [Row] = []
    private var isUpdating = false

    final class Row: NSObject {
        enum Content {
            case header(String)
            case favorite(Favorite)
            case phone(Phone)
            case storage(Node, StorageInfo)
            case overview(Phone)
        }

        let id: String
        let content: Content
        var children: [Row] = []

        init(_ id: String, _ content: Content, _ children: [Row] = []) {
            self.id = id
            self.content = content
            self.children = children
        }

        var isHeader: Bool { if case .header = content { return true } else { return false } }

        @MainActor var node: Node? {
            switch content {
            case .favorite(let favorite): return favorite.node
            case .storage(let node, _): return node
            case .phone(let phone): return phone.roots.first
            case .header, .overview: return nil
            }
        }
    }

    override func loadView() {
        let column = NSTableColumn(identifier: .init("sidebar"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.style = .sourceList
        outline.floatsGroupRows = false
        outline.rowSizeStyle = .default
        outline.dataSource = self
        outline.delegate = self
        outline.registerForDraggedTypes(Drop.types)
        outline.setAccessibilityLabel("Sidebar")
        outline.onMenu = { [weak self] in self?.menu(for: $0) }
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        view = scroll
    }

    func reload() {
        let phones = PhoneStore.shared.phones
        let shown = browser?.phone ?? phones.first { $0.state == .ready }
        var sections: [Row] = []
        if let shown, shown.state == .ready, !shown.favorites.isEmpty {
            sections.append(Row("favorites", .header("Favourites"), shown.favorites.map {
                Row("favorite-\($0.title)-\($0.node.key.handle)", .favorite($0))
            }))
        }
        sections.append(Row("locations", .header("Locations"), phones.map { phone in
            let storages = zip(phone.roots, phone.storages).map { root, info in
                Row("storage-\(phone.id)-\(info.id)", .storage(root, info))
            }
            let overview = phone.state == .ready ? [Row("overview-\(phone.id)", .overview(phone))] : []
            return Row("phone-\(phone.id)", .phone(phone), overview + storages)
        }))
        self.sections = sections
        isUpdating = true
        outline.reloadData()
        outline.expandItem(nil, expandChildren: true)
        isUpdating = false
        highlight()
    }

    /// Marks the row of the folder on screen, if it has one.
    func highlight() {
        isUpdating = true
        defer { isUpdating = false }
        let key = browser?.isSearching == true ? nil : browser?.folder?.key
        let match = (0..<outline.numberOfRows).first { index in
            guard let key, let row = outline.item(atRow: index) as? Row else { return false }
            if case .phone = row.content { return false }
            if case .overview(let phone) = row.content { return browser?.isOverview == true && phone.id == key.phone }
            if browser?.isOverview == true { return false }
            return row.node?.key == key
        }
        if let match { outline.selectRowIndexes([match], byExtendingSelection: false) } else { outline.deselectAll(nil) }
    }

    private func menu(for index: Int) -> NSMenu? {
        guard index >= 0, let row = outline.item(atRow: index) as? Row else { return nil }
        let menu = NSMenu()
        switch row.content {
        case .favorite(let favorite) where favorite.path != nil:
            menu.addItem(ActionItem("Remove from Sidebar") { PhoneStore.shared.removeFavorite(favorite) })
        case .favorite(let favorite) where Deleted.isFolder(favorite.node):
            menu.addItem(ActionItem("Empty Deleted…") { [weak self] in self?.browser?.emptyDeleted(nil) })
        case .phone(let phone):
            menu.addItem(ActionItem("Eject “\(phone.name)”") { PhoneStore.shared.eject(phone) })
            menu.addItem(ActionItem("Reconnect") { PhoneStore.shared.reconnect(phone) })
        case .storage(let node, _):
            menu.addItem(ActionItem("Get Info") { InfoWindow.show(node) })
        default:
            return nil
        }
        return menu
    }

    // Outline

    private func children(_ item: Any?) -> [Row] { (item as? Row)?.children ?? (item == nil ? sections : []) }

    func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
    func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
    func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool { !children(item).isEmpty }
    func outlineView(_ view: NSOutlineView, isGroupItem item: Any) -> Bool { (item as? Row)?.isHeader ?? false }
    func outlineView(_ view: NSOutlineView, shouldSelectItem item: Any) -> Bool { !((item as? Row)?.isHeader ?? true) }
    func outlineView(_ view: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool { (item as? Row)?.isHeader ?? false }

    func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        guard let row = item as? Row else { return nil }
        let cell = SidebarCell()
        switch row.content {
        case .header(let title):
            cell.field.stringValue = title
            cell.icon.isHidden = true
        case .favorite(let favorite):
            cell.fill(favorite.title, favorite.symbol)
        case .phone(let phone):
            cell.fill(phone.name, "smartphone")
            cell.alphaValue = phone.state == .ready ? 1 : 0.6
            if phone.isEjecting { cell.showSpinner() } else { cell.showEject { PhoneStore.shared.eject(phone) } }
        case .overview: cell.fill("Overview", "chart.pie")
        case .storage(_, let info):
            cell.fill(info.name, info.removable ? "sdcard" : "internaldrive")
            cell.toolTip = "\(Show.size(info.free)) available of \(Show.size(info.capacity))"
        }
        return cell
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdating, let row = outline.item(atRow: outline.selectedRow) as? Row else { return }
        if case .phone(let phone) = row.content, phone.state != .ready {
            browser?.showWelcome()
        } else if case .overview(let phone) = row.content {
            browser?.showOverview(phone)
        } else if let node = row.node {
            browser?.go(to: node)
        }
    }

    func outlineView(
        _ view: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int
    ) -> NSDragOperation {
        guard index == NSOutlineViewDropOnItemIndex else { return [] }
        return Drop.operation(for: info, onto: (item as? Row)?.node)
    }

    func outlineView(_ view: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let node = (item as? Row)?.node else { return false }
        return Drop.accept(info, into: node, browser: nil)
    }
}

private final class SidebarOutline: NSOutlineView {
    var onMenu: ((Int) -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        onMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

private final class SidebarCell: NSTableCellView {
    let field = NSTextField(labelWithString: "")
    let icon = NSImageView()
    private let stack = NSStackView()
    private var eject: (() -> Void)?

    init() {
        super.init(frame: .zero)
        textField = field
        imageView = icon
        field.lineBreakMode = .byTruncatingTail
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        stack.orientation = .horizontal
        stack.spacing = 6
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(field)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 20),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func fill(_ title: String, _ symbol: String) {
        field.stringValue = title
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            ?? NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        icon.contentTintColor = .controlAccentColor
    }

    func showEject(_ action: @escaping () -> Void) {
        eject = action
        let image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: "Eject")!
        let button = NSButton(image: image, target: self, action: #selector(ejectPressed))
        button.isBordered = false
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = .secondaryLabelColor
        button.toolTip = "Eject"
        stack.addArrangedSubview(button)
    }

    func showSpinner() {
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.startAnimation(nil)
        stack.addArrangedSubview(spinner)
    }

    @objc private func ejectPressed() { eject?() }
}

/// A menu item that runs a closure.
final class ActionItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, _ run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(chosen), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func chosen() { run() }
}
