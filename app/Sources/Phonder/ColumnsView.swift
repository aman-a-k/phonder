import AppKit

/// Finder's columns: each folder opens to the right of the one that holds it.
final class ColumnsViewController: NSViewController, FileView {
    weak var browser: Browser?
    private let scroll = NSScrollView()
    private let strip = FlippedView()
    private var columns: [Column] = []
    private var preview: PreviewColumn?
    private var focused = 0
    private var isBuilding = false
    private static let width: CGFloat = 230

    var focusTarget: NSView { columns.indices.contains(focused) ? columns[focused].table : view }
    var selected: [Node] { columns.last { !$0.selected.isEmpty }?.selected ?? [] }
    var visibleFolders: [Node] { columns.compactMap(\.folder) }

    var activeFolder: Node? {
        guard let column = columns.last(where: { !$0.selected.isEmpty }) else { return columns.last?.folder }
        let chosen = column.selected
        return chosen.count == 1 && chosen[0].isFolder ? chosen[0] : column.folder
    }

    override func loadView() {
        scroll.documentView = strip
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        view = scroll
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        arrange()
    }

    private func arrange() {
        let height = scroll.contentSize.height
        var x: CGFloat = 0
        for column in columns {
            column.view.frame = NSRect(x: x, y: 0, width: column.width, height: height)
            x += column.width
        }
        if let preview {
            let width = max(240, scroll.contentSize.width - x)
            preview.frame = NSRect(x: x, y: 0, width: width, height: height)
            x += width
        }
        strip.frame = NSRect(x: 0, y: 0, width: max(x, scroll.contentSize.width), height: height)
    }

