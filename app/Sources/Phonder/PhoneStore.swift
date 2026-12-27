import AppKit

struct StorageInfo {
    let id: UInt64
    let name: String
    let capacity: Int64
    let free: Int64
    let writable: Bool
    let removable: Bool
}

@MainActor
final class Phone {
    enum State: Equatable {
        case ready
        /// Connected, but locked or still asking the person to allow access.
        case locked
        case inUse(by: String?)
        case failed(String)
    }

    let id: String
    var name = "Android phone"
    var maker = ""
    var model = ""
    var version = ""
    var speed: String?
    var state: State = .locked
    var storages: [StorageInfo] = []
    var roots: [Node] = []
    var favorites: [Favorite] = []
    var isEjecting = false

    init(id: String) { self.id = id }

    func storage(_ id: UInt64) -> StorageInfo? { storages.first { $0.id == id } }
}

@MainActor
struct Favorite {
    let title: String
    let symbol: String
    let node: Node
    /// Set for folders the person added, which they can also remove.
    var path: String?
}

extension Notification.Name {
    /// A phone came, went, or changed state.
    static let phonesChanged = Notification.Name("phonesChanged")
    /// Files changed on a phone. The object is the phone's id.
    static let filesChanged = Notification.Name("filesChanged")
    /// The same, but the listed folders are up to date already and only have to be drawn.
    static let filesKnown = Notification.Name("filesKnown")
}

/// Knows which phones are connected and what has been listed on them so far.
@MainActor
final class PhoneStore {
    static let shared = PhoneStore()

    private(set) var phones: [Phone] = []
    /// Makers of phones that are plugged in but set to charge only.
    private(set) var charging: [String] = []
    private var changeTimers: [String: Task<Void, Never>] = [:]
    /// When to look at each phone again, and by when at the latest.
    private var due: [String: (at: Date, latest: Date, storages: Bool)] = [:]

    func start(demo: String?) {
        Engine.shared.onEvent = { [weak self] in self?.handle($0) }
        Engine.shared.start(demo: demo)
    }

    func phone(_ id: String) -> Phone? { phones.first { $0.id == id } }

    private func handle(_ event: JSON) {
        switch event.text("event") {
        case "charging":
            charging = event["makers"] as? [String] ?? []
            announce()
        case "phone":
            apply(event["phone"] as? JSON ?? [:])
        case "blocked":
            let json = event["phone"] as? JSON ?? [:]
            let phone = find(json.text("id"))
            phone.name = json.text("name")
            phone.state = json.text("state") == "inUse"
                ? .inUse(by: json["holder"] as? String)
                : .failed(json.text("message"))
            announce()
        case "gone":
            phones.removeAll { $0.id == event.text("phone") }
            announce()
        case "changed":
            filesChanged(on: event.text("phone"))
        default:
            break
        }
    }

    private func find(_ id: String) -> Phone {
        if let known = phone(id) { return known }
        let new = Phone(id: id)
        phones.append(new)
        return new
    }

    private func apply(_ json: JSON) {
        let phone = find(json.text("id"))
        phone.name = json.text("name")
        phone.maker = json.text("maker")
        phone.model = json.text("model")
        phone.version = json.text("version")
        phone.speed = json["speed"] as? String
        phone.storages = json.list("storages").map {
            StorageInfo(id: $0.id("id"), name: $0.text("name"), capacity: $0.int("capacity"),
                        free: $0.int("free"), writable: $0.flag("writable"), removable: $0.flag("removable"))
        }
        phone.roots = phone.storages.map { storage in
            phone.roots.first { $0.key.storage == storage.id }
                ?? Node(key: .init(phone: phone.id, storage: storage.id, handle: 0),
                        name: storage.name, isFolder: true, parent: nil)
        }
        let wasReady = phone.state == .ready
        phone.state = phone.storages.isEmpty ? .locked : .ready
        announce()
        if phone.state == .ready, !wasReady || phone.favorites.isEmpty {
            Task { await findFavorites(phone) }
        }
    }

    private func announce() {
        NotificationCenter.default.post(name: .phonesChanged, object: nil)
    }

