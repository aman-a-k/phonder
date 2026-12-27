import AppKit

/// Finder's list: sortable columns, and folders that open in place.
final class ListViewController: NSViewController, FileView, NSOutlineViewDataSource, NSOutlineViewDelegate {
    weak var browser: Browser?
    private let outline = FileOutlineView()
    private var folder: Node?
    private var items: [Node] = []
    private var sorted: [Node.Key: [Node]] = [:]
    private var isUpdating = false
    /// Empty when items aren't grouped.
    private var groups: [FileGroup] = []
    private var closedGroups: Set<String> = []

    var focusTarget: NSView { outline }
    var selected: [Node] { outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) as? Node } }
    var activeFolder: Node? { folder }

    var visibleFolders: [Node] {
        var all = folder.map { [$0] } ?? []
        for row in 0..<outline.numberOfRows {
            if let node = outline.item(atRow: row) as? Node, node.isFolder, outline.isItemExpanded(node) { all.append(node) }
        }
        return all
    }

    override func loadView() {
        let columns: [(SortKey, CGFloat, CGFloat)] = [(.name, 320, 160), (.modified, 180, 90), (.size, 90, 60), (.kind, 150, 70)]
        for (key, width, minimum) in columns {
            let column = NSTableColumn(identifier: .init(key.rawValue))
            column.title = key.title
            column.width = width
            column.minWidth = minimum
            column.sortDescriptorPrototype = NSSortDescriptor(key: key.rawValue, ascending: key.startsAscending)
            if key == .size { column.headerCell.alignment = .right }
            outline.addTableColumn(column)
            if key == .name { outline.outlineTableColumn = column }
        }
        outline.style = .fullWidth
        outline.usesAlternatingRowBackgroundColors = true
        outline.allowsMultipleSelection = true
        outline.rowHeight = 24
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outline.autosaveName = "List"
        outline.autosaveTableColumns = true
        outline.dataSource = self
        outline.delegate = self
        outline.target = self
        outline.doubleAction = #selector(openClicked)
        outline.registerForDraggedTypes(Drop.types)
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        outline.setAccessibilityLabel("Files")
        outline.onKey = { [weak self] in self?.browser?.handleKey($0) ?? false }
        outline.onRename = { [weak self] in self?.browser?.renameItem(nil) }
        outline.onMenu = { [weak self] row in
            guard let self else { return nil }
            return self.menuSelection(row: row, isSelected: self.outline.isRowSelected(row),
                                      select: { self.outline.selectRowIndexes([row], byExtendingSelection: false) },
                                      clear: { self.outline.deselectAll(nil) })
        }
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        view = scroll
    }

    @objc private func openClicked() {
        guard outline.clickedRow >= 0 else { return }
        browser?.doubleClicked()
    }

    // Showing

    func display(_ folder: Node?, items: [Node]) {
        self.folder = folder
        isUpdating = true
        outline.deselectAll(nil)
        for row in stride(from: outline.numberOfRows - 1, through: 0, by: -1) {
            outline.collapseItem(outline.item(atRow: row), collapseChildren: true)
        }
        isUpdating = false
        refresh(items: items)
        if !items.isEmpty { outline.scrollRowToVisible(0) }
    }

    func refresh(items: [Node]) {
        let keys = Set(selected.map(\.key))
        let openFolders = visibleFolders.dropFirst()
        self.items = items
        sorted = [:]
        let key = browser?.groupKey ?? .none
        let wasGrouped = !groups.isEmpty
        groups = key == .none ? [] : key.split(items)
        isUpdating = true
        if let order = browser?.order {
            outline.sortDescriptors = [NSSortDescriptor(key: order.key.rawValue, ascending: order.ascending)]
        }
        outline.reloadData()
        if wasGrouped || !groups.isEmpty {
            // The groups are new, so what was open below them has to be opened again.
            for group in groups where !closedGroups.contains(group.title) { outline.expandItem(group) }
            for folder in openFolders where outline.row(forItem: folder) >= 0 { outline.expandItem(folder) }
        }
        select(keys, scroll: false)
        isUpdating = false
    }

    func select(_ keys: Set<Node.Key>) { select(keys, scroll: true) }

    private func select(_ keys: Set<Node.Key>, scroll: Bool) {
        guard !keys.isEmpty else { return outline.deselectAll(nil) }
        let rows = IndexSet((0..<outline.numberOfRows).filter {
            (outline.item(atRow: $0) as? Node).map { keys.contains($0.key) } ?? false
        })
        outline.selectRowIndexes(rows, byExtendingSelection: false)
        if scroll, let first = rows.first { outline.scrollRowToVisible(first) }
    }

    func beginRename(_ node: Node) {
        let row = outline.row(forItem: node)
        guard row >= 0 else { return }
        outline.scrollRowToVisible(row)
        guard let cell = outline.view(atColumn: outline.column(withIdentifier: .init("name")), row: row, makeIfNecessary: true) as? NameCell
        else { return }
        cell.field.edit(isFolder: node.isFolder, returnFocus: outline) { [weak self] in self?.browser?.rename(node, to: $0) }
    }

    // Data

    private func children(_ item: Any?) -> [Node] {
        guard let node = item as? Node else { return items }
        if let known = sorted[node.key] { return known }
        let nodes = browser?.arrange(node.children ?? []) ?? []
        sorted[node.key] = nodes
        return nodes
    }

    func outlineView(_ view: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        if item == nil, !groups.isEmpty { return groups.count }
        return (item as? FileGroup)?.nodes.count ?? children(item).count
    }

    func outlineView(_ view: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        if item == nil, !groups.isEmpty { return groups[index] }
        return (item as? FileGroup)?.nodes[index] ?? children(item)[index]
    }

    func outlineView(_ view: NSOutlineView, isItemExpandable item: Any) -> Bool {
        item is FileGroup || (item as? Node)?.isFolder ?? false
    }

    func outlineView(_ view: NSOutlineView, isGroupItem item: Any) -> Bool { item is FileGroup }
    func outlineView(_ view: NSOutlineView, shouldSelectItem item: Any) -> Bool { !(item is FileGroup) }

    func outlineViewItemDidExpand(_ notification: Notification) {
        if !isUpdating, let group = notification.userInfo?["NSObject"] as? FileGroup { closedGroups.remove(group.title) }
    }

    func outlineViewItemDidCollapse(_ notification: Notification) {
        if !isUpdating, let group = notification.userInfo?["NSObject"] as? FileGroup { closedGroups.insert(group.title) }
    }

    func outlineViewItemWillExpand(_ notification: Notification) {
        guard let node = notification.userInfo?["NSObject"] as? Node, node.children == nil else { return }
        Task {
            do {
                try await PhoneStore.shared.load(node)
            } catch {
                outline.collapseItem(node)
                Problems.show(error)
                return
            }
            sorted[node.key] = nil
            outline.reloadItem(node, reloadChildren: true)
            browser?.updateStatus()
        }
    }

    func outlineView(_ view: NSOutlineView, viewFor column: NSTableColumn?, item: Any) -> NSView? {
        if let group = item as? FileGroup {
            let id = NSUserInterfaceItemIdentifier("group")
            let cell = view.makeView(withIdentifier: id, owner: nil) as? DetailCell ?? DetailCell(id)
            cell.field.stringValue = group.title
            cell.field.font = .systemFont(ofSize: 12, weight: .semibold)
            return cell
        }
        guard let node = item as? Node, let column, let key = SortKey(rawValue: column.identifier.rawValue) else { return nil }
        if key == .name {
            let cell = view.makeView(withIdentifier: column.identifier, owner: nil) as? NameCell ?? NameCell(column.identifier)
            cell.show(node)
            return cell
        }
        let cell = view.makeView(withIdentifier: column.identifier, owner: nil) as? DetailCell ?? DetailCell(column.identifier)
        switch key {
        case .modified: cell.field.stringValue = Show.date(node.modified)
        case .created: cell.field.stringValue = Show.date(node.created)
        case .size: cell.field.stringValue = node.isFolder ? "--" : Show.size(node.size)
        default: cell.field.stringValue = node.kind
        }
        cell.field.alignment = key == .size ? .right : .left
        return cell
    }

    func outlineView(_ view: NSOutlineView, typeSelectStringFor column: NSTableColumn?, item: Any) -> String? {
        column?.identifier.rawValue == "name" ? (item as? Node)?.name : nil
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        if !isUpdating { browser?.selectionChanged() }
    }

    func outlineView(_ view: NSOutlineView, sortDescriptorsDidChange old: [NSSortDescriptor]) {
        guard !isUpdating, let first = view.sortDescriptors.first, let key = first.key.flatMap(SortKey.init) else { return }
        browser?.order = Order(key: key, ascending: first.ascending)
    }

    // Dragging

    func outlineView(_ view: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        (item as? Node).map(PhoneItemProvider.make)
    }

    func outlineView(
        _ view: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?, proposedChildIndex index: Int
    ) -> NSDragOperation {
        var target = item as? Node
        while let node = target, !node.isFolder { target = view.parent(forItem: node) as? Node }
        view.setDropItem(target, dropChildIndex: NSOutlineViewDropOnItemIndex)
        return Drop.operation(for: info, onto: target ?? folder)
    }

    func outlineView(_ view: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        guard let target = item as? Node ?? folder else { return false }
        return Drop.accept(info, into: target, browser: browser)
    }
}

