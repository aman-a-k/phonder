import AppKit
import UniformTypeIdentifiers

/// A file or folder on a phone. The top of a storage is a folder with handle 0.
@MainActor
final class Node: NSObject {
    struct Key: Hashable {
        let phone: String
        let storage: UInt64
        let handle: UInt64

        /// Another item on the same storage.
        func with(_ handle: UInt64) -> Key { Key(phone: phone, storage: storage, handle: handle) }
    }

    let key: Key
    let parent: Node?
    private(set) var name: String
    private(set) var isFolder: Bool
    private(set) var size: Int64 = 0
    private(set) var modified: Date?
    private(set) var created: Date?
    private(set) var pixels: CGSize = .zero
    /// `nil` until the folder has been listed.
    var children: [Node]?

    init(key: Key, name: String, isFolder: Bool, parent: Node?) {
        self.key = key
        self.name = name
        self.isFolder = isFolder
        self.parent = parent
    }

    /// The same item after it was moved.
    convenience init(_ old: Node, key: Key, name: String, in parent: Node) {
        self.init(key: key, name: name, isFolder: old.isFolder, parent: parent)
        size = old.size
        modified = old.modified
        created = old.created
        pixels = old.pixels
    }

    convenience init(_ json: JSON, in parent: Node) {
        self.init(
            key: Key(phone: parent.key.phone, storage: parent.key.storage, handle: json.id("handle")),
            name: json.text("name"), isFolder: json.flag("folder"), parent: parent
        )
        update(json)
    }

    func update(_ json: JSON) {
        name = json.text("name")
        isFolder = json.flag("folder")
        size = json.int("size")
        modified = json.date("modified")
        created = json.date("created")
        pixels = CGSize(width: CGFloat(json.int("width")), height: CGFloat(json.int("height")))
    }

    var isRoot: Bool { key.handle == 0 }
    var isHidden: Bool { name.hasPrefix(".") }

    /// The path Android apps and tools use. The first storage is `/sdcard`.
    var path: String {
        let top = trail[0]
        let isMain = PhoneStore.shared.phone(key.phone)?.roots.first?.key == top.key
        return ([isMain ? "/sdcard" : "/\(top.name)"] + trail.dropFirst().map(\.name)).joined(separator: "/")
    }

    /// From the storage down to this item.
    var trail: [Node] { (parent?.trail ?? []) + [self] }

    func isInside(_ other: Node) -> Bool { trail.contains { $0.key == other.key } }

    var type: UTType { FileKind.type(of: name, isFolder: isFolder) }
    var kind: String { FileKind.describe(name, isFolder: isFolder) }
    var icon: NSImage { isRoot ? FileKind.storageIcon : FileKind.icon(name, isFolder: isFolder) }
    var isImage: Bool { !isFolder && type.conforms(to: .image) }
    var isVideo: Bool { !isFolder && type.conforms(to: .movie) }
    var isAudio: Bool { !isFolder && type.conforms(to: .audio) }
    var isPDF: Bool { !isFolder && type.conforms(to: .pdf) }
    /// Text, Office and iWork files, whose first page macOS can draw.
    var isDocument: Bool {
        guard !isFolder, !type.conforms(to: .html) else { return false }
        return [.text, .spreadsheet, .presentation].contains(where: type.conforms)
            || ["org.openxmlformats.", "com.microsoft.", "com.apple.iwork."].contains(where: type.identifier.hasPrefix)
    }
    /// Whether its icon can be a picture of what is in it.
    var hasPicture: Bool { size > 0 && (isImage || isVideo || isAudio || isPDF || isDocument) }

    /// How the engine refers to this item.
    var reference: JSON { ["storage": key.storage, "handle": key.handle] }
    /// The same, with what is known about it, so that the phone doesn't have to be asked.
    var knownReference: JSON { DraggedItem(self).knownReference }
    /// The same, with what the file is, so that nothing else can be deleted in its place.
    var exactReference: JSON { reference.merging(["was": ["name": name, "size": size] as JSON]) { $1 } }
    /// How the engine refers to this folder as a destination.
    var place: JSON { ["phone": key.phone, "storage": key.storage, "folder": key.handle] }
}