    /// Has the windows read their folders again soon. Phones report every file separately, and people
    /// often delete or move several things in a row, so a burst becomes one refresh after its end.
    func filesChanged(on phone: String, after delay: TimeInterval = 0.6, storages: Bool = false) {
        let now = Date()
        let old = due[phone]
        let latest = old?.latest ?? now.addingTimeInterval(delay + 4)
        due[phone] = (min(latest, max(old?.at ?? now, now.addingTimeInterval(delay))), latest, storages || old?.storages == true)
        guard changeTimers[phone] == nil else { return }
        changeTimers[phone] = Task { [weak self] in
            while let self, let next = self.due[phone], next.at > Date() || Engine.shared.waitingFor > 0 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            guard let self else { return }
            let wantsStorages = self.due.removeValue(forKey: phone)?.storages == true
            self.changeTimers[phone] = nil
            NotificationCenter.default.post(name: .filesChanged, object: phone)
            if wantsStorages { await self.refreshStorages(phone) }
        }
    }

    // What Phonder changed itself is known without asking the phone.

    /// Items that are being moved or deleted, with the folder they are leaving. They are hidden there,
    /// even if that folder is listed again before the phone is done.
    private var leaving: [Node.Key: Node.Key] = [:]

    func isLeaving(_ node: Node) -> Bool {
        !leaving.isEmpty && node.parent != nil && leaving[node.key] == node.parent?.key
    }

    func startLeaving(_ items: [DraggedItem]) {
        for item in items { leaving[item.key] = item.parent }
        show(items)
    }

    /// `gone` are the ones that really left. The others show up again.
    func stopLeaving(_ items: [DraggedItem], gone: Set<Node.Key>) {
        for (parent, group) in Dictionary(grouping: items.filter { gone.contains($0.key) }, by: \.parent) {
            let keys = Set(group.map(\.key))
            for folder in loaded(parent) { folder.children?.removeAll { keys.contains($0.key) } }
        }
        for item in items { leaving[item.key] = nil }
        show(items)
    }

    /// Adds an item to the folder it was moved to, if that has been listed.
    func arrived(_ old: Node, key: Node.Key, name: String, in place: Node.Key) {
        for folder in loaded(place) where folder.children?.contains(where: { $0.key == key }) == false {
            folder.children?.append(Node(old, key: key, name: name, in: folder))
        }
    }

    /// An item that has been listed.
    func find(_ item: DraggedItem) -> Node? {
        loaded(item.parent).lazy.compactMap { $0.children?.first { $0.key == item.key } }.first
    }

    private func show(_ items: [DraggedItem]) {
        for phone in Set(items.map(\.key.phone)) { NotificationCenter.default.post(name: .filesKnown, object: phone) }
    }

    /// The listed folders with this key.
    private func loaded(_ key: Node.Key?) -> [Node] {
        guard let key, let phone = phone(key.phone) else { return [] }
        var found: [Node] = []
        func look(_ folder: Node) {
            guard let children = folder.children else { return }
            if folder.key == key { found.append(folder) }
            for child in children where child.isFolder { look(child) }
        }
        phone.roots.forEach(look)
        for folder in Browser.shownFolders where folder.key == key && !found.contains(where: { $0 === folder }) {
            if folder.children != nil { found.append(folder) }
        }
        return found
    }

    /// Lists a folder. Items that were already known keep their identity, so views keep their place.
    @discardableResult
    func load(_ folder: Node) async throws -> [Node] {
        let answer = try await Engine.shared.call("list", [
            "phone": folder.key.phone, "storage": folder.key.storage, "folder": folder.key.handle,
        ])
        var known: [UInt64: Node] = [:]
        for node in folder.children ?? [] { known[node.key.handle] = node }
        let nodes = (answer.value as? [JSON] ?? []).map { json -> Node in
            if let node = known[json.id("handle")] {
                node.update(json)
                return node
            }
            return Node(json, in: folder)
        }
        folder.children = nodes
        return nodes
    }

    func refreshStorages(_ id: String) async {
        guard let answer = try? await Engine.shared.call("storages", ["phone": id]), phone(id) != nil else { return }
        apply(answer.json)
    }

    func eject(_ phone: Phone) {
        guard !phone.isEjecting else { return }
        phone.isEjecting = true
        announce()
        Task {
            do {
                try await Engine.shared.call("eject", ["phone": phone.id])
            } catch {
                phone.isEjecting = false
                announce()
            }
        }
    }