final class FileOutlineView: NSOutlineView {
    var onKey: ((NSEvent) -> Bool)?
    var onMenu: ((Int) -> NSMenu?)?
    private let slowClick = SlowClick()
    var onRename: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        slowClick.track(event, isCandidate: hitsSelectedName(event), mouseDown: { super.mouseDown(with: event) }) { [weak self] in
            guard let self, self.selectedRowIndexes.count == 1, self.window?.firstResponder === self else { return }
            self.onRename?()
        }
    }


    override func keyDown(with event: NSEvent) {
        if onKey?(event) != true { super.keyDown(with: event) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onMenu?(row(at: convert(event.locationInWindow, from: nil)))
    }
}

final class NameCell: NSTableCellView, NamedCell {
    let field = NameField()
    private let icon = FileIconView(frame: .zero)

    init(_ identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        textField = field
        for view in [icon, field] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ node: Node) {
        field.stringValue = node.name
        alphaValue = node.isHidden ? 0.55 : 1
        icon.show(node)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        icon.clear()
    }
}

final class DetailCell: NSTableCellView {
    let field = NSTextField(labelWithString: "")

    init(_ identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        textField = field
        field.lineBreakMode = .byTruncatingTail
        field.textColor = .secondaryLabelColor
        field.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        field.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2),
            field.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }
}
