import AppKit
import UniformTypeIdentifiers

extension NSPasteboard.PasteboardType {
    /// Items on a phone, for moving and copying within Phonder.
    static let phoneItem = NSPasteboard.PasteboardType("com.phonder.item")
}

/// An item on a phone, as carried by the pasteboard.
struct DraggedItem {
    let key: Node.Key
    let parent: Node.Key?
    let name: String
    let isFolder: Bool

    init(key: Node.Key, parent: Node.Key?, name: String, isFolder: Bool) {
        self.key = key
        self.parent = parent
        self.name = name
        self.isFolder = isFolder
    }

    @MainActor
    init(_ node: Node) {
        key = node.key
        parent = node.parent?.key
        name = node.name
        isFolder = node.isFolder
    }

    init?(_ plist: Any?) {
        guard let json = plist as? JSON, let phone = json["phone"] as? String else { return nil }
        key = .init(phone: phone, storage: json.id("storage"), handle: json.id("handle"))
        parent = json["parent"].map { _ in .init(phone: phone, storage: json.id("storage"), handle: json.id("parent")) }
        name = json.text("name")
        isFolder = json.flag("folder")
    }

    var reference: JSON { ["storage": key.storage, "handle": key.handle] }

    var knownReference: JSON {
        guard let parent else { return reference }
        return reference.merging(["known": ["name": name, "folder": isFolder, "parent": parent.handle] as JSON]) { $1 }
    }

    var plist: JSON {
        var json: JSON = [
            "phone": key.phone, "storage": NSNumber(value: key.storage), "handle": NSNumber(value: key.handle),
            "name": name, "folder": isFolder,
        ]
        if let parent { json["parent"] = NSNumber(value: parent.handle) }
        return json
    }

    static func read(from pasteboard: NSPasteboard) -> [DraggedItem] {
        (pasteboard.pasteboardItems ?? []).compactMap { DraggedItem($0.propertyList(forType: .phoneItem)) }
    }
}

/// Offers a phone item to other apps as a file that is copied from the phone once it is dropped.
final class PhoneItemProvider: NSFilePromiseProvider {
    private var item: DraggedItem?
    /// Its copy on this Mac, if there is one. Apps that can't wait for a file take this instead.
    fileprivate(set) var copy: URL?

    @MainActor
    static func make(_ node: Node) -> PhoneItemProvider {
        let provider = PhoneItemProvider(fileType: node.type.identifier, delegate: PromiseKeeper.shared)
        let item = DraggedItem(node)
        provider.item = item
        provider.userInfo = item
        provider.copy = LocalCopies.shared.existing(node)
        return provider
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        (copy == nil ? [] : [.fileURL]) + super.writableTypes(for: pasteboard) + [.phoneItem]
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        switch type {
        case .phoneItem: return item?.plist
        case .fileURL: return copy.flatMap { ($0 as NSURL).pasteboardPropertyList(forType: .fileURL) }
        default: return super.pasteboardPropertyList(forType: type)
        }
    }

    override func writingOptions(
        forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard
    ) -> NSPasteboard.WritingOptions {
        type == .phoneItem || type == .fileURL ? [] : super.writingOptions(forType: type, pasteboard: pasteboard)
    }
}

/// Delivers dropped items. Finder asks for each item separately, so requests that arrive together
/// are gathered into one copy.
final class PromiseKeeper: NSObject, NSFilePromiseProviderDelegate {
    static let shared = PromiseKeeper()

    fileprivate struct Promise {
        let item: DraggedItem
        let url: URL
        let copy: URL?
        let done: (Error?) -> Void
    }

    @MainActor private var waiting: [Promise] = []

    func filePromiseProvider(_ provider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        let name = (provider.userInfo as? DraggedItem)?.name ?? "Untitled"
        return name.replacingOccurrences(of: "/", with: "_")
    }

    func operationQueue(for provider: NSFilePromiseProvider) -> OperationQueue { .main }

    func filePromiseProvider(
        _ provider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void
    ) {
        guard let item = provider.userInfo as? DraggedItem else {
            return completionHandler(CocoaError(.fileWriteUnknown))
        }
        let copy = (provider as? PhoneItemProvider)?.copy
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.waiting.append(Promise(item: item, url: url, copy: copy, done: completionHandler))
                if self.waiting.count == 1 {
                    Task {
                        try? await Task.sleep(nanoseconds: 150_000_000)
                        await self.deliver()
                    }
                }
            }
        }
    }

    @MainActor
    private func deliver() async {
        let promises = waiting
        waiting = []
        let groups = Dictionary(grouping: promises) {
            "\($0.item.key.phone)\n\($0.url.deletingLastPathComponent().path)"
        }
        for group in groups.values {
            let folder = group[0].url.deletingLastPathComponent()
            if Self.isPrivate(folder) {
                await hand(over: group)
                continue
            }
            let what = group.count == 1 ? "“\(group[0].item.name)”" : Show.count(group.count, "item")
            let result = await TransferCenter.shared.run(
                "Copying \(what) to “\(FileManager.default.displayName(atPath: folder.path))”",
                symbol: "arrow.down.circle", op: "download",
                ["phone": group[0].item.key.phone, "to": folder.path, "clash": Clash.replace.rawValue,
                 "items": group.map { p in
                     p.item.reference.merging(["as": p.url.lastPathComponent]) { $1 }
                 }]
            )
            for promise in group {
                let arrived = result != nil && FileManager.default.fileExists(atPath: promise.url.path)
                promise.done(arrived ? nil : CocoaError(.userCancelled))
            }
        }
    }
}