    func reconnect(_ phone: Phone) {
        Task { _ = try? await Engine.shared.call("connect", ["phone": phone.id]) }
    }

    // Favorites

    private static let usual: [(title: String, symbol: String, paths: [String])] = [
        ("Camera", "camera", ["DCIM/Camera", "DCIM"]),
        ("Screenshots", "camera.viewfinder", ["Pictures/Screenshots", "DCIM/Screenshots", "Screenshots"]),
        ("Downloads", "arrow.down.circle", ["Download"]),
        ("Documents", "doc", ["Documents"]),
        ("Pictures", "photo", ["Pictures"]),
        ("Movies", "film", ["Movies"]),
        ("Music", "music.note", ["Music"]),
        ("Recordings", "waveform", ["Recordings", "Record", "Sounds"]),
        ("WhatsApp", "message", ["Android/media/com.whatsapp/WhatsApp/Media", "WhatsApp/Media"]),
    ]

    private func addedKey(_ phone: Phone) -> String { "sidebar.\(phone.id)" }

    func findFavorites(_ phone: Phone) async {
        guard let root = phone.roots.first else { return }
        var found: [Favorite] = []
        for entry in Self.usual {
            for path in entry.paths {
                if let node = await resolve(path, from: root) {
                    found.append(Favorite(title: entry.title, symbol: entry.symbol, node: node))
                    break
                }
            }
        }
        for storage in phone.roots {
            guard let node = await resolve(Deleted.name, from: storage) else { continue }
            found.append(Favorite(title: storage === root ? Deleted.name : "\(Deleted.name) (\(storage.name))",
                                  symbol: "trash", node: node))
        }
        for path in UserDefaults.standard.stringArray(forKey: addedKey(phone)) ?? [] {
            guard let split = path.firstIndex(of: "/"), let index = Int(path[..<split]),
                  phone.roots.indices.contains(index),
                  let node = await resolve(String(path[path.index(after: split)...]), from: phone.roots[index])
            else { continue }
            found.append(Favorite(title: node.name, symbol: "folder", node: node, path: path))
        }
        phone.favorites = found
        announce()
    }

    /// Finds a folder again after the phone gave it a new handle, which Android does when it
    /// scans its files. Returns `nil` if the folder is really gone.
    func findAgain(_ folder: Node) async -> Node? {
        guard let parent = folder.parent else { return nil }
        var above = parent
        if (try? await load(parent)) == nil {
            guard let found = await findAgain(parent), (try? await load(found)) != nil else { return nil }
            above = found
        }
        return above.children?.first { $0.isFolder && $0.name == folder.name }
    }

    func resolve(_ path: String, from root: Node) async -> Node? {
        var at = root
        for part in path.split(separator: "/") {
            if at.children == nil { _ = try? await load(at) }
            guard let next = at.children?.first(where: {
                $0.isFolder && $0.name.caseInsensitiveCompare(part) == .orderedSame
            }) else { return nil }
            at = next
        }
        return at
    }

    func addFavorite(_ node: Node) {
        guard let phone = phone(node.key.phone), !node.isRoot,
              let index = phone.roots.firstIndex(where: { $0.key.storage == node.key.storage }),
              !phone.favorites.contains(where: { $0.node.key == node.key }) else { return }
        let path = "\(index)/" + node.trail.dropFirst().map(\.name).joined(separator: "/")
        var saved = UserDefaults.standard.stringArray(forKey: addedKey(phone)) ?? []
        saved.append(path)
        UserDefaults.standard.set(saved, forKey: addedKey(phone))
        phone.favorites.append(Favorite(title: node.name, symbol: "folder", node: node, path: path))
        announce()
    }

    func removeFavorite(_ favorite: Favorite) {
        guard let path = favorite.path, let phone = phone(favorite.node.key.phone) else { return }
        let saved = (UserDefaults.standard.stringArray(forKey: addedKey(phone)) ?? []).filter { $0 != path }
        UserDefaults.standard.set(saved, forKey: addedKey(phone))
        phone.favorites.removeAll { $0.path == path }
        announce()
    }
}
