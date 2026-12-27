import AppKit

enum ViewMode: Int, CaseIterable {
    case icons, list, columns, gallery

    var title: String { ["as Icons", "as List", "as Columns", "as Gallery"][rawValue] }
    var symbol: String { ["square.grid.2x2", "list.bullet", "rectangle.split.3x1", "squares.below.rectangle"][rawValue] }
}

/// One way of showing a folder.
@MainActor
protocol FileView: NSViewController {
    var browser: Browser? { get set }
    /// The view that takes the keyboard.
    var focusTarget: NSView { get }
    var selected: [Node] { get }
    /// Every folder on screen, so that changes on the phone show up in all of them.
    var visibleFolders: [Node] { get }
    /// Where new items go.
    var activeFolder: Node? { get }

    /// Shows a different folder or search.
    func display(_ folder: Node?, items: [Node])
    /// Updates what is shown and keeps the selection and scroll position.
    func refresh(items: [Node])
    func select(_ keys: Set<Node.Key>)
    func beginRename(_ node: Node)
}

extension FileView {
    /// Selects the item under the mouse for a context menu, unless it is already part of the selection.
    func menuSelection(row: Int, isSelected: Bool, select: () -> Void, clear: () -> Void) -> NSMenu? {
        if row < 0 { clear() } else if !isSelected { select() }
        view.window?.makeFirstResponder(focusTarget)
        return browser?.contextMenu()
    }
}

/// An item's name. It is plain text until the person renames the item.
final class NameField: NSTextField, NSTextFieldDelegate {
    private var original = ""
    private var commit: ((String) -> Void)?
    private weak var returnFocus: NSView?

    convenience init() {
        self.init(labelWithString: "")
        lineBreakMode = .byTruncatingMiddle
        cell?.usesSingleLineMode = true
        font = .systemFont(ofSize: 13)
        delegate = self
    }

    func edit(isFolder: Bool, returnFocus: NSView, commit: @escaping (String) -> Void) {
        original = stringValue
        self.commit = commit
        self.returnFocus = returnFocus
        isEditable = true
        isSelectable = true
        isBezeled = false
        drawsBackground = true
        backgroundColor = .textBackgroundColor
        textColor = .textColor
        focusRingType = .default
        window?.makeFirstResponder(self)
        // Finder selects the name without its extension.
        let name = original as NSString
        let stem = isFolder ? name : name.deletingPathExtension as NSString
        currentEditor()?.selectedRange = NSRange(location: 0, length: stem.length)
    }

    var isRenaming: Bool { commit != nil }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard selector == #selector(cancelOperation(_:)) else { return false }
        stringValue = original
        window?.makeFirstResponder(returnFocus)
        return true
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let commit else { return }
        self.commit = nil
        isEditable = false
        isSelectable = false
        drawsBackground = false
        let name = stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == original {
            stringValue = original
        } else {
            commit(name)
        }
        let focus = returnFocus
        DispatchQueue.main.async { [weak self] in
            guard let window = self?.window, let focus, focus.window === window else { return }
            window.makeFirstResponder(focus)
        }
    }
}

/// A cell that shows an item's name.
protocol NamedCell: NSView {
    var field: NameField { get }
}

/// Starts a rename when the name of the only selected item is clicked again, as Finder does.
@MainActor
final class SlowClick {
    private var pending: DispatchWorkItem?

    /// `isCandidate` says whether the item was already the only selected one before this click.
    func track(_ event: NSEvent, isCandidate: Bool, mouseDown: () -> Void, rename: @escaping () -> Void) {
        pending?.cancel()
        pending = nil
        let start = NSEvent.mouseLocation
        mouseDown()
        let end = NSEvent.mouseLocation
        let plain = event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty
        guard isCandidate, plain, event.clickCount == 1, hypot(end.x - start.x, end.y - start.y) < 4 else { return }
        let work = DispatchWorkItem { MainActor.assumeIsolated { rename() } }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval, execute: work)
    }

    func cancel() { pending?.cancel() }
}

extension NSTableView {
    /// Whether a click hits the name of the only selected row.
    func hitsSelectedName(_ event: NSEvent) -> Bool {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        guard row >= 0, selectedRowIndexes == [row], window?.firstResponder === self,
              let cell = view(atColumn: column(at: point), row: row, makeIfNecessary: false) as? NamedCell else { return false }
        var frame = cell.convert(cell.field.frame, to: self)
        frame.size.width = min(frame.width, cell.field.intrinsicContentSize.width)
        return frame.contains(point)
    }
}

/// A file's icon, replaced by a picture of its contents once that has been read from the phone.
final class FileIconView: NSImageView {
    private var cancel: (() -> Void)?
    private(set) var node: Node?
    private(set) var showsPicture = false
    var onPicture: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        imageScaling = .scaleProportionallyUpOrDown
        unregisterDraggedTypes()
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentHuggingPriority(.init(1), for: .vertical)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .vertical)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ node: Node) {
        if showsPicture, let old = self.node, node.hasPicture, Thumbnails.key(old) == Thumbnails.key(node) {
            self.node = node
            return
        }
        clear()
        self.node = node
        image = node.icon
        cancel = Thumbnails.shared.request(node) { [weak self] picture in
            guard let self, let picture else { return }
            self.image = picture
            self.showsPicture = true
            self.onPicture?()
        }
    }

    func clear() {
        cancel?()
        cancel = nil
        node = nil
        showsPicture = false
        image = nil
    }

    /// Where the picture itself is drawn, without the empty space around it.
    var pictureFrame: NSRect {
        guard let size = image?.size, size.width > 0, size.height > 0 else { return bounds }
        let scale = min(bounds.width / size.width, bounds.height / size.height)
        let (width, height) = (size.width * scale, size.height * scale)
        return NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2, width: width, height: height)
    }

    // Clicks belong to the row or tile that holds the icon.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
