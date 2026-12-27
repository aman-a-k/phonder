import AVKit
import AppKit

/// A large picture with the folder's other items in a row below it.
final class GalleryViewController: NSViewController, FileView {
    weak var browser: Browser? { didSet { strip.browser = browser } }
    private let strip = IconsViewController(strip: true)
    private let stage = StageView()
    private let info = InfoView()

    var focusTarget: NSView { strip.focusTarget }
    var selected: [Node] { strip.selected }
    var visibleFolders: [Node] { strip.visibleFolders }
    var activeFolder: Node? { strip.activeFolder }

    override func loadView() {
        view = NSView()
        addChild(strip)
        let line = NSBox()
        line.boxType = .separator
        for sub in [stage, info, line, strip.view] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(sub)
        }
        NSLayoutConstraint.activate([
            stage.topAnchor.constraint(equalTo: view.topAnchor),
            stage.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stage.trailingAnchor.constraint(equalTo: info.leadingAnchor),
            stage.bottomAnchor.constraint(equalTo: line.topAnchor),
            info.topAnchor.constraint(equalTo: view.topAnchor),
            info.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            info.bottomAnchor.constraint(equalTo: line.topAnchor),
            info.widthAnchor.constraint(equalToConstant: 230),
            line.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.view.topAnchor.constraint(equalTo: line.bottomAnchor),
            strip.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            strip.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            strip.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            strip.view.heightAnchor.constraint(equalToConstant: 96),
        ])
        strip.onSelect = { [weak self] in self?.update() }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        stage.show(nil)
    }

    private func update() {
        let node = selected.count == 1 ? selected[0] : nil
        stage.show(node)
        info.show(node)
    }

    func display(_ folder: Node?, items: [Node]) {
        strip.display(folder, items: items)
        update()
    }

    func refresh(items: [Node]) {
        strip.refresh(items: items)
        update()
    }

    func select(_ keys: Set<Node.Key>) { strip.select(keys) }

    /// There is no name to edit in this view, so ask for one.
    func beginRename(_ node: Node) {
        let alert = NSAlert()
        alert.messageText = "Rename “\(node.name)”"
        let field = NSTextField(string: node.name)
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty, name != node.name { browser?.rename(node, to: name) }
    }
}

/// Shows one item as large as it fits. Videos play straight from the phone.
final class StageView: NSView {
    private let picture = FileIconView(frame: .zero)
    private let player = AVPlayerView()
    private var shown: Node.Key?
    private var loading: Task<Void, Never>?
    private var media: PhoneMediaLoader?

    override init(frame: NSRect) {
        super.init(frame: frame)
        player.controlsStyle = .inline
        player.isHidden = true
        for sub in [picture, player] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            addSubview(sub)
            NSLayoutConstraint.activate([
                sub.topAnchor.constraint(equalTo: topAnchor, constant: 16),
                sub.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
                sub.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
                sub.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            ])
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ node: Node?) {
        guard node?.key != shown else { return }
        shown = node?.key
        loading?.cancel()
        player.player?.pause()
        player.player = nil
        media?.stop()
        media = nil
        player.isHidden = true
        picture.isHidden = false
        guard let node else { return picture.clear() }
        picture.show(node)
        guard node.isImage || node.isVideo || node.isPDF else { return }
        loading = Task {
            // Skip items that are only passed on the way to another one.
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            if node.isVideo {
                let loader = PhoneMediaLoader(node)
                media = loader
                player.player = AVPlayer(playerItem: AVPlayerItem(asset: loader.asset))
                player.isHidden = false
                picture.isHidden = true
            } else if node.size < 60_000_000, let data = await Self.contents(of: node), !Task.isCancelled,
                      let image = await Self.decode(data, isPDF: node.isPDF), !Task.isCancelled {
                picture.image = NSImage(cgImage: image, size: .zero)
            }
        }
    }

    /// Keeps small files for Quick Look, which is often opened next.
    private static func contents(of node: Node) async -> Data? {
        if let url = await LocalCopies.shared.prepare(node), let data = try? Data(contentsOf: url) { return data }
        return await PhoneFile.readAll(node)
    }

    nonisolated private static func decode(_ data: Data, isPDF: Bool) async -> CGImage? {
        if isPDF { return await Thumbnails.firstPage(of: data, pixels: 2400) }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 3000,
        ] as CFDictionary)
    }
}

/// Name, kind, size and dates of one item.
final class InfoView: NSView {
    private let name = NSTextField(wrappingLabelWithString: "")
    private let kind = NSTextField(labelWithString: "")
    private let facts = NSGridView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        name.font = .boldSystemFont(ofSize: 14)
        name.lineBreakMode = .byCharWrapping
        name.maximumNumberOfLines = 4
        kind.textColor = .secondaryLabelColor
        facts.rowSpacing = 5
        facts.columnSpacing = 8
        let stack = NSStackView(views: [name, kind, facts])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.setCustomSpacing(14, after: kind)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 18),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ node: Node?) {
        while facts.numberOfRows > 0 {
            let row = facts.row(at: 0)
            for index in 0..<row.numberOfCells { row.cell(at: index).contentView?.removeFromSuperview() }
            facts.removeRow(at: 0)
        }
        isHidden = node == nil
        guard let node else { return }
        name.stringValue = node.name
        kind.stringValue = node.isFolder ? node.kind : "\(node.kind) – \(Show.size(node.size))"
        var rows: [(String, String)] = []
        if node.created != nil { rows.append(("Created", Show.date(node.created))) }
        rows.append(("Modified", Show.date(node.modified)))
        if node.pixels.width > 0 { rows.append(("Size", "\(Int(node.pixels.width)) × \(Int(node.pixels.height))")) }
        for (title, value) in rows {
            let left = NSTextField(labelWithString: title)
            left.textColor = .secondaryLabelColor
            let right = NSTextField(wrappingLabelWithString: value)
            for label in [left, right] { label.font = .systemFont(ofSize: 11) }
            right.preferredMaxLayoutWidth = 130
            facts.addRow(with: [left, right])
        }
    }
}

/// The last column when a single file is selected.
final class PreviewColumn: NSView {
    init(_ node: Node) {
        super.init(frame: .zero)
        let stage = StageView()
        let info = InfoView()
        stage.show(node)
        info.show(node)
        for sub in [stage, info] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            addSubview(sub)
            sub.leadingAnchor.constraint(equalTo: leadingAnchor).isActive = true
            sub.trailingAnchor.constraint(equalTo: trailingAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            stage.topAnchor.constraint(equalTo: topAnchor),
            stage.heightAnchor.constraint(equalTo: heightAnchor, multiplier: 0.55),
            info.topAnchor.constraint(equalTo: stage.bottomAnchor),
            info.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        self.stage = stage
    }

    private var stage: StageView?

    required init?(coder: NSCoder) { fatalError("not used") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stage?.show(nil) }
    }
}
