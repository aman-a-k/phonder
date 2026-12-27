import AppKit

/// Finder's icons. As a `strip` it is the single row of pictures below the gallery.
final class IconsViewController: NSViewController, FileView, NSCollectionViewDataSource, NSCollectionViewDelegate {
    weak var browser: Browser?
    private let strip: Bool
    private let grid = FileGridView()
    private let layout = NSCollectionViewFlowLayout()
    private var folder: Node?
    private var groups: [FileGroup] = []
    private var shown: [Node.Key: Shown] = [:]
    private var items: [Node] { groups.flatMap(\.nodes) }
    var onSelect: (() -> Void)?

    init(strip: Bool = false) {
        self.strip = strip
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var focusTarget: NSView { grid }
    var activeFolder: Node? { folder }
    var visibleFolders: [Node] { folder.map { [$0] } ?? [] }
    var selected: [Node] {
        grid.selectionIndexPaths.sorted().compactMap(node)
    }

    private func node(at path: IndexPath) -> Node? {
        guard groups.indices.contains(path.section), groups[path.section].nodes.indices.contains(path.item) else { return nil }
        return groups[path.section].nodes[path.item]
    }

    private var paths: [IndexPath] {
        groups.enumerated().flatMap { section, group in group.nodes.indices.map { IndexPath(item: $0, section: section) } }
    }

    private func arrange(_ items: [Node]) {
        let key = strip ? .none : browser?.groupKey ?? .none
        groups = key.split(items)
        layout.headerReferenceSize = key == .none ? .zero : NSSize(width: 10, height: 30)
        layout.sectionHeadersPinToVisibleBounds = key != .none
    }

    override func loadView() {
        grid.collectionViewLayout = layout
        grid.isSelectable = true
        grid.allowsMultipleSelection = true
        grid.allowsEmptySelection = !strip
        grid.backgroundColors = [strip ? .windowBackgroundColor : .textBackgroundColor]
        grid.register(IconItem.self, forItemWithIdentifier: IconItem.identifier)
        grid.register(GroupHeader.self, forSupplementaryViewOfKind: NSCollectionView.elementKindSectionHeader,
                      withIdentifier: GroupHeader.identifier)
        grid.dataSource = self
        grid.delegate = self
        grid.registerForDraggedTypes(Drop.types)
        grid.setDraggingSourceOperationMask(.copy, forLocal: false)
        grid.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        grid.setAccessibilityLabel("Files")
        grid.onKey = { [weak self] in self?.browser?.handleKey($0) ?? false }
        grid.onOpen = { [weak self] in self?.browser?.doubleClicked() }
        grid.onRename = { [weak self] in self?.browser?.renameItem(nil) }
        grid.names = { [weak self] in
            guard let self else { return [] }
            return self.paths.compactMap { path in self.node(at: path).map { (path, $0.name) } }
        }
        grid.onMenu = { [weak self] path in
            guard let self else { return nil }
            return self.menuSelection(
                row: path?.item ?? -1, isSelected: path.map(self.grid.selectionIndexPaths.contains) ?? false,
                select: { self.setSelection(path.map { [$0] } ?? []) }, clear: { self.setSelection([]) })
        }
        let scroll = NSScrollView()
        scroll.documentView = grid
        scroll.hasVerticalScroller = !strip
        scroll.hasHorizontalScroller = strip
        scroll.autohidesScrollers = true
        view = scroll
        applySize()
    }

    func applySize() {
        if strip {
            layout.scrollDirection = .horizontal
            layout.itemSize = NSSize(width: 68, height: 68)
            layout.minimumLineSpacing = 4
            layout.sectionInset = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 10)
        } else {
            let size = browser?.iconSize ?? 72
            layout.itemSize = NSSize(width: max(size + 28, 92), height: size + 58)
            layout.minimumInteritemSpacing = 6
            layout.minimumLineSpacing = 8
            layout.sectionInset = NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16)
        }
        layout.invalidateLayout()
    }

    // Showing

    func display(_ folder: Node?, items: [Node]) {
        self.folder = folder
        arrange(items)
        shown = Dictionary(items.map { ($0.key, Shown($0)) }, uniquingKeysWith: { a, _ in a })
        grid.reloadData()
        grid.deselectAll(nil)
        view.layoutSubtreeIfNeeded()
        grid.scroll(.zero)
        if strip, !items.isEmpty { setSelection([IndexPath(item: 0, section: 0)]) }
    }

    func refresh(items: [Node]) {
        let keys = Set(selected.map(\.key))
        let before = groups
        let old = shown
        arrange(items)
        shown = Dictionary(items.map { ($0.key, Shown($0)) }, uniquingKeysWith: { a, _ in a })
        if !change(from: before, old) { grid.reloadData() }
        let paths = paths(keys)
        if grid.selectionIndexPaths != paths { grid.selectionIndexPaths = paths }
        if strip, grid.selectionIndexPaths.isEmpty, !items.isEmpty { setSelection([IndexPath(item: 0, section: 0)]) }
    }

    /// What an item looked like when it was last drawn.
    private struct Shown: Equatable {
        let node: ObjectIdentifier
        let name: String
        let size: Int64
        let modified: Date?
        let count: Int?

        @MainActor
        init(_ node: Node) {
            self.node = ObjectIdentifier(node)
            name = node.name
            size = node.size
            modified = node.modified
            count = node.children?.count
        }
    }

    /// Adds, removes and redraws only what is different, so that everything else stays as it is.
    /// Returns `false` if it is simpler to draw all of it again.
    private func change(from before: [FileGroup], _ old: [Node.Key: Shown]) -> Bool {
        guard before.map(\.title) == groups.map(\.title), !before.isEmpty,
              grid.numberOfSections == before.count,
              before.indices.allSatisfy({ grid.numberOfItems(inSection: $0) == before[$0].nodes.count }) else { return false }
        var gone: Set<IndexPath> = [], new: Set<IndexPath> = [], altered: Set<IndexPath> = []
        for section in before.indices {
            let (was, now) = (before[section].nodes.map(\.key), groups[section].nodes.map(\.key))
            let (had, has) = (Set(was), Set(now))
            // Only what is the same in both has to be in the same order.
            guard was.filter(has.contains) == now.filter(had.contains) else { return false }
            for (index, key) in was.enumerated() where !has.contains(key) { gone.insert([section, index]) }
            for (index, key) in now.enumerated() {
                if !had.contains(key) { new.insert([section, index]) }
                else if old[key] != shown[key] { altered.insert([section, index]) }
            }
        }
        if !gone.isEmpty || !new.isEmpty {
            grid.performBatchUpdates {
                grid.deleteItems(at: gone)
                grid.insertItems(at: new)
            }
        }
        if !altered.isEmpty { grid.reloadItems(at: altered) }
        return true
    }

    private func paths(_ keys: Set<Node.Key>) -> Set<IndexPath> {
        Set(paths.filter { path in node(at: path).map { keys.contains($0.key) } ?? false })
    }

    private func setSelection(_ paths: Set<IndexPath>) {
        grid.selectionIndexPaths = paths
        changed()
    }

    private func changed() {
        onSelect?()
        browser?.selectionChanged()
    }

    func select(_ keys: Set<Node.Key>) {
        let paths = paths(keys)
        setSelection(paths)
        view.layoutSubtreeIfNeeded()
        if let first = paths.min() {
            grid.scrollToItems(at: [first], scrollPosition: strip ? .centeredHorizontally : .nearestHorizontalEdge)
            if !strip, let frame = grid.layoutAttributesForItem(at: first)?.frame { grid.scrollToVisible(frame) }
        }
    }

    func beginRename(_ node: Node) {
        guard !strip, let path = paths([node.key]).first else { return }
        select([node.key])
        guard let item = grid.item(at: path) as? IconItem else { return }
        item.name.edit(isFolder: node.isFolder, returnFocus: grid) { [weak self] in self?.browser?.rename(node, to: $0) }
    }

    // Data

    func numberOfSections(in view: NSCollectionView) -> Int { groups.count }
    func collectionView(_ view: NSCollectionView, numberOfItemsInSection section: Int) -> Int { groups[section].nodes.count }

    func collectionView(
        _ view: NSCollectionView, viewForSupplementaryElementOfKind kind: NSCollectionView.SupplementaryElementKind,
        at path: IndexPath
    ) -> NSView {
        let header = view.makeSupplementaryView(ofKind: kind, withIdentifier: GroupHeader.identifier, for: path)
        (header as? GroupHeader)?.show(groups[path.section])
        return header
    }

    func collectionView(_ view: NSCollectionView, itemForRepresentedObjectAt path: IndexPath) -> NSCollectionViewItem {
        let item = view.makeItem(withIdentifier: IconItem.identifier, for: path)
        if let item = item as? IconItem, let node = node(at: path) { item.show(node, strip: strip) }
        return item
    }

    func collectionView(_ view: NSCollectionView, didSelectItemsAt paths: Set<IndexPath>) { changed() }
    func collectionView(_ view: NSCollectionView, didDeselectItemsAt paths: Set<IndexPath>) { changed() }

    // Dragging

    func collectionView(_ view: NSCollectionView, canDragItemsAt paths: Set<IndexPath>, with event: NSEvent) -> Bool { true }

    func collectionView(_ view: NSCollectionView, pasteboardWriterForItemAt path: IndexPath) -> NSPasteboardWriting? {
        node(at: path).map(PhoneItemProvider.make)
    }

    func collectionView(
        _ view: NSCollectionView, validateDrop info: NSDraggingInfo,
        proposedIndexPath path: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
        dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>
    ) -> NSDragOperation {
        // Only a drop right on a folder goes into it. Anywhere else means the folder on screen.
        let point = view.convert(info.draggingLocation, from: nil)
        if let hit = view.indexPathForItem(at: point), let target = node(at: hit), target.isFolder {
            let operation = Drop.operation(for: info, onto: target)
            if !operation.isEmpty {
                path.pointee = hit as NSIndexPath
                dropOperation.pointee = .on
                return operation
            }
        }
        path.pointee = NSIndexPath(forItem: groups.last?.nodes.count ?? 0, inSection: max(0, groups.count - 1))
        dropOperation.pointee = .before
        return Drop.operation(for: info, onto: folder)
    }

    func collectionView(
        _ view: NSCollectionView, acceptDrop info: NSDraggingInfo, indexPath path: IndexPath,
        dropOperation: NSCollectionView.DropOperation
    ) -> Bool {
        let target = dropOperation == .on ? node(at: path) ?? folder : folder
        guard let target else { return false }
        return Drop.accept(info, into: target, browser: browser)
    }
}

