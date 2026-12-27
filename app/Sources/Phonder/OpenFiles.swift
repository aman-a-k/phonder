import AppKit
import Quartz

/// Copies of phone files on this Mac, for opening and for Quick Look.
@MainActor
final class LocalCopies {
    static let shared = LocalCopies()

    private let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("com.phonder.app/Files", isDirectory: true)

    /// Removes copies from earlier days. Recent ones may still be open in another app.
    func tidy() {
        let old = Date().addingTimeInterval(-3 * 86400)
        let items = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for item in items {
            let date = try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            if (date ?? .distantPast) < old { try? FileManager.default.removeItem(at: item) }
        }
    }

    /// A new, empty place for copies that go to another app.
    func scratch() -> URL {
        let place = folder.appendingPathComponent("for-apps-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        return place
    }

    /// How much space the copies and small pictures use on this Mac.
    nonisolated static func usedSpace() async -> Int64 {
        let top = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("com.phonder.app")
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey]
        guard let all = FileManager.default.enumerator(at: top, includingPropertiesForKeys: Array(keys)) else { return 0 }
        var sum: Int64 = 0
        while let file = all.nextObject() as? URL {
            sum += Int64((try? file.resourceValues(forKeys: keys).totalFileAllocatedSize) ?? 0)
        }
        return sum
    }

    /// Removes the copies. They are read from the phone again when they are needed.
    func clear() {
        for item in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: item)
        }
        Thumbnails.shared.clearSaved()
    }

    func location(of node: Node) -> URL {
        folder.appendingPathComponent(Thumbnails.exactKey(node), isDirectory: true)
            .appendingPathComponent(node.name.replacingOccurrences(of: "/", with: "_"))
    }

    func existing(_ node: Node) -> URL? {
        let url = location(of: node)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// Files up to this size are copied ahead of time, in well under a second on most phones.
    private static let smallFile: Int64 = 25_000_000
    private var preparing: [String: Task<URL?, Never>] = [:]

    static func isSmall(_ node: Node) -> Bool { !node.isFolder && node.size > 0 && node.size <= smallFile }

    /// Copies a small file without showing progress. Works while a longer copy is running, and
    /// asking twice for the same file reads it once.
    func prepare(_ node: Node) async -> URL? {
        if let url = existing(node) { return url }
        guard Self.isSmall(node) else { return nil }
        let key = Thumbnails.exactKey(node)
        if let running = preparing[key] { return await running.value }
        let url = location(of: node)
        let task = Task { () -> URL? in
            guard let data = await PhoneFile.readAll(node) else { return nil }
            return await Self.save(data, to: url) ? url : nil
        }
        preparing[key] = task
        let result = await task.value
        preparing[key] = nil
        return result
    }

    nonisolated private static func save(_ data: Data, to url: URL) async -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    func fetch(_ node: Node, quiet: Bool = false) async -> URL? {
        if let url = await prepare(node) { return url }
        let url = location(of: node)
        let result = await TransferCenter.shared.run(
            "Getting “\(node.name)” from the phone", symbol: "arrow.down.circle", op: "download",
            ["phone": node.key.phone, "to": url.deletingLastPathComponent().path, "clash": Clash.replace.rawValue,
             "items": [node.reference.merging(["as": url.lastPathComponent]) { $1 }]],
            quiet: quiet
        )
        return result == nil ? nil : existing(node)
    }
}

/// Opens phone files in Mac apps, and offers to put edited files back on the phone.
@MainActor
final class Opener {
    static let shared = Opener()

    private struct Watched {
        let node: Node
        let url: URL
        var saved: Date
    }

    private var watched: [Watched] = []
    private var timer: Timer?

    func open(_ nodes: [Node], with app: URL? = nil) {
        Task {
            for node in nodes where !node.isFolder {
                guard let url = await LocalCopies.shared.fetch(node) else { return }
                watch(node, url)
                if let app {
                    _ = try? await NSWorkspace.shared.open([url], withApplicationAt: app, configuration: .init())
                } else if !NSWorkspace.shared.open(url) {
                    Problems.alert("No app on this Mac can open “\(node.name)”.",
                                   "You can still save it to your Mac or look at it with Quick Look.")
                }
            }
        }
    }

