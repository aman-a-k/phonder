import AppKit
import SwiftUI

/// The part of the window to the right of the sidebar.
final class ContentViewController: NSViewController {
    enum Message {
        case loading
        case text(String)
    }

    weak var browser: Browser?
    let path = PathBar()
    let status = StatusBar()
    private(set) var fileView: FileView?
    private let stage = NSView()
    private let paneHolder = NSView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private var pane: PreviewColumn?
    private var paneItem: Node.Key?
    /// What covers the files: the welcome screen or the overview.
    private var welcome: NSView?
    private var cover = ""
    private var shownMode: ViewMode?

    override func loadView() {
        view = NSView()
        path.onOpen = { [weak self] in self?.browser?.go(to: $0) }
        status.onSize = { [weak self] in self?.browser?.iconSize = $0 }
        status.iconSize = browser?.iconSize ?? 72
        let middle = NSStackView(views: [stage, paneHolder])
        middle.orientation = .horizontal
        middle.spacing = 0
        middle.detachesHiddenViews = true
        paneHolder.widthAnchor.constraint(equalToConstant: 250).isActive = true
        stage.setContentHuggingPriority(.init(1), for: .horizontal)
        let stack = NSStackView(views: [middle, path, status])
        stack.orientation = .vertical
        stack.spacing = 0
        stack.distribution = .fill
        stack.detachesHiddenViews = true
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        middle.setContentHuggingPriority(.init(1), for: .vertical)
        message.alignment = .center
        message.textColor = .secondaryLabelColor
        message.font = .systemFont(ofSize: 15)
        message.isSelectable = false
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        for sub in [message, spinner] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            stage.addSubview(sub)
        }
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            middle.widthAnchor.constraint(equalTo: stack.widthAnchor),
            stage.heightAnchor.constraint(equalTo: middle.heightAnchor),
            paneHolder.heightAnchor.constraint(equalTo: middle.heightAnchor),
            path.widthAnchor.constraint(equalTo: stack.widthAnchor),
            status.widthAnchor.constraint(equalTo: stack.widthAnchor),
            message.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            message.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
            message.widthAnchor.constraint(lessThanOrEqualTo: stage.widthAnchor, constant: -60),
            spinner.centerXAnchor.constraint(equalTo: stage.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: stage.centerYAnchor),
        ])
        updateBars()
    }

    private func fill(_ sub: NSView) {
        sub.translatesAutoresizingMaskIntoConstraints = false
        stage.addSubview(sub, positioned: .below, relativeTo: message)
        NSLayoutConstraint.activate([
            sub.topAnchor.constraint(equalTo: stage.topAnchor),
            sub.bottomAnchor.constraint(equalTo: stage.bottomAnchor),
            sub.leadingAnchor.constraint(equalTo: stage.leadingAnchor),
            sub.trailingAnchor.constraint(equalTo: stage.trailingAnchor),
        ])
    }

    func setIconSize(_ size: CGFloat) {
        status.iconSize = size
        browser?.iconSize = size
    }

    func setMode(_ mode: ViewMode) {
        _ = view
        guard mode != shownMode else { return }
        shownMode = mode
        if let old = fileView {
            old.view.removeFromSuperview()
            old.removeFromParent()
        }
        let new: FileView
        switch mode {
        case .icons: new = IconsViewController()
        case .list: new = ListViewController()
        case .columns: new = ColumnsViewController()
        case .gallery: new = GalleryViewController()
        }
        new.browser = browser
        addChild(new)
        fill(new.view)
        new.view.isHidden = welcome != nil
        fileView = new
        updateBars()
        view.layoutSubtreeIfNeeded()
    }

    func showWelcome() {
        show(WelcomeView(), as: "welcome")
    }

    /// Covers the files with something else until `showFiles`.
    func show<Cover: View>(_ new: Cover, as name: String) {
        setMessage(nil)
        fileView?.view.isHidden = true
        guard welcome == nil || cover != name else { return }
        welcome?.removeFromSuperview()
        cover = name
        let hosting = NSHostingView(rootView: new)
        // The window decides the size, not the text.
        hosting.sizingOptions = []
        welcome = hosting
        fill(hosting)
        updateBars()
    }

    func showFiles() {
        welcome?.removeFromSuperview()
        welcome = nil
        fileView?.view.isHidden = false
        updateBars()
    }

    func setMessage(_ new: Message?) {
        spinner.stopAnimation(nil)
        message.stringValue = ""
        switch new {
        case .loading: spinner.startAnimation(nil)
        case .text(let text): message.stringValue = text
        case nil: break
        }
    }

    /// Fills Finder's preview pane, if it is open.
    func showPreview(_ node: Node?) {
        guard !paneHolder.isHidden, node?.key != paneItem else { return }
        paneItem = node?.key
        pane?.removeFromSuperview()
        pane = nil
        guard let node else { return }
        let new = PreviewColumn(node)
        new.translatesAutoresizingMaskIntoConstraints = false
        paneHolder.addSubview(new)
        NSLayoutConstraint.activate([
            new.topAnchor.constraint(equalTo: paneHolder.topAnchor),
            new.bottomAnchor.constraint(equalTo: paneHolder.bottomAnchor),
            new.leadingAnchor.constraint(equalTo: paneHolder.leadingAnchor),
            new.trailingAnchor.constraint(equalTo: paneHolder.trailingAnchor),
        ])
        pane = new
    }

    func updateBars() {
        // Columns and the gallery have a preview of their own.
        let fits = shownMode == .icons || shownMode == .list
        paneHolder.isHidden = !Preference.flag(Preference.showPreview) || welcome != nil || !fits
        if paneHolder.isHidden {
            pane?.removeFromSuperview()
            pane = nil
            paneItem = nil
        }
        path.isHidden = !Preference.flag(Preference.showPathBar) || welcome != nil
        status.isHidden = !Preference.flag(Preference.showStatusBar) || welcome != nil
    }
}

