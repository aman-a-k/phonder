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

    func location(of node: Node) -> URL {
        folder.appendingPathComponent(Thumbnails.key(node), isDirectory: true)
            .appendingPathComponent(node.name.replacingOccurrences(of: "/", with: "_"))
    }

    func existing(_ node: Node) -> URL? {
        let url = location(of: node)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func fetch(_ node: Node, quiet: Bool = false) async -> URL? {
        if let url = existing(node) { return url }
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

/// Quick Look for phone files. A file is copied over the first time it is looked at.
@MainActor
final class QuickLook: NSObject, QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    static let shared = QuickLook()

    private var urls: [URL] = []
    private var fetching: Task<Void, Never>?
    weak var browser: Browser?

    var isOpen: Bool { QLPreviewPanel.sharedPreviewPanelExists() && QLPreviewPanel.shared().isVisible }

    func toggle(_ nodes: [Node], in browser: Browser) {
        if isOpen {
            QLPreviewPanel.shared().orderOut(nil)
            return
        }
        self.browser = browser
        load(nodes, open: true)
    }

    /// Follows the selection while the panel is open.
    func selectionChanged(_ nodes: [Node], in browser: Browser) {
        guard isOpen, self.browser === browser else { return }
        load(nodes, open: false)
    }

    private func load(_ nodes: [Node], open: Bool) {
        let files = nodes.filter { !$0.isFolder }.prefix(20)
        fetching?.cancel()
        guard !files.isEmpty else {
            // A folder was selected: don't leave the previous file showing.
            urls = []
            if !open { QLPreviewPanel.shared().reloadData() }
            return
        }
        fetching = Task {
            // A quick run through the arrow keys shouldn't copy every file on the way.
            if !open { try? await Task.sleep(nanoseconds: 200_000_000) }
            var ready: [URL] = []
            for node in files {
                if Task.isCancelled { return }
                if let url = await LocalCopies.shared.fetch(node, quiet: !open) { ready.append(url) }
            }
            guard !Task.isCancelled, !ready.isEmpty else { return }
            urls = ready
            guard let panel = QLPreviewPanel.shared() else { return }
            if open { panel.makeKeyAndOrderFront(nil) }
            if panel.dataSource === self {
                panel.reloadData()
                panel.currentPreviewItemIndex = 0
            }
        }
    }

    /// macOS hands the shared panel to whichever window is in front.
    func takeControl(of panel: QLPreviewPanel, for browser: Browser) {
        panel.dataSource = self
        panel.delegate = self
        guard self.browser !== browser else { return }
        self.browser = browser
        load(browser.selected, open: false)
    }

    func giveUpControl(of panel: QLPreviewPanel) {
        guard panel.dataSource === self else { return }
        panel.dataSource = nil
        panel.delegate = nil
    }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { urls.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        urls[index] as NSURL
    }

    /// Arrow keys keep moving through the folder behind the panel.
    func previewPanel(_ panel: QLPreviewPanel!, handle event: NSEvent!) -> Bool {
        guard event.type == .keyDown, urls.count <= 1, let view = browser?.focusTarget else { return false }
        guard [123, 124, 125, 126].contains(event.keyCode) else { return false }
        view.keyDown(with: event)
        return true
    }
}