extension PromiseKeeper {
    /// Whether a folder belongs to an app, such as WhatsApp, rather than to the person.
    private static func isPrivate(_ folder: URL) -> Bool {
        let path = folder.resolvingSymlinksInPath().path
        return ["/Library/", "/var/folders/", "/tmp/", "/private/"].contains { (path + "/").contains($0) }
    }

    /// Copies to a folder of Phonder's own first. macOS lets it create only the promised file in
    /// another app's folder, and not the unfinished one that a copy starts as.
    @MainActor
    private func hand(over group: [Promise]) async {
        let missing = group.filter { $0.copy == nil }
        let place = LocalCopies.shared.scratch()
        var arrived = true
        if !missing.isEmpty {
            let what = group.count == 1 ? "“\(group[0].item.name)”" : Show.count(group.count, "item")
            arrived = await TransferCenter.shared.run(
                "Copying \(what) to the other app", symbol: "arrow.down.circle", op: "download",
                ["phone": missing[0].item.key.phone, "to": place.path, "clash": Clash.replace.rawValue,
                 "items": missing.map { promise in
                     promise.item.reference.merging(["as": promise.url.lastPathComponent]) { $1 }
                 }]) != nil
        }
        for promise in group {
            let file = promise.copy ?? place.appendingPathComponent(promise.url.lastPathComponent)
            guard promise.copy != nil || (arrived && FileManager.default.fileExists(atPath: file.path)) else {
                promise.done(CocoaError(.userCancelled))
                continue
            }
            do {
                try await Handover.place(file, at: promise.url)
                promise.done(nil)
            } catch {
                promise.done(error)
                Problems.alert("“\(promise.item.name)” couldn’t be handed to the other app.",
                               "\(error.localizedDescription) Try right-clicking it and choosing Share, or save it to your Mac with ⌘S.")
            }
        }
        try? FileManager.default.removeItem(at: place)
    }
}

/// Accepts files dropped on, or pasted into, a folder on the phone.
@MainActor
enum Drop {
    static let types: [NSPasteboard.PasteboardType] =
        [.phoneItem, .fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { .init($0) }

    static func isWritable(_ folder: Node) -> Bool {
        PhoneStore.shared.phone(folder.key.phone)?.storage(folder.key.storage)?.writable ?? false
    }

    static func operation(for info: NSDraggingInfo, onto folder: Node?) -> NSDragOperation {
        guard let folder, folder.isFolder, isWritable(folder) else { return [] }
        let items = DraggedItem.read(from: info.draggingPasteboard)
        if items.isEmpty {
            return info.draggingSourceOperationMask.contains(.copy) ? .copy : .generic
        }
        // Not into itself, or into something inside it.
        let trail = Set(folder.trail.map(\.key))
        if items.contains(where: { trail.contains($0.key) }) { return [] }
        let samePhone = items.allSatisfy { $0.key.phone == folder.key.phone && $0.key.storage == folder.key.storage }
        let wantsCopy = NSEvent.modifierFlags.contains(.option) || !samePhone
        if !wantsCopy, items.allSatisfy({ $0.parent == folder.key }) { return [] }
        return wantsCopy ? .copy : .move
    }

    static func accept(_ info: NSDraggingInfo, into folder: Node, browser: Browser?) -> Bool {
        let copy = operation(for: info, onto: folder) == .copy
        return take(info.draggingPasteboard, into: folder, copy: copy, isFresh: true, browser: browser)
    }

    /// `isFresh` says that the items were picked up just now, so what is known about them still holds.
    @discardableResult
    static func take(
        _ pasteboard: NSPasteboard, into folder: Node, copy: Bool, isFresh: Bool = false, browser: Browser?
    ) -> Bool {
        let items = DraggedItem.read(from: pasteboard)
        if !items.isEmpty {
            Task {
                let added = await FileActions.relocate(items, to: folder, copy: copy, isFresh: isFresh)
                if !copy { (browser ?? Browser.front)?.canUndoMove(of: items, now: added, in: folder) }
                await browser?.reveal(added, in: folder)
            }
            return true
        }
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty {
            Task {
                let added = await FileActions.add(urls, to: folder)
                await browser?.reveal(added, in: folder)
            }
            return true
        }
        let promises = pasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
        guard !promises.isEmpty else { return false }
        receive(promises, into: folder, browser: browser)
        return true
    }

    /// Photos, Mail and browsers hand over files only once they are dropped.
    private static func receive(_ promises: [NSFilePromiseReceiver], into folder: Node, browser: Browser?) {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("Phonder-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let queue = OperationQueue()
        Task {
            var urls: [URL] = []
            for promise in promises {
                let expected = max(1, promise.fileTypes.count)
                urls += await withCheckedContinuation { (continuation: CheckedContinuation<[URL], Never>) in
                    let lock = NSLock()
                    var arrived: [URL] = []
                    var answers = 0
                    promise.receivePromisedFiles(atDestination: scratch, options: [:], operationQueue: queue) { url, error in
                        lock.lock()
                        defer { lock.unlock() }
                        answers += 1
                        if error == nil { arrived.append(url) }
                        if answers == expected { continuation.resume(returning: arrived) }
                    }
                }
            }
            let added = await FileActions.add(urls, to: folder)
            try? FileManager.default.removeItem(at: scratch)
            await browser?.reveal(added, in: folder)
        }
    }
}