private func separator(on top: NSView) {
    let line = NSBox()
    line.boxType = .separator
    line.translatesAutoresizingMaskIntoConstraints = false
    top.addSubview(line)
    NSLayoutConstraint.activate([
        line.topAnchor.constraint(equalTo: top.topAnchor),
        line.leadingAnchor.constraint(equalTo: top.leadingAnchor),
        line.trailingAnchor.constraint(equalTo: top.trailingAnchor),
    ])
}

/// Where the shown item is. Double-click a folder to go there.
final class PathBar: NSView {
    var onOpen: ((Node) -> Void)?
    private let control = NSPathControl()
    private var trail: [Node] = []

    init() {
        super.init(frame: .zero)
        control.pathStyle = .standard
        control.isEditable = false
        control.focusRingType = .none
        control.controlSize = .small
        control.font = .systemFont(ofSize: 11)
        control.target = self
        control.doubleAction = #selector(opened)
        control.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        control.translatesAutoresizingMaskIntoConstraints = false
        control.setAccessibilityLabel("Path")
        addSubview(control)
        separator(on: self)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 26),
            control.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            control.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            control.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ trail: [Node], phone: Phone?) {
        self.trail = trail
        control.pathItems = trail.map { node in
            let item = NSPathControlItem()
            item.title = node.name
            let icon = node.icon.copy() as? NSImage
            icon?.size = NSSize(width: 14, height: 14)
            item.image = icon
            return item
        }
    }

    @objc private func opened() {
        guard let clicked = control.clickedPathItem,
              let index = control.pathItems.firstIndex(where: { $0 === clicked }), trail.indices.contains(index),
              trail[index].isFolder else { return }
        onOpen?(trail[index])
    }
}

/// The number of items, the free space, and the size of the icons.
final class StatusBar: NSView {
    var onSize: ((CGFloat) -> Void)?
    var iconSize: CGFloat {
        get { slider.doubleValue }
        set { slider.doubleValue = newValue }
    }

    private let label = NSTextField(labelWithString: "")
    private let slider = NSSlider(value: 72, minValue: 32, maxValue: 256, target: nil, action: nil)

    init() {
        super.init(frame: .zero)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        slider.controlSize = .mini
        slider.target = self
        slider.action = #selector(slid)
        slider.setAccessibilityLabel("Icon size")
        for sub in [label, slider] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            addSubview(sub)
        }
        separator(on: self)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 24),
            label.centerXAnchor.constraint(equalTo: centerXAnchor),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: 12),
            label.trailingAnchor.constraint(lessThanOrEqualTo: slider.leadingAnchor, constant: -12),
            slider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            slider.centerYAnchor.constraint(equalTo: centerYAnchor),
            slider.widthAnchor.constraint(equalToConstant: 80),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ text: String, sizeSlider: Bool) {
        label.stringValue = text
        slider.isHidden = !sizeSlider
    }

    @objc private func slid() { onSize?(slider.doubleValue) }
}
