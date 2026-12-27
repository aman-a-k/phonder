import AppKit
import UniformTypeIdentifiers

/// One heading in icon or list view, with the items below it.
final class FileGroup: NSObject {
    let title: String
    let nodes: [Node]

    init(_ title: String, _ nodes: [Node]) {
        self.title = title
        self.nodes = nodes
    }
}

/// Finder's Group By.
enum GroupKey: String, CaseIterable {
    case none, name, kind, modified, created, size

    var title: String {
        switch self {
        case .none: return "None"
        case .name: return "Name"
        case .kind: return "Kind"
        case .modified: return "Date Modified"
        case .created: return "Date Created"
        case .size: return "Size"
        }
    }

    /// Finder's numbers, with Control and Command. It has none for the date created.
    var digit: String {
        [.none: "0", .name: "1", .kind: "2", .modified: "5", .size: "6"][self] ?? ""
    }

    /// Splits items into groups and keeps their order within each one.
    @MainActor
    func split(_ nodes: [Node], now: Date = Date()) -> [FileGroup] {
        guard self != .none else { return [FileGroup("", nodes)] }
        var members: [String: [Node]] = [:]
        var ranks: [String: Int] = [:]
        for node in nodes {
            let (rank, title) = place(node, now)
            members[title, default: []].append(node)
            ranks[title] = rank
        }
        return members.keys.sorted {
            let (a, b) = (ranks[$0]!, ranks[$1]!)
            return a != b ? a < b : $0.localizedStandardCompare($1) == .orderedAscending
        }.map { FileGroup($0, members[$0]!) }
    }

    @MainActor
    private func place(_ node: Node, _ now: Date) -> (Int, String) {
        switch self {
        case .none: return (0, "")
        case .name:
            guard let first = node.name.first, first.isLetter else { return (0, "#") }
            return (1, String(first).folding(options: .diacriticInsensitive, locale: nil).uppercased())
        case .kind:
            let kind = Category.of(node)
            return (kind.rawValue, kind.title)
        case .modified: return Self.age(node.modified, now)
        case .created: return Self.age(node.created ?? node.modified, now)
        case .size:
            if node.isFolder { return (99, "Folders") }
            let steps: [(Int64, String)] = [
                (1_000_000_000, "Over 1 GB"), (100_000_000, "100 MB to 1 GB"), (10_000_000, "10 MB to 100 MB"),
                (1_000_000, "1 MB to 10 MB"), (100_000, "100 KB to 1 MB"),
            ]
            let index = steps.firstIndex { node.size >= $0.0 }
            return index.map { ($0, steps[$0].1) } ?? (steps.count, "Under 100 KB")
        }
    }

    private static func age(_ date: Date?, _ now: Date) -> (Int, String) {
        guard let date else { return (100_000, "No Date") }
        let calendar = Calendar.current
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        switch days {
        case ...0: return (0, "Today")
        case 1: return (1, "Yesterday")
        case 2...7: return (2, "Previous 7 Days")
        case 8...30: return (3, "Previous 30 Days")
        default: break
        }
        let (year, thisYear) = (calendar.component(.year, from: date), calendar.component(.year, from: now))
        if year == thisYear {
            let month = calendar.component(.month, from: date)
            return (20 - month, calendar.standaloneMonthSymbols[month - 1])
        }
        return (100 + thisYear - year, String(year))
    }
}

/// Broad kinds of files, for groups and for the storage overview.
enum Category: Int, CaseIterable {
    case folder, image, video, audio, document, archive, app, other

    var title: String {
        switch self {
        case .folder: return "Folders"
        case .image: return "Images"
        case .video: return "Videos"
        case .audio: return "Music and Audio"
        case .document: return "Documents"
        case .archive: return "Archives"
        case .app: return "App Installers"
        case .other: return "Other"
        }
    }

    @MainActor
    static func of(_ node: Node) -> Category {
        if node.isFolder { return .folder }
        if node.isImage { return .image }
        if node.isVideo { return .video }
        if node.isAudio { return .audio }
        if node.isPDF || node.isDocument || node.type.conforms(to: .html) { return .document }
        if ["apk", "apks", "xapk", "apkm", "aab"].contains((node.name as NSString).pathExtension.lowercased()) { return .app }
        if node.type.conforms(to: .archive) { return .archive }
        return .other
    }
}

/// The heading of a group of icons.
final class GroupHeader: NSView, NSCollectionViewElement {
    static let identifier = NSUserInterfaceItemIdentifier("group")
    private let label = NSTextField(labelWithString: "")
    private let backing = NSVisualEffectView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        backing.material = .contentBackground
        backing.blendingMode = .withinWindow
        label.font = .systemFont(ofSize: 13, weight: .semibold)
        label.textColor = .secondaryLabelColor
        for sub in [backing, label] as [NSView] {
            sub.translatesAutoresizingMaskIntoConstraints = false
            addSubview(sub)
        }
        NSLayoutConstraint.activate([
            backing.topAnchor.constraint(equalTo: topAnchor),
            backing.bottomAnchor.constraint(equalTo: bottomAnchor),
            backing.leadingAnchor.constraint(equalTo: leadingAnchor),
            backing.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -18),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ group: FileGroup) { label.stringValue = group.title }
}
