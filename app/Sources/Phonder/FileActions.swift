import AppKit

/// Everything that changes files, shared by menus, drag and drop, and the self-test.
@MainActor
enum FileActions {
    private static func title(_ verb: String, _ names: [String], to place: String? = nil) -> String {
        let what = names.count == 1 ? "“\(names[0])”" : Show.count(names.count, "item")
        return "\(verb) \(what)" + (place.map { " to “\($0)”" } ?? "")
    }

    private static func with(_ clash: Clash?, _ json: JSON) -> JSON {
        guard let clash else { return json }
        return json.merging(["clash": clash.rawValue]) { $1 }
    }

    /// Items inside another selected item go along with it, so they must not be handled twice.
    static func topmost(_ nodes: [Node]) -> [Node] {
        let keys = Set(nodes.map(\.key))
        return nodes.filter { node in
            var above = node.parent
            while let folder = above {
                if keys.contains(folder.key) { return false }
                above = folder.parent
            }
            return true
        }
    }

    private static func finished(on phone: String) {
        PhoneStore.shared.filesChanged(on: phone)
        Task { await PhoneStore.shared.refreshStorages(phone) }
    }

    /// Copies items to a folder on this Mac and returns where they ended up.
    @discardableResult
    static func save(_ nodes: [Node], to folder: URL) async -> [URL] {
        let nodes = topmost(nodes).filter { !$0.isRoot }
        guard let phone = nodes.first?.key.phone else { return [] }
        let entries = nodes.map { ClashPrompt.Entry(name: $0.name, isFolder: $0.isFolder) }
        guard let choices = ClashPrompt.resolve(entries, existing: { name in
            var isFolder: ObjCBool = false
            let there = FileManager.default.fileExists(
                atPath: folder.appendingPathComponent(name).path, isDirectory: &isFolder)
            return there ? isFolder.boolValue : nil
        }) else { return [] }
        let result = await TransferCenter.shared.run(
            title("Copying", nodes.map(\.name), to: FileManager.default.displayName(atPath: folder.path)),
            symbol: "arrow.down.circle", op: "download",
            ["phone": phone, "to": folder.path, "items": zip(nodes, choices).map { with($1, $0.reference) }]
        )
        return (result?["saved"] as? [String] ?? []).map { URL(fileURLWithPath: $0) }
    }

    /// Copies files from this Mac into a folder on the phone and returns the new items' handles.
    @discardableResult
    static func add(_ urls: [URL], to folder: Node) async -> [UInt64] {
        guard !urls.isEmpty else { return [] }
        guard let siblings = await names(in: folder) else { return [] }
        let entries = urls.map { ClashPrompt.Entry(name: $0.lastPathComponent, isFolder: $0.hasDirectoryPath) }
        guard let choices = ClashPrompt.resolve(entries, existing: { siblings[$0.lowercased()] }) else { return [] }
        let result = await TransferCenter.shared.run(
            title("Copying", urls.map(\.lastPathComponent), to: folder.name),
            symbol: "arrow.up.circle", op: "upload",
            ["to": folder.place, "items": zip(urls, choices).map { with($1, ["path": $0.path]) }]
        )
        finished(on: folder.key.phone)
        return handles(result)
    }

    /// Moves or copies items that are already on a phone.
    @discardableResult
    static func relocate(_ items: [DraggedItem], to folder: Node, copy: Bool) async -> [UInt64] {
        guard let phone = items.first?.key.phone, let siblings = await names(in: folder) else { return [] }
        if copy, items.allSatisfy({ $0.parent == folder.key }) {
            return await duplicate(items, in: folder)
        }
        let items = items.filter { copy || $0.parent != folder.key }
        guard !items.isEmpty else { return [] }
        let entries = items.map { ClashPrompt.Entry(name: $0.name, isFolder: $0.isFolder) }
        guard let choices = ClashPrompt.resolve(entries, existing: { siblings[$0.lowercased()] }) else { return [] }
        let result = await TransferCenter.shared.run(
            title(copy ? "Copying" : "Moving", items.map(\.name), to: folder.name),
            symbol: copy ? "doc.on.doc" : "folder", op: "relocate",
            ["phone": phone, "to": folder.place, "copy": copy,
             "items": zip(items, choices).map { with($1, $0.reference) }]
        )
        finished(on: phone)
        if folder.key.phone != phone { finished(on: folder.key.phone) }
        return handles(result)
    }

    static func duplicate(_ items: [DraggedItem], in folder: Node) async -> [UInt64] {
        guard let phone = items.first?.key.phone else { return [] }
        let result = await TransferCenter.shared.run(
            title("Duplicating", items.map(\.name)), symbol: "plus.square.on.square", op: "duplicate",
            ["phone": phone, "to": folder.place, "items": items.map(\.reference)]
        )
        finished(on: phone)
        return handles(result)
    }