final class FileGridView: NSCollectionView {
    var onKey: ((NSEvent) -> Bool)?
    var onOpen: (() -> Void)?
    var onRename: (() -> Void)?
    private let slowClick = SlowClick()
    var onMenu: ((IndexPath?) -> NSMenu?)?
    /// Every item's name, in the order shown.
    var names: (() -> [(IndexPath, String)])?
    private var typed = ""
    private var typedAt = Date.distantPast

    override func keyDown(with event: NSEvent) {
        if onKey?(event) == true || typeSelect(event) { return }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        var isCandidate = false
        if let path = indexPathForItem(at: point), selectionIndexPaths == [path], window?.firstResponder === self,
           let tile = item(at: path) as? IconItem, !tile.name.isHidden {
            isCandidate = tile.view.convert(tile.name.frame, to: self).contains(point)
        }
        slowClick.track(event, isCandidate: isCandidate, mouseDown: { super.mouseDown(with: event) }) { [weak self] in
            guard let self, self.selectionIndexPaths.count == 1, self.window?.firstResponder === self else { return }
            self.onRename?()
        }
        if event.clickCount == 2, indexPathForItem(at: point) != nil { onOpen?() }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        onMenu?(indexPathForItem(at: convert(event.locationInWindow, from: nil)))
    }