    private func date(_ url: URL) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func watch(_ node: Node, _ url: URL) {
        guard !watched.contains(where: { $0.url == url }), let saved = date(url) else { return }
        watched.append(Watched(node: node, url: url, saved: saved))
        if timer == nil {
            timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
                MainActor.assumeIsolated { Opener.shared.check() }
            }
        }
    }

    private func check() {
        for index in watched.indices {
            let file = watched[index]
            guard let now = date(file.url), now != file.saved else { continue }
            watched[index].saved = now
            guard let folder = file.node.parent, PhoneStore.shared.phone(file.node.key.phone) != nil else { continue }
            let alert = NSAlert()
            alert.messageText = "“\(file.node.name)” was changed on this Mac."
            alert.informativeText = "Do you want to replace the version on your phone with the changed one?"
            alert.addButton(withTitle: "Update on Phone")
            alert.addButton(withTitle: "Not Now")
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            Task {
                await TransferCenter.shared.run(
                    "Updating “\(file.node.name)”", symbol: "arrow.up.circle", op: "upload",
                    ["to": folder.place, "clash": Clash.replace.rawValue,
                     "items": [["path": file.url.path, "as": file.node.name]]]
                )
                PhoneStore.shared.filesChanged(on: file.node.key.phone)
            }
            return
        }
    }
}

/// One file in the Quick Look panel. It starts as the small picture already on screen and becomes the
/// real file once that has arrived from the phone.
@MainActor
final class PreviewItem: NSObject, @preconcurrency QLPreviewItem {
    let node: Node
    private(set) var isComplete: Bool
    private var url: URL?

    init(_ node: Node) {
        self.node = node
        url = LocalCopies.shared.existing(node)
        isComplete = url != nil
        super.init()
        if url == nil { url = Thumbnails.shared.standIn(for: node) }
    }

    func complete(with url: URL) {
        self.url = url
        isComplete = true
    }

    /// Quick Look shows that it is loading while this is `nil`.
    var previewItemURL: URL! { url }
    var previewItemTitle: String! { node.name }
}