    private static func handles(_ result: JSON?) -> [UInt64] {
        (result?["added"] as? [NSNumber] ?? []).map(\.uint64Value)
    }

    /// Lowercased names in a folder, with whether each is a folder.
    private static func names(in folder: Node) async -> [String: Bool]? {
        do {
            let nodes = try await PhoneStore.shared.load(folder)
            return Dictionary(nodes.map { ($0.name.lowercased(), $0.isFolder) }, uniquingKeysWith: { a, _ in a })
        } catch {
            Problems.show(error)
            return nil
        }
    }

    static func newFolder(in folder: Node, name: String = "untitled folder") async -> UInt64? {
        do {
            let answer = try await Engine.shared.call("newFolder", ["to": folder.place, "name": name])
            finished(on: folder.key.phone)
            return answer.json.id("handle")
        } catch {
            Problems.show(error)
            return nil
        }
    }

    /// Returns whether the item now has the name that was asked for.
    static func rename(_ node: Node, to name: String) async -> Bool {
        do {
            try await Engine.shared.call("rename", node.reference.merging(
                ["phone": node.key.phone, "name": name]) { $1 })
            finished(on: node.key.phone)
            return true
        } catch {
            Problems.show(error)
            return false
        }
    }

    /// Undoes the number that an item got because its name was taken where it was moved.
    static func restoreNames(_ items: [DraggedItem], _ handles: [UInt64], in folder: Node) async {
        guard let nodes = try? await PhoneStore.shared.load(folder) else { return }
        var taken = Set(nodes.map { $0.name.lowercased() })
        for (item, handle) in zip(items, handles) {
            guard let node = nodes.first(where: { $0.key.handle == handle }), node.name != item.name,
                  !taken.contains(item.name.lowercased()) else { continue }
            if await rename(node, to: item.name) { taken.insert(item.name.lowercased()) }
        }
    }

    static func confirmDelete(_ nodes: [Node]) -> Bool {
        confirm(nodes.count == 1
            ? "Are you sure you want to delete “\(nodes[0].name)”?"
            : "Are you sure you want to delete the \(nodes.count) selected items?", button: "Delete")
    }

    /// Asks before something is deleted for good.
    static func confirm(_ question: String, button: String) -> Bool {
        guard Preference.flag(Preference.confirmDelete), Problems.log == nil else { return true }
        let alert = NSAlert()
        alert.messageText = question
        alert.informativeText = "This deletes it from the phone immediately. You can’t undo this action."
        alert.alertStyle = .warning
        alert.addButton(withTitle: button).hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// Moves items without asking anything. A name that is taken gets a number.
    /// `arrived` is called for each item with the name it has now.
    static func moveKeepingBoth(_ nodes: [Node], to folder: Node, arrived: (Node, String) -> Void) async -> [UInt64] {
        guard let phone = nodes.first?.key.phone else { return [] }
        let result = await TransferCenter.shared.run(
            title("Moving", nodes.map(\.name), to: folder.name), symbol: "folder", op: "relocate",
            ["phone": phone, "to": folder.place, "copy": false, "clash": Clash.keepBoth.rawValue,
             "items": nodes.map(\.reference)]
        )
        let names = Dictionary((result?.list("moved") ?? []).map { ($0.id("from"), $0.text("name")) },
                               uniquingKeysWith: { a, _ in a })
        for node in nodes {
            if let name = names[node.key.handle] { arrived(node, name) }
        }
        finished(on: phone)
        return handles(result)
    }

    /// Deletes items for good. Returns the ones that are gone.
    ///
    /// With `ifUnchanged`, each one is first checked to still be what it was when it was listed.
    @discardableResult
    static func delete(_ nodes: [Node], ifUnchanged: Bool = false) async -> Set<Node.Key> {
        let nodes = topmost(nodes).filter { !$0.isRoot }
        guard let phone = nodes.first?.key.phone else { return [] }
        var gone: Set<Node.Key> = []
        let result = await TransferCenter.shared.run(
            title("Deleting", nodes.map(\.name)), symbol: "trash", op: "delete",
            ["phone": phone, "items": nodes.map { ifUnchanged ? $0.exactReference : $0.reference }]
        )
        if let result {
            let kept = Set(result.list("failed").map { $0.id("handle") })
            for node in nodes where !kept.contains(node.key.handle) {
                node.parent?.children?.removeAll { $0.key == node.key }
                gone.insert(node.key)
            }
        }
        finished(on: phone)
        return gone
    }
}