    /// Typing the start of a name jumps to it. Tables do this by themselves, but grids don't.
    private func typeSelect(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
              let text = event.characters, let first = text.unicodeScalars.first,
              CharacterSet.alphanumerics.union(.punctuationCharacters).union(.symbols).contains(first),
              first.value < 0xF700 else { return false }
        typed = Date().timeIntervalSince(typedAt) < 1 ? typed + text : text
        typedAt = Date()
        for (path, name) in names?() ?? []
        where name.range(of: typed, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil {
            selectionIndexPaths = [path]
            delegate?.collectionView?(self, didSelectItemsAt: [path])
            if let frame = layoutAttributesForItem(at: path)?.frame { scrollToVisible(frame) }
            break
        }
        return true
    }
}

final class IconItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("icon")

    let name = NameField()
    private let icon = FileIconView(frame: .zero)
    private let backdrop = NSView()
    private let pill = NSView()
    private let detail = NSTextField(labelWithString: "")
    private var labels: [NSLayoutConstraint] = []
    private var tight: [NSLayoutConstraint] = []

    override func loadView() {
        view = TileView()
        backdrop.wantsLayer = true
        backdrop.layer?.cornerRadius = 7
        pill.wantsLayer = true
        pill.layer?.cornerRadius = 4
        name.font = .systemFont(ofSize: 12)
        name.alignment = .center
        name.cell?.usesSingleLineMode = false
        name.maximumNumberOfLines = 2
        name.lineBreakMode = .byWordWrapping
        name.cell?.truncatesLastVisibleLine = true
        detail.font = .systemFont(ofSize: 10)
        detail.textColor = .secondaryLabelColor
        detail.alignment = .center
        for sub in [backdrop, icon, pill, name, detail] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(sub)
        }
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        labels = [
            backdrop.topAnchor.constraint(equalTo: view.topAnchor),
            backdrop.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            backdrop.widthAnchor.constraint(equalTo: backdrop.heightAnchor),
            backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -50),
            name.topAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: 3),
            name.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            name.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -8),
            detail.topAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            detail.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            detail.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor),
        ]
        tight = [
            backdrop.topAnchor.constraint(equalTo: view.topAnchor),
            backdrop.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ]
        NSLayoutConstraint.activate([
            icon.topAnchor.constraint(equalTo: backdrop.topAnchor, constant: 5),
            icon.bottomAnchor.constraint(equalTo: backdrop.bottomAnchor, constant: -5),
            icon.leadingAnchor.constraint(equalTo: backdrop.leadingAnchor, constant: 5),
            icon.trailingAnchor.constraint(equalTo: backdrop.trailingAnchor, constant: -5),
            pill.topAnchor.constraint(equalTo: name.topAnchor, constant: -1),
            pill.bottomAnchor.constraint(equalTo: name.bottomAnchor, constant: 1),
            pill.leadingAnchor.constraint(equalTo: name.leadingAnchor, constant: -3),
            pill.trailingAnchor.constraint(equalTo: name.trailingAnchor, constant: 3),
        ])
        (view as? TileView)?.onAppearance = { [weak self] in self?.paint() }
    }

    func show(_ node: Node, strip: Bool) {
        NSLayoutConstraint.deactivate(strip ? labels : tight)
        NSLayoutConstraint.activate(strip ? tight : labels)
        name.isHidden = strip
        pill.isHidden = strip
        name.stringValue = node.name
        view.toolTip = node.name
        view.alphaValue = node.isHidden ? 0.55 : 1
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.cell)
        view.setAccessibilityLabel("\(node.name), \(node.kind)")
        let size = node.pixels
        detail.stringValue = node.isFolder ? (node.children.map { Show.count($0.count, "item") } ?? "")
            : size.width > 0 ? "\(Int(size.width)) × \(Int(size.height))" : Show.size(node.size)
        detail.isHidden = strip
        icon.show(node)
        paint()
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        icon.clear()
    }

    override var isSelected: Bool { didSet { paint() } }
    override var highlightState: NSCollectionViewItem.HighlightState { didSet { paint() } }

    private func paint() {
        guard isViewLoaded else { return }
        let on = highlightState == .forSelection || (isSelected && highlightState != .forDeselection)
        let target = highlightState == .asDropTarget
        view.effectiveAppearance.performAsCurrentDrawingAppearance {
            backdrop.layer?.backgroundColor = on || target ? NSColor.unemphasizedSelectedContentBackgroundColor.cgColor : nil
            pill.layer?.backgroundColor = on || target ? NSColor.selectedContentBackgroundColor.cgColor : nil
        }
        if !name.isRenaming { name.textColor = on || target ? .alternateSelectedControlTextColor : .labelColor }
    }
}

/// Tells its owner to repaint when the Mac switches between light and dark.
private final class TileView: NSView {
    var onAppearance: (() -> Void)?
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onAppearance?()
    }
}