/// Quick Look for phone files.
@MainActor
final class QuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLook()

    private var items: [PreviewItem] = []
    private var fetching: Task<Void, Never>?
    weak var browser: Browser?

    var isOpen: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }

    /// Kept, because closing a preview that was never in a window raises an exception.
    private var warmingUp: QLPreviewView?

    /// The first preview of a run is slow, because macOS loads its picture viewer then. Showing a
    /// picture to nobody shortly after launch gets that out of the way.
    func warmUp() {
        Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            let picture = FileManager.default.temporaryDirectory.appendingPathComponent("phonder-warm-up.png")
            let icon = NSApp.applicationIconImage.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
            try? icon?.representation(using: .png, properties: [:])?.write(to: picture)
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    _ = QLPreviewPanel.shared()
                    self.warmingUp = QLPreviewView(frame: NSRect(x: 0, y: 0, width: 200, height: 200), style: .normal)
                    self.warmingUp?.previewItem = picture as NSURL
                }
            }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            try? FileManager.default.removeItem(at: picture)
        }
    }

    func toggle(_ nodes: [Node], in browser: Browser) {
        if isOpen, wantsOpen { return close() }
        wantsOpen = true
        self.browser = browser
        load(nodes, open: true)
    }

    /// Whether the person wants the panel open, which it isn't yet or still is while it zooms.
    private var wantsOpen = false

    /// A panel that is still zooming open can ignore being closed, so this makes sure.
    private func close(attempts: Int = 4) {
        wantsOpen = false
        QLPreviewPanel.shared().orderOut(nil)
        guard attempts > 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if !self.wantsOpen, self.isOpen { self.close(attempts: attempts - 1) }
        }
    }

    /// Follows the selection while the panel is open, and otherwise gets ready for the space bar.
    func selectionChanged(_ nodes: [Node], in browser: Browser) {
        if isOpen {
            if self.browser === browser { load(nodes, open: false) }
            return
        }
        fetching?.cancel()
        guard nodes.count == 1, LocalCopies.isSmall(nodes[0]) else { return }
        fetching = Task {
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            if Thumbnails.shared.cached(nodes[0]) == nil { Thumbnails.shared.iconFile(for: nodes[0]) }
            _ = await LocalCopies.shared.prepare(nodes[0])
        }
    }

    private func load(_ nodes: [Node], open: Bool) {
        let files = nodes.filter { !$0.isFolder }.prefix(20)
        fetching?.cancel()
        guard !files.isEmpty else {
            // A folder was selected: don't leave the previous file showing.
            items = []
            if !open { QLPreviewPanel.shared().reloadData() }
            return
        }
        let wanted = files.map(PreviewItem.init)
        items = wanted
        guard let panel = QLPreviewPanel.shared() else { return }
        let hasControl = panel.dataSource === self
        if open { panel.makeKeyAndOrderFront(nil) }
        // A panel that is just opening asks for its items by itself.
        if hasControl {
            panel.reloadData()
            panel.currentPreviewItemIndex = 0
        }
        fetching = Task {
            // A quick run through the arrow keys shouldn't copy every file on the way.
            if !open, wanted.contains(where: { !$0.isComplete }) { try? await Task.sleep(nanoseconds: 120_000_000) }
            for item in wanted where !item.isComplete {
                if Task.isCancelled { return }
                guard let url = await LocalCopies.shared.fetch(item.node, quiet: !open) else { continue }
                if Task.isCancelled { return }
                item.complete(with: url)
                // Quick Look waits in the run loop for a file to load. Inside a task that would block
                // the main queue its answer comes through, and freeze the app until it gives up.
                RunLoop.main.perform(inModes: [.common]) {
                    MainActor.assumeIsolated {
                        guard self.isOpen, self.items.contains(where: { $0 === item }) else { return }
                        if panel.currentPreviewItem === item { panel.refreshCurrentPreviewItem() }
                    }
                }
            }
            if wanted.count == 1 { await prepareNeighbours(of: wanted[0].node) }
        }
    }

    /// The next and previous files are the likeliest to be looked at next.
    private func prepareNeighbours(of node: Node) async {
        guard let around = browser?.shownItems, let index = around.firstIndex(where: { $0.key == node.key }) else { return }
        for next in [index + 1, index - 1] where around.indices.contains(next) {
            if Task.isCancelled { return }
            _ = await LocalCopies.shared.prepare(around[next])
        }
    }

    /// macOS hands the shared panel to whichever window is in front.
    func takeControl(of panel: QLPreviewPanel, for browser: Browser) {
        panel.dataSource = self
        panel.delegate = self
        guard self.browser !== browser else { return }
        self.browser = browser
        guard isOpen else { return }
        load(browser.selected, open: false)
    }

    func giveUpControl(of panel: QLPreviewPanel) {
        guard panel.dataSource === self else { return }
        panel.dataSource = nil
        panel.delegate = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { items[index] }

    /// The panel grows out of the file's icon and shrinks back into it.
    func previewPanel(_ panel: QLPreviewPanel!, sourceFrameOnScreenFor item: QLPreviewItem!) -> NSRect {
        guard let item = item as? PreviewItem, let icon = icon(of: item.node, in: browser), let window = icon.window else { return .zero }
        return window.convertToScreen(icon.convert(icon.pictureFrame, to: nil))
    }

    func previewPanel(
        _ panel: QLPreviewPanel!, transitionImageFor item: QLPreviewItem!, contentRect: UnsafeMutablePointer<NSRect>!
    ) -> Any! {
        (item as? PreviewItem).flatMap { icon(of: $0.node, in: browser)?.image }
    }

    /// The icon that stands for a file on screen, if it is in view.
    func icon(of node: Node, in browser: Browser?) -> FileIconView? {
        func search(_ view: NSView) -> FileIconView? {
            if let icon = view as? FileIconView {
                return icon.node?.key == node.key && !icon.visibleRect.isEmpty ? icon : nil
            }
            for sub in view.subviews where !sub.isHidden {
                if let found = search(sub) { return found }
            }
            return nil
        }
        return browser?.fileView.flatMap { search($0.view) }
    }

    /// Arrow keys keep moving through the folder behind the panel.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, items.count <= 1, let view = browser?.focusTarget else { return false }
        guard [123, 124, 125, 126].contains(event.keyCode) else { return false }
        view.keyDown(with: event)
        return true
    }
}