/// Icons and kinds, taken from macOS so that they match Finder's.
@MainActor
enum FileKind {
    private static var types: [String: UTType] = [:]
    private static var icons: [String: NSImage] = [:]

    private static func ext(_ name: String) -> String { (name as NSString).pathExtension.lowercased() }

    static func type(of name: String, isFolder: Bool) -> UTType {
        if isFolder { return .folder }
        let ext = ext(name)
        if let known = types[ext] { return known }
        let type = UTType(filenameExtension: ext) ?? .data
        types[ext] = type
        return type
    }

    static func icon(_ name: String, isFolder: Bool) -> NSImage {
        let key = isFolder ? "/" : ext(name)
        if let known = icons[key] { return known }
        let icon = NSWorkspace.shared.icon(for: type(of: name, isFolder: isFolder))
        icons[key] = icon
        return icon
    }

    static func describe(_ name: String, isFolder: Bool) -> String {
        if isFolder { return "Folder" }
        let type = type(of: name, isFolder: false)
        if ext(name) == "apk" { return "Android app" }
        if type.isDynamic || type == .data {
            let ext = ext(name)
            return ext.isEmpty ? "Document" : "\(ext.uppercased()) file"
        }
        guard let text = type.localizedDescription, let first = text.first else { return "Document" }
        return first.uppercased() + text.dropFirst()
    }

    static let storageIcon = NSWorkspace.shared.icon(forFile: "/")
}

@MainActor
enum Show {
    private static let sizes: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private static let dates: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        f.doesRelativeDateFormatting = true
        return f
    }()

    static func size(_ bytes: Int64) -> String { bytes == 0 ? "Zero bytes" : sizes.string(fromByteCount: bytes) }
    static func date(_ date: Date?) -> String { date.map(dates.string(from:)) ?? "--" }
    static func count(_ n: Int, _ noun: String) -> String {
        "\(n.formatted()) \(noun)\(n == 1 ? "" : "s")"
    }
}

enum SortKey: String, CaseIterable {
    case name, kind, modified, created, size

    var title: String {
        switch self {
        case .name: return "Name"
        case .kind: return "Kind"
        case .modified: return "Date Modified"
        case .created: return "Date Created"
        case .size: return "Size"
        }
    }

    /// Finder shows the newest and the largest first.
    var startsAscending: Bool { self == .name || self == .kind }
}

struct Order: Equatable {
    var key: SortKey = .name
    var ascending = true

    @MainActor
    func sort(_ nodes: [Node], foldersFirst: Bool) -> [Node] {
        func compare(_ a: Node, _ b: Node) -> ComparisonResult {
            switch key {
            case .name: return .orderedSame
            case .kind: return a.kind.localizedStandardCompare(b.kind)
            case .size: return compareValues(a.isFolder ? -1 : a.size, b.isFolder ? -1 : b.size)
            case .modified: return compareValues(a.modified ?? .distantPast, b.modified ?? .distantPast)
            case .created: return compareValues(a.created ?? a.modified ?? .distantPast, b.created ?? b.modified ?? .distantPast)
            }
        }
        return nodes.sorted { a, b in
            if foldersFirst, a.isFolder != b.isFolder { return a.isFolder }
            let result = compare(a, b)
            if result != .orderedSame { return (result == .orderedAscending) == ascending }
            let byName = a.name.localizedStandardCompare(b.name)
            if byName == .orderedSame { return a.key.handle < b.key.handle }
            return (byName == .orderedAscending) == (key == .name ? ascending : true)
        }
    }

    private func compareValues<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a < b ? .orderedAscending : a > b ? .orderedDescending : .orderedSame
    }
}