    private func showEnd() {
        arrange()
        let x = max(0, strip.frame.width - scroll.contentSize.width)
        scroll.contentView.scroll(to: NSPoint(x: x, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
    }

    private func cut(after index: Int) {
        while columns.count > index + 1 { columns.removeLast().view.removeFromSuperview() }
        preview?.removeFromSuperview()
        preview = nil
        focused = min(focused, columns.count - 1)
    }

    private func append(_ folder: Node?, _ items: [Node]) {
        let column = Column(folder, width: Self.width)
        column.owner = self
        column.show(items)
        columns.append(column)
        strip.addSubview(column.view)
    }

    // Showing

    func display(_ folder: Node?, items: [Node]) {
        isBuilding = true
        cut(after: -1)
        if let folder {
            // Start at the storage, as Finder does, with the way to this folder already open.
            let trail = folder.trail
            for (index, node) in trail.enumerated() {
                append(node, node.key == folder.key ? items : browser?.arrange(node.children ?? []) ?? [])
                if index + 1 < trail.count { columns[index].select([trail[index + 1].key]) }
                if node.children == nil, node.key != folder.key { load(columns[index], thenSelect: trail[index + 1].key) }
            }
        } else {
            append(nil, items)
        }
        focused = columns.count - 1
        isBuilding = false
        showEnd()
    }

    private func load(_ column: Column, thenSelect key: Node.Key? = nil) {
        guard let folder = column.folder else { return }
        column.isLoading = folder.children == nil
        Task {
            do {
                try await PhoneStore.shared.load(folder)
            } catch {
                column.isLoading = false
                Problems.show(error)
                return
            }
            column.isLoading = false
            isBuilding = true
            column.show(browser?.arrange(folder.children ?? []) ?? [])
            if let key { column.select([key]) }
            isBuilding = false
            browser?.updateStatus()
        }
    }

    func refresh(items: [Node]) {
        isBuilding = true
        for (index, column) in columns.enumerated() {
            let nodes = column.folder.map { browser?.arrange($0.children ?? []) ?? [] } ?? items
            let kept = Set(column.selected.map(\.key))
            column.show(nodes)
            column.select(kept)
            // The folder that was open here is gone.
            if !kept.isEmpty, column.selected.isEmpty {
                cut(after: index)
                break
            }
        }
        isBuilding = false
        arrange()
    }

    func select(_ keys: Set<Node.Key>) {
        guard let index = columns.lastIndex(where: { column in column.items.contains { keys.contains($0.key) } }) else { return }
        columns[index].select(keys)
        columns[index].scrollToSelection()
        selectionChanged(columns[index])
        view.window?.makeFirstResponder(columns[index].table)
    }

    func beginRename(_ node: Node) {
        guard let column = columns.last(where: { $0.items.contains { $0.key == node.key } }) else { return }
        column.rename(node)
    }

    // From the columns

    func focus(_ column: Column) {
        if let index = columns.firstIndex(where: { $0 === column }) { focused = index }
    }

    func selectionChanged(_ column: Column) {
        guard !isBuilding, let index = columns.firstIndex(where: { $0 === column }) else { return }
        focused = index
        cut(after: index)
        let chosen = column.selected
        if chosen.count == 1, let node = chosen.first {
            if node.isFolder {
                append(node, browser?.arrange(node.children ?? []) ?? [])
                load(columns[columns.count - 1])
            } else {
                let new = PreviewColumn(node)
                strip.addSubview(new)
                preview = new
            }
        }
        showEnd()
        if let folder = activeFolder { browser?.adopt(folder) }
        browser?.selectionChanged()
    }

    /// Left and right arrows walk between columns.
    func move(from column: Column, by step: Int) {
        guard let index = columns.firstIndex(where: { $0 === column }) else { return }
        let next = index + step
        guard columns.indices.contains(next) else { return }
        if step < 0 {
            // Leaving a column closes what was open to its right.
            isBuilding = true
            column.select([])
            isBuilding = false
            focused = next
            view.window?.makeFirstResponder(columns[next].table)
            selectionChanged(columns[next])
        } else {
            view.window?.makeFirstResponder(columns[next].table)
            if columns[next].selected.isEmpty, let first = columns[next].items.first { columns[next].select([first.key]) }
        }
    }

    func resized() { arrange() }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

/// One folder in the column view.
@MainActor
final class Column: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    let folder: Node?
    let view = NSView()
    let table = FileTableView()
    private(set) var items: [Node] = []
    fileprivate(set) var width: CGFloat
    weak var owner: ColumnsViewController?
    private let spinner = NSProgressIndicator()

    var isLoading = false {
        didSet { isLoading ? spinner.startAnimation(nil) : spinner.stopAnimation(nil) }
    }

    init(_ folder: Node?, width: CGFloat) {
        self.folder = folder
        self.width = width
        super.init()
        let column = NSTableColumn(identifier: .init("column"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.headerView = nil
        table.style = .inset
        table.rowHeight = 24
        table.allowsMultipleSelection = true
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openClicked)
        table.registerForDraggedTypes(Drop.types)
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        table.setAccessibilityLabel(folder?.name ?? "Files")
        table.onFocus = { [weak self] in self.map { $0.owner?.focus($0) } }
        table.onKey = { [weak self] event in
            guard let self else { return false }
            let plain = event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
            if plain, event.keyCode == 123 || event.keyCode == 124 {
                self.owner?.move(from: self, by: event.keyCode == 123 ? -1 : 1)
                return true
            }
            return self.owner?.browser?.handleKey(event) ?? false
        }
        table.onRename = { [weak self] in self?.owner?.browser?.renameItem(nil) }
        table.onMenu = { [weak self] row in
            guard let self, let owner = self.owner else { return nil }
            owner.focus(self)
            return owner.menuSelection(row: row, isSelected: self.table.isRowSelected(row),
                                       select: { self.table.selectRowIndexes([row], byExtendingSelection: false) },
                                       clear: { self.table.deselectAll(nil) })
        }
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let handle = ResizeHandle()
        handle.onDrag = { [weak self] delta in
            guard let self else { return }
            self.width = min(600, max(140, self.width + delta))
            self.owner?.resized()
        }
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for sub in [scroll, handle, spinner] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(sub)
        }
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -1),
            handle.topAnchor.constraint(equalTo: view.topAnchor),
            handle.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            handle.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            handle.widthAnchor.constraint(equalToConstant: 5),
            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.topAnchor.constraint(equalTo: view.topAnchor, constant: 24),
        ])
    }

    var selected: [Node] { table.selectedRowIndexes.compactMap { items.indices.contains($0) ? items[$0] : nil } }

    func show(_ nodes: [Node]) {
        items = nodes
        table.reloadData()
    }

    func select(_ keys: Set<Node.Key>) {
        table.selectRowIndexes(IndexSet(items.indices.filter { keys.contains(items[$0].key) }), byExtendingSelection: false)
    }

    func scrollToSelection() {
        if let row = table.selectedRowIndexes.first { table.scrollRowToVisible(row) }
    }

    func rename(_ node: Node) {
        guard let row = items.firstIndex(where: { $0.key == node.key }) else { return }
        table.scrollRowToVisible(row)
        guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? ColumnCell else { return }
        cell.field.edit(isFolder: node.isFolder, returnFocus: table) { [weak self] in
            self?.owner?.browser?.rename(node, to: $0)
        }
    }

    @objc private func openClicked() {
        guard let node = selected.first, table.clickedRow >= 0 else { return }
        // A folder is already open in the next column.
        if !node.isFolder || NSEvent.modifierFlags.contains(.command) { owner?.browser?.doubleClicked() }
    }

    func numberOfRows(in table: NSTableView) -> Int { items.count }

    func tableView(_ table: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        let id = NSUserInterfaceItemIdentifier("cell")
        let cell = table.makeView(withIdentifier: id, owner: nil) as? ColumnCell ?? ColumnCell(id)
        cell.show(items[row])
        return cell
    }

    func tableView(_ table: NSTableView, typeSelectStringFor column: NSTableColumn?, row: Int) -> String? { items[row].name }

    func tableViewSelectionDidChange(_ notification: Notification) { owner?.selectionChanged(self) }

    func tableView(_ table: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        PhoneItemProvider.make(items[row])
    }

    private func target(_ row: Int, _ operation: NSTableView.DropOperation) -> Node? {
        operation == .on && items.indices.contains(row) && items[row].isFolder ? items[row] : folder
    }

    func tableView(
        _ table: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int,
        proposedDropOperation operation: NSTableView.DropOperation
    ) -> NSDragOperation {
        let into = target(row, operation)
        if into === folder { table.setDropRow(-1, dropOperation: .on) }
        return Drop.operation(for: info, onto: into)
    }

    func tableView(
        _ table: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation operation: NSTableView.DropOperation
    ) -> Bool {
        guard let into = target(row, operation) else { return false }
        return Drop.accept(info, into: into, browser: owner?.browser)
    }
}

