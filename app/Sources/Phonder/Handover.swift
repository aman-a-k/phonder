import AppKit

/// Gives phone files to other apps as ordinary files on this Mac.
@MainActor
enum Handover {
    /// Copies items to a private folder on this Mac, or uses copies that are there already.
    static func bring(_ nodes: [Node]) async -> [URL] {
        let nodes = FileActions.topmost(nodes).filter { !$0.isRoot }
        guard let phone = nodes.first?.key.phone else { return [] }
        if nodes.allSatisfy({ LocalCopies.shared.existing($0) != nil || LocalCopies.isSmall($0) }) {
            var urls: [URL] = []
            for node in nodes {
                if let url = await LocalCopies.shared.fetch(node) { urls.append(url) }
            }
            return urls
        }
        let place = LocalCopies.shared.scratch()
        let what = nodes.count == 1 ? "“\(nodes[0].name)”" : Show.count(nodes.count, "item")
        let result = await TransferCenter.shared.run(
            "Getting \(what) from the phone", symbol: "arrow.down.circle", op: "download",
            ["phone": phone, "to": place.path, "clash": Clash.keepBoth.rawValue, "items": nodes.map(\.reference)])
        return (result?["saved"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
    }

    /// Puts a finished file where another app asked for it. Such an app may allow only this one
    /// file, under exactly this name, so nothing else is created next to it.
    nonisolated static func place(_ file: URL, at target: URL) async throws {
        let files = FileManager.default
        if files.fileExists(atPath: target.path) { try files.removeItem(at: target) }
        try files.copyItem(at: file, to: target)
    }
}

/// What ⌘C puts on the pasteboard. Within Phonder that is only a reference to the phone. Other apps
/// need real files, so those are fetched when the person switches to another app.
@MainActor
enum Clipboard {
    private static var nodes: [Node] = []
    private static var count = 0
    /// More than this isn't fetched just in case. It can still be dragged or saved.
    private static let limit: Int64 = 1_000_000_000

    static func put(_ new: [Node]) {
        nodes = new
        write([])
    }

    private static func write(_ urls: [URL]) {
        let board = NSPasteboard.general
        board.clearContents()
        board.writeObjects(nodes.enumerated().map { index, node in
            let item = NSPasteboardItem()
            item.setPropertyList(DraggedItem(node).plist, forType: .phoneItem)
            if urls.indices.contains(index) { item.setString(urls[index].absoluteString, forType: .fileURL) }
            item.setString(node.name, forType: .string)
            return item
        })
        count = board.changeCount
    }

    static func makeReady() async {
        let wanted = nodes
        guard !wanted.isEmpty, NSPasteboard.general.changeCount == count,
              PhoneStore.shared.phone(wanted[0].key.phone) != nil else { return }
        var bytes = wanted.reduce(0) { $0 + $1.size }
        if wanted.contains(where: \.isFolder) {
            let measured = try? await Engine.shared.call(
                "measure", ["phone": wanted[0].key.phone, "items": wanted.map(\.reference)])
            guard let measured else { return }
            bytes = measured.json.int("bytes")
        }
        guard bytes <= limit else { return }
        nodes = []
        let urls = await Handover.bring(wanted)
        // Something else may have been copied meanwhile.
        guard urls.count == wanted.count, NSPasteboard.general.changeCount == count else { return }
        nodes = wanted
        write(urls)
        nodes = []
    }
}
