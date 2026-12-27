import AppKit

/// The Trash for a phone. Phones have none over USB, so deleted items move to a folder named
/// "Deleted" at the top of the storage they are on, and stay there until it is emptied.
@MainActor
enum Deleted {
    static let name = "Deleted"
    /// Items on their way to Deleted. They are hidden meanwhile, even if a folder is listed again
    /// before the phone has moved them.
    static var leaving: Set<Node.Key> = []
    private static var last: Task<[UInt64], Never>?

    /// Whether this is the Deleted folder or something in it.
    static func holds(_ node: Node) -> Bool {
        let trail = node.trail
        return trail.count > 1 && isFolder(trail[1])
    }

    static func isFolder(_ node: Node) -> Bool {
        node.isFolder && node.parent?.isRoot == true && node.name.caseInsensitiveCompare(name) == .orderedSame
    }

    /// Whether this can be put back, rather than being part of a folder that was deleted.
    static func isTopItem(_ node: Node) -> Bool { node.parent.map(isFolder) ?? false }

    private static func root(of node: Node) -> Node { node.trail[0] }

    private static func find(on root: Node) async throws -> Node? {
        try await PhoneStore.shared.load(root).first(where: isFolder)
    }

    private static func findOrMake(on root: Node) async throws -> Node? {
        if let folder = try await find(on: root) { return folder }
        try await Engine.shared.call("newFolder", ["to": root.place, "name": name])
        let made = try await find(on: root)
        if let phone = PhoneStore.shared.phone(root.key.phone) { await PhoneStore.shared.findFavorites(phone) }
        return made
    }

    // Moving there

    /// Moves items to the Deleted folder of their storage. Returns their new handles.
    /// One call waits for the one before, so that quick presses don't create the folder twice.
    static func add(_ nodes: [Node]) async -> [UInt64] {
        let previous = last
        let task = Task { () -> [UInt64] in
            _ = await previous?.value
            return await move(nodes)
        }
        last = task
        return await task.value
    }

    private static func move(_ nodes: [Node]) async -> [UInt64] {
        let nodes = FileActions.topmost(nodes).filter { !$0.isRoot && !holds($0) }
        var moved: [UInt64] = []
        for (_, group) in Dictionary(grouping: nodes, by: \.key.storage) {
            do {
                guard let folder = try await findOrMake(on: root(of: group[0])) else { continue }
                let handles = await FileActions.moveKeepingBoth(group, to: folder) { node, newName in
                    remember(node, as: newName)
                }
                folder.children = nil
                moved += handles
            } catch {
                Problems.show(error, during: "Moving to Deleted")
            }
        }
        return moved
    }

    // Where things came from

    private static func recordKey(_ node: Node) -> String { "deleted.\(node.key.phone).\(node.key.storage)" }

    private static func remember(_ node: Node, as newName: String) {
        let folder = node.parent?.trail.dropFirst().map(\.name).joined(separator: "/") ?? ""
        var records = UserDefaults.standard.dictionary(forKey: recordKey(node)) ?? [:]
        records[newName] = ["folder": folder, "name": node.name]
        UserDefaults.standard.set(records, forKey: recordKey(node))
    }

    private static func record(_ node: Node) -> (folder: String, name: String)? {
        guard let saved = UserDefaults.standard.dictionary(forKey: recordKey(node))?[node.name] as? [String: String],
              let folder = saved["folder"], let name = saved["name"] else { return nil }
        return (folder, name)
    }

    private static func forget(_ node: Node) {
        var records = UserDefaults.standard.dictionary(forKey: recordKey(node)) ?? [:]
        records[node.name] = nil
        UserDefaults.standard.set(records, forKey: recordKey(node))
    }

    /// Moves items back to the folders they were deleted from.
    static func putBack(_ nodes: [Node]) async {
        var lost: [String] = []
        for node in nodes where isTopItem(node) {
            guard let record = record(node), let folder = await PhoneStore.shared.resolve(record.folder, from: root(of: node)),
                  let siblings = try? await PhoneStore.shared.load(folder) else {
                lost.append(node.name)
                continue
            }
            let isFree = !siblings.contains { $0.name.caseInsensitiveCompare(record.name) == .orderedSame }
            let handles = await FileActions.moveKeepingBoth([node], to: folder) { _, _ in }
            guard let handle = handles.first else { continue }
            forget(node)
            node.parent?.children?.removeAll { $0.key == node.key }
            if isFree, record.name != node.name {
                let back = Node(key: .init(phone: node.key.phone, storage: node.key.storage, handle: handle),
                                name: node.name, isFolder: node.isFolder, parent: folder)
                _ = await FileActions.rename(back, to: record.name)
            }
        }
        if !lost.isEmpty {
            let what = lost.count == 1 ? "“\(lost[0])”" : Show.count(lost.count, "item")
            Problems.alert("\(what) couldn’t be put back.",
                           "Phonder doesn’t know where it was, or that folder is gone. You can drag it to another folder instead.")
        }
    }

    // Emptying

    /// Everything in the Deleted folders of a phone.
    static func contents(of phone: Phone) async -> [Node] {
        var all: [Node] = []
        for root in phone.roots {
            guard let folder = try? await find(on: root), let items = try? await PhoneStore.shared.load(folder) else { continue }
            all += items
        }
        return all
    }

    /// Deletes everything in the Deleted folders for good, after asking once.
    /// Returns whether anything was deleted.
    static func empty(_ phone: Phone) async -> Bool {
        let items = await contents(of: phone)
        guard !items.isEmpty else {
            Problems.alert("The Deleted folder is already empty.", "There is nothing in it to delete.")
            return false
        }
        guard FileActions.confirm("Are you sure you want to permanently delete the \(Show.count(items.count, "item")) in the Deleted folder?",
                                  button: "Empty Deleted") else { return false }
        let phoneID = phone.id
        for (_, group) in Dictionary(grouping: items, by: \.key.storage) { await FileActions.delete(group) }
        guard let phone = PhoneStore.shared.phone(phoneID) else { return true }
        let left = await contents(of: phone)
        for node in items where !left.contains(where: { $0.key == node.key }) { forget(node) }
        return true
    }
}