final class FileTableView: NSTableView {
    var onKey: ((NSEvent) -> Bool)?
    var onMenu: ((Int) -> NSMenu?)?
    var onFocus: (() -> Void)?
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

    override func becomeFirstResponder() -> Bool {
        onFocus?()
        return super.becomeFirstResponder()
    }
}

final class ColumnCell: NSTableCellView, NamedCell {
    let field = NameField()
    private let icon = FileIconView(frame: .zero)
    private let arrow = NSImageView()

    init(_ identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        textField = field
        arrow.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        arrow.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        arrow.contentTintColor = .tertiaryLabelColor
        for sub in [icon, field, arrow] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            addSubview(sub)
        }
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 18),
            icon.heightAnchor.constraint(equalToConstant: 18),
            field.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            field.trailingAnchor.constraint(equalTo: arrow.leadingAnchor, constant: -4),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            arrow.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrow.widthAnchor.constraint(equalToConstant: 8),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ node: Node) {
        field.stringValue = node.name
        alphaValue = node.isHidden ? 0.55 : 1
        arrow.isHidden = !node.isFolder
        icon.show(node)
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        icon.clear()
    }
}

/// The line between two columns, which can be dragged.
private final class ResizeHandle: NSView {
    var onDrag: ((CGFloat) -> Void)?

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        NSRect(x: bounds.maxX - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    override func mouseDown(with event: NSEvent) {}
    override func mouseDragged(with event: NSEvent) { onDrag?(event.deltaX) }
}
