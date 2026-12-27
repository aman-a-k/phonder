import SwiftUI

/// Files that hold exactly the same, newest first. The first one stays.
struct CopyGroup: Identifiable {
    var files: [Node]
    var id: Node.Key { files[0].key }
    var keep: Node { files[0] }
    var extra: ArraySlice<Node> { files.dropFirst() }
    @MainActor var isLatest: Bool {
        extra.allSatisfy { ($0.modified ?? .distantPast) <= (keep.modified ?? .distantPast) }
    }
}

/// Something that is probably not needed any more, and why.
struct Suggestion: Identifiable {
    let id: String
    let title: String
    let detail: String
    let symbol: String
    let nodes: [Node]
    @MainActor var size: Int64 { nodes.reduce(0) { $0 + $1.size } }
}

/// What takes up space on one phone.
@MainActor
final class Overview: ObservableObject {
    enum Stage: Equatable {
        case idle, listing, comparing(Int, Int), ready, failed(String)
    }

    enum Page: String, CaseIterable {
        case summary = "Summary", large = "Large Files", copies = "Duplicates", cache = "Cache", suggestions = "Suggestions"
    }

    private static var known: [String: Overview] = [:]

    static func of(_ phone: Phone) -> Overview {
        // After reconnecting, a phone can use other handles, so it has to be looked through again.
        if let model = known[phone.id], model.source === phone { return model }
        let model = Overview(phone)
        known[phone.id] = model
        return model
    }

    private weak var source: Phone?
    /// The phone, for as long as this connection to it lasts.
    var phone: Phone? { source.flatMap { PhoneStore.shared.phone($0.id) === $0 && $0.state == .ready ? $0 : nil } }

    @Published var page = Page.summary
    @Published private(set) var stage = Stage.idle
    @Published private(set) var count = 0
    @Published private(set) var totals: [Category: Int64] = [:]
    @Published private(set) var large: [Node] = []
    @Published private(set) var copies: [CopyGroup] = []
    @Published private(set) var cache: [Node] = []
    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var macCopies: Int64 = 0
    /// What is ticked, separately for each page.
    @Published var chosen: [Page: Set<Node.Key>] = [:]
    @Published private(set) var isDeleting = false

    private var files: [Node] = []
    private var prints: [Node.Key: String] = [:]
    /// Files the person wants to keep instead of the newest one.
    private var preferred: Set<Node.Key> = []
    private var work: Task<Void, Never>?

    private init(_ phone: Phone) { source = phone }

    var isWorking: Bool {
        switch stage {
        case .listing, .comparing: return true
        default: return false
        }
    }

    // Looking

    func scan() {
        guard !isWorking, let phone else { return }
        work = Task { await look(at: phone) }
    }

    func stop() { work?.cancel() }

    private func look(at phone: Phone) async {
        stage = .listing
        files = []
        prints = [:]
        preferred = []
        chosen = [:]
        count = 0
        do {
            for root in phone.roots {
                // Nodes of its own, so that this never disturbs what the windows show.
                var folders: [UInt64: Node] = [0: Node(key: root.key, name: root.name, isFolder: true, parent: nil)]
                try await Engine.shared.call("scan", ["phone": phone.id, "storage": root.key.storage]) { [weak self] message in
                    guard let self, let handle = (message["folder"] as? NSNumber)?.uint64Value, let folder = folders[handle] else { return }
                    for json in message.list("items") {
                        let node = Node(json, in: folder)
                        if node.isFolder { folders[node.key.handle] = node } else { self.files.append(node) }
                    }
                    self.count = self.files.count
                }
            }
            sortOut()
            try await compare(on: phone)
            sortOut()
            stage = .ready
        } catch {
            stage = (error as? EngineError)?.isCancel == true || error is CancellationError
                ? .idle : .failed(error.localizedDescription)
        }
        macCopies = await LocalCopies.usedSpace()
    }

    /// Reads a little of every file that has the same size as another one.
    private func compare(on phone: Phone) async throws {
        let alike = Dictionary(grouping: files.filter(Rules.canBeCopy), by: \.size).values.filter { $0.count > 1 }.flatMap { $0 }
        guard !alike.isEmpty else { return }
        stage = .comparing(0, alike.count)
        let answer = try await Engine.shared.call(
            "fingerprints", ["phone": phone.id, "items": alike.map(\.reference)]
        ) { [weak self] message in
            guard let progress = message["progress"] as? JSON else { return }
            self?.stage = .comparing(Int(progress.int("done")), alike.count)
        }
        for print in answer.json.list("prints") {
            prints[.init(phone: phone.id, storage: print.id("storage"), handle: print.id("handle"))] = print.text("print")
        }
    }

    private func sortOut() {
        totals = files.reduce(into: [:]) { $0[Category.of($1), default: 0] += $1.size }
        large = Array(files.filter { $0.size >= 50_000_000 && !Rules.isCache($0) }.sorted { $0.size > $1.size }.prefix(300))
        cache = files.filter { Rules.isCache($0) && $0.size > 0 }.sorted { $0.size > $1.size }
        suggestions = Rules.suggestions(files)
        copies = Dictionary(grouping: files.filter { prints[$0.key] != nil }) { prints[$0.key]! }.values
            .filter { $0.count > 1 }
            .map { CopyGroup(files: $0.sorted(by: staysBefore)) }
            .sorted { ($0.keep.size * Int64($0.extra.count), $0.keep.name) > ($1.keep.size * Int64($1.extra.count), $1.keep.name) }
        chosen[.copies] = Set(copies.flatMap(\.extra).map(\.key))
        chosen[.cache] = Set(cache.map(\.key))
    }

    /// The newest stays. Of two with the same date it is the one with the plainer name.
    private func staysBefore(_ a: Node, _ b: Node) -> Bool {
        let (first, second) = (preferred.contains(a.key), preferred.contains(b.key))
        if first != second { return first }
        let (x, y) = (a.modified ?? .distantPast, b.modified ?? .distantPast)
        if x != y { return x > y }
        return a.name.count != b.name.count ? a.name.count < b.name.count : a.path < b.path
    }

    func keepInstead(_ node: Node) {
        guard let index = copies.firstIndex(where: { $0.files.contains { $0.key == node.key } }) else { return }
        for file in copies[index].files { preferred.remove(file.key) }
        preferred.insert(node.key)
        chosen[.copies]?.formUnion(copies[index].files.map(\.key))
        copies[index].files.sort(by: staysBefore)
        chosen[.copies]?.remove(node.key)
    }

    // Choosing

    private func nodes(on page: Page) -> [Node] {
        switch page {
        case .summary: return []
        case .large: return large
        case .copies: return copies.flatMap(\.extra)
        case .cache: return cache
        case .suggestions:
            var seen: Set<Node.Key> = []
            return suggestions.flatMap(\.nodes).filter { seen.insert($0.key).inserted }
        }
    }

    var ticked: [Node] {
        let marks = chosen[page] ?? []
        return marks.isEmpty ? [] : nodes(on: page).filter { marks.contains($0.key) }
    }

    func isTicked(_ nodes: [Node]) -> Bool {
        let marks = chosen[page] ?? []
        return !nodes.isEmpty && nodes.allSatisfy { marks.contains($0.key) }
    }

    func tick(_ nodes: [Node], _ on: Bool) {
        let keys = nodes.map(\.key)
        if on { chosen[page, default: []].formUnion(keys) } else { chosen[page]?.subtract(keys) }
    }

    func tickAll(_ on: Bool) { tick(nodes(on: page), on) }

    // Deleting

    /// Deletes what is ticked on this page for good.
    func deleteTicked() async {
        let nodes = ticked
        guard !nodes.isEmpty, !isDeleting, !isWorking, let phone else { return }
        let size = Show.size(nodes.reduce(0) { $0 + $1.size })
        let what = page == .copies ? "duplicate" : "file"
        guard FileActions.confirm("Delete \(Show.count(nodes.count, what)) (\(size)) from the phone?", button: "Delete") else { return }
        isDeleting = true
        defer { isDeleting = false }
        var gone: Set<Node.Key> = []
        if page == .copies {
            let marks = Set(nodes.map(\.key))
            let groups: [JSON] = copies.compactMap { group in
                let remove = group.extra.filter { marks.contains($0.key) }
                return remove.isEmpty ? nil : ["keep": group.keep.exactReference, "remove": remove.map(\.exactReference)]
            }
            let result = await TransferCenter.shared.run(
                "Checking and deleting \(Show.count(nodes.count, "duplicate"))", symbol: "doc.on.doc", op: "removeCopies",
                ["phone": phone.id, "groups": groups])
            for item in result?.list("removed") ?? [] {
                gone.insert(.init(phone: phone.id, storage: item.id("storage"), handle: item.id("handle")))
            }
            PhoneStore.shared.filesChanged(on: phone.id)
            await PhoneStore.shared.refreshStorages(phone.id)
        } else {
            gone = await FileActions.delete(nodes, ifUnchanged: true)
        }
        // Stopped halfway, so what is left isn't known.
        guard !gone.isEmpty else { return scan() }
        let kept = chosen
        files.removeAll { gone.contains($0.key) }
        count = files.count
        sortOut()
        // Ticks that were taken off stay off.
        chosen[.copies]?.formIntersection(kept[.copies] ?? [])
        chosen[.cache]?.formIntersection(kept[.cache] ?? [])
    }

    func clearMacCopies() {
        LocalCopies.shared.clear()
        Task { macCopies = await LocalCopies.usedSpace() }
    }
}

/// Decides what a file is from where it is and what it is called.
@MainActor
enum Rules {
    private static func folders(_ node: Node) -> [String] { node.trail.dropFirst().dropLast().map { $0.name.lowercased() } }

    /// Whether removing this is harmless, because the phone or the app makes it again.
    static func isCache(_ node: Node) -> Bool {
        let names = folders(node)
        let made: Set<String> = [".thumbnails", ".thumbs", ".stickerthumbs", ".cache"]
        // Outside Android's own folder, a folder called Cache may be the person's.
        return names.contains(where: made.contains) || (names.first == "android" && names.contains("cache"))
    }

    /// App data is left alone, apart from the photos and files in WhatsApp.
    static func canBeCopy(_ node: Node) -> Bool {
        guard node.size >= 4096, !node.isHidden, !isCache(node), !Deleted.holds(node) else { return false }
        let names = folders(node)
        if names.contains(where: { $0.hasPrefix(".") }) { return false }
        if names.first == "android" { return names.contains { $0.hasPrefix("whatsapp") } && names.contains("media") && names.count > 4 }
        return true
    }

    static func suggestions(_ files: [Node], now: Date = Date()) -> [Suggestion] {
        func isOlder(_ node: Node, _ days: Double) -> Bool {
            node.modified.map { now.timeIntervalSince($0) > days * 86400 } ?? false
        }
        var groups: [String: [Node]] = [:]
        for node in files where !isCache(node) && node.size > 0 {
            let name = node.name.lowercased()
            let ext = (name as NSString).pathExtension
            let names = folders(node)
            // Each file is suggested once, for the clearest reason.
            if Deleted.holds(node) {
                groups["deleted", default: []].append(node)
            } else if name.hasPrefix(".trashed-") {
                groups["bin", default: []].append(node)
            } else if ["crdownload", "part", "partial", "download"].contains(ext) || name.hasPrefix(".pending-"), isOlder(node, 1) {
                groups["unfinished", default: []].append(node)
            } else if Category.of(node) == .app, names.first != "android" {
                groups["apps", default: []].append(node)
            } else if names.contains("sent"), names.contains(where: { $0.hasPrefix("whatsapp") }) {
                groups["sent", default: []].append(node)
            } else if node.isVideo, name.contains("screenrecord") || name.contains("screen_record")
                        || names.contains(where: { $0.contains("screenrecord") || $0.contains("screen record") }), isOlder(node, 60) {
                groups["recordings", default: []].append(node)
            } else if node.isImage, names.contains("screenshots") || name.hasPrefix("screenshot"), isOlder(node, 90) {
                groups["screenshots", default: []].append(node)
            } else if node.isVideo, node.size >= 100_000_000, isOlder(node, 180) {
                groups["videos", default: []].append(node)
            }
        }
        let kinds: [(String, String, String, String)] = [
            ("deleted", "In the Deleted folder", "You moved these there with ⌘⌫. They use space until they are gone.", "trash"),
            ("bin", "In the phone’s own bin", "Deleted in the gallery or files app. Android removes them by itself after 30 days.", "trash.slash"),
            ("unfinished", "Unfinished downloads", "Downloads that stopped before they were complete. They can’t be opened.", "arrow.down.circle.dotted"),
            ("apps", "App installers", "Only needed to install the app. Deleting one doesn’t remove the app.", "shippingbox"),
            ("screenshots", "Screenshots older than 3 months", "Look through these first. Some may be worth keeping.", "camera.viewfinder"),
            ("recordings", "Screen recordings older than 2 months", "Look through these first. Some may be worth keeping.", "record.circle"),
            ("sent", "Sent on WhatsApp", "WhatsApp’s own copies of what you sent. Afterwards the chat can’t open them, so check that you still have the original.", "paperplane"),
            ("videos", "Large videos older than 6 months", "Save them to your Mac first if you want to keep them.", "film"),
        ]
        return kinds.compactMap { id, title, detail, symbol in
            guard let nodes = groups[id] else { return nil }
            return Suggestion(id: id, title: title, detail: detail, symbol: symbol, nodes: nodes.sorted { $0.size > $1.size })
        }
    }
}

// The view

struct OverviewView: View {
    @ObservedObject var model: Overview
    weak var browser: Browser?

    var body: some View {
        VStack(spacing: 0) {
            Picker("", selection: $model.page) {
                ForEach(Overview.Page.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.vertical, 12)
            Divider()
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
            if model.page != .summary, model.stage == .ready, !model.ticked.isEmpty || hasRows {
                Divider()
                bar
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
        .onAppear { if model.stage == .idle { model.scan() } }
    }

    private var hasRows: Bool {
        switch model.page {
        case .summary: return false
        case .large: return !model.large.isEmpty
        case .copies: return !model.copies.isEmpty
        case .cache: return !model.cache.isEmpty
        case .suggestions: return !model.suggestions.isEmpty
        }
    }

    @ViewBuilder private var content: some View {
        switch model.stage {
        case .idle:
            notice("Find out what takes up space", "This looks at every file on the phone. It changes nothing.", "chart.pie") {
                Button("Look Now") { model.scan() }.controlSize(.large)
            }
        case .listing:
            progress("Looking through the phone…", "\(Show.count(model.count, "file")) so far", nil)
        case .comparing(let done, let total):
            progress("Comparing files that look alike…", "\(done.formatted()) of \(total.formatted())", Double(done) / Double(max(1, total)))
        case .failed(let message):
            notice("The phone couldn’t be looked through", message, "exclamationmark.triangle") {
                Button("Try Again") { model.scan() }.controlSize(.large)
            }
        case .ready:
            switch model.page {
            case .summary: SummaryPage(model: model)
            case .large: list(empty: "There are no files over 50 MB.") { FileRows(model.large, model, browser) }
            case .copies: list(empty: "There are no duplicates.") { copyRows }
            case .cache: cachePage
            case .suggestions: list(empty: "There is nothing to suggest. The phone looks tidy.") { suggestionRows }
            }
        }
    }

    private func notice(_ title: String, _ text: String, _ symbol: String, @ViewBuilder action: () -> some View) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol).font(.system(size: 44, weight: .light)).foregroundStyle(.tint)
            Text(title).font(.title3.weight(.semibold))
            Text(text).foregroundStyle(.secondary).multilineTextAlignment(.center)
            action()
        }
        .padding(32)
    }

    private func progress(_ title: String, _ text: String, _ value: Double?) -> some View {
        VStack(spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            ProgressView(value: value).progressViewStyle(.linear).frame(width: 280)
            Text(text).foregroundStyle(.secondary).monospacedDigit()
            Button("Stop") { model.stop() }
        }
    }

    @ViewBuilder private func list(empty: String, @ViewBuilder rows: () -> some View) -> some View {
        if hasRows {
            List { rows() }.listStyle(.inset)
        } else {
            Text(empty).foregroundStyle(.secondary)
        }
    }

    private var copyRows: some View {
        ForEach(model.copies) { group in
            Section {
                FileRow(node: group.keep, model: model, browser: browser, note: group.isLatest ? "Latest, stays" : "Stays")
                ForEach(Array(group.extra), id: \.key) { node in
                    FileRow(node: node, model: model, browser: browser, canKeep: true)
                }
            } header: {
                Text("\(Show.count(group.files.count, "copy").replacingOccurrences(of: "copys", with: "copies")) of \(Show.size(group.keep.size))")
            }
        }
    }

    private var suggestionRows: some View {
        ForEach(model.suggestions) { suggestion in
            SuggestionRow(suggestion: suggestion, model: model, browser: browser)
        }
    }

    private var cachePage: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Small previews and temporary files. The phone and its apps make them again when they need them, so deleting them is safe.")
                Text("Most apps keep their cache where no USB app can reach it. To clear that, open an app’s **Storage** page in the phone’s settings and tap **Clear cache**.")
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Phonder’s own copies on this Mac: \(Show.size(model.macCopies))")
                    Button("Clear") { model.clearMacCopies() }.disabled(model.macCopies == 0)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading).fixedSize(horizontal: false, vertical: true).padding(16)
            Divider()
            list(empty: "There is no cache that can be reached over USB.") { FileRows(model.cache, model, browser) }
                .frame(maxHeight: .infinity)
        }
    }

    private var bar: some View {
        HStack(spacing: 12) {
            Button("Select All") { model.tickAll(true) }
            Button("Select None") { model.tickAll(false) }
            Spacer()
            let ticked = model.ticked
            Text(ticked.isEmpty ? "Nothing selected" : "\(Show.count(ticked.count, "file")), \(Show.size(ticked.reduce(0) { $0 + $1.size }))")
                .foregroundStyle(.secondary).monospacedDigit()
            Button(model.page == .copies ? "Delete Duplicates…" : "Delete…", role: .destructive) {
                Task { await model.deleteTicked() }
            }
            .buttonStyle(.borderedProminent).tint(.red)
            .disabled(ticked.isEmpty || model.isDeleting)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }
}

private struct SummaryPage: View {
    @ObservedObject var model: Overview

    private static let colors: [Category: Color] = [
        .image: .yellow, .video: .purple, .audio: .pink, .document: .blue, .archive: .brown, .app: .green, .other: .gray,
    ]

    private struct Part: Identifiable {
        let id: String
        let size: Int64
        let color: Color
    }

    private var storages: [StorageInfo] { model.phone?.storages ?? [] }
    private var capacity: Int64 { storages.reduce(0) { $0 + $1.capacity } }
    private var free: Int64 { storages.reduce(0) { $0 + $1.free } }

    private var parts: [Part] {
        let known = Category.allCases.compactMap { kind -> Part? in
            guard let size = model.totals[kind], size > 0 else { return nil }
            return Part(id: kind.title, size: size, color: Self.colors[kind] ?? .gray)
        }.sorted { $0.size > $1.size }
        let rest = capacity - free - known.reduce(0) { $0 + $1.size }
        return known + (rest > 0 ? [Part(id: "Apps and system", size: rest, color: Color(nsColor: .tertiaryLabelColor))] : [])
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .firstTextBaseline) {
                    Text(model.phone?.name ?? "").font(.title2.weight(.semibold))
                    Spacer()
                    Text("\(Show.size(free)) available of \(Show.size(capacity))").foregroundStyle(.secondary)
                    Button("Look Again") { model.scan() }
                }
                GeometryReader { area in
                    HStack(spacing: 1) {
                        ForEach(parts) { part in
                            Rectangle().fill(part.color)
                                .frame(width: max(1, area.size.width * CGFloat(part.size) / CGFloat(max(1, capacity))))
                                .help("\(part.id): \(Show.size(part.size))")
                        }
                        Spacer(minLength: 0)
                    }
                    .background(Color(nsColor: .quaternaryLabelColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                }
                .frame(height: 22)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), alignment: .leading)], alignment: .leading, spacing: 10) {
                    ForEach(parts) { part in
                        HStack(spacing: 8) {
                            Circle().fill(part.color).frame(width: 10, height: 10)
                            Text(part.id)
                            Text(Show.size(part.size)).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
                VStack(spacing: 0) {
                    row(.copies, "doc.on.doc", "Duplicates", "The same file saved more than once, also under other names",
                        model.copies.reduce(0) { $0 + $1.keep.size * Int64($1.extra.count) })
                    row(.large, "arrow.up.left.and.arrow.down.right", "Large files", "Everything over 50 MB",
                        model.large.reduce(0) { $0 + $1.size })
                    row(.cache, "clock.arrow.circlepath", "Cache", "Safe to delete", model.cache.reduce(0) { $0 + $1.size })
                    row(.suggestions, "lightbulb", "Suggestions", "Files you may not need any more",
                        model.suggestions.reduce(0) { $0 + $1.size }, isLast: true)
                }
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor)))
            }
            .padding(24)
        }
    }

    private func row(
        _ page: Overview.Page, _ symbol: String, _ title: String, _ detail: String, _ size: Int64, isLast: Bool = false
    ) -> some View {
        Button { model.page = page } label: {
            VStack(spacing: 0) {
                HStack(spacing: 14) {
                    Image(systemName: symbol).font(.system(size: 18)).foregroundStyle(.tint).frame(width: 28)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).font(.body.weight(.medium))
                        Text(detail).font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(size == 0 ? "None" : Show.size(size)).monospacedDigit()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14).padding(.vertical, 11)
                if !isLast { Divider().padding(.leading, 56) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private struct FileRows: View {
    let nodes: [Node]
    let model: Overview
    weak var browser: Browser?

    init(_ nodes: [Node], _ model: Overview, _ browser: Browser?) {
        self.nodes = nodes
        self.model = model
        self.browser = browser
    }

    var body: some View {
        ForEach(nodes, id: \.key) { FileRow(node: $0, model: model, browser: browser) }
    }
}

private struct SuggestionRow: View {
    let suggestion: Suggestion
    @ObservedObject var model: Overview
    weak var browser: Browser?
    @State private var isOpen = false

    var body: some View {
        DisclosureGroup(isExpanded: $isOpen) {
            FileRows(suggestion.nodes, model, browser)
        } label: {
            HStack(spacing: 12) {
                Toggle("", isOn: Binding { model.isTicked(suggestion.nodes) } set: { model.tick(suggestion.nodes, $0) })
                    .labelsHidden().accessibilityLabel(suggestion.title)
                Image(systemName: suggestion.symbol).font(.system(size: 17)).foregroundStyle(.tint).frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text(suggestion.title).font(.body.weight(.medium))
                    Text(suggestion.detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Text("\(Show.count(suggestion.nodes.count, "file")), \(Show.size(suggestion.size))")
                    .foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.vertical, 6)
            .contentShape(Rectangle())
            .onTapGesture { isOpen.toggle() }
        }
    }
}

private struct FileRow: View {
    let node: Node
    @ObservedObject var model: Overview
    weak var browser: Browser?
    /// Shown instead of a tick box, for the file that stays.
    var note: String?
    var canKeep = false

    private var place: String { node.trail.dropLast().map(\.name).joined(separator: " › ") }

    var body: some View {
        HStack(spacing: 10) {
            if note == nil {
                Toggle("", isOn: Binding { model.isTicked([node]) } set: { model.tick([node], $0) })
                    .labelsHidden().accessibilityLabel(node.name)
            } else {
                Image(systemName: "checkmark.seal.fill").foregroundStyle(.green).frame(width: 16)
            }
            Picture(node: node).frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(node.name).lineLimit(1).truncationMode(.middle)
                Text(place).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 16)
            if let note { Text(note).font(.caption.weight(.medium)).foregroundStyle(.green) }
            Text(Show.date(node.modified)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            Text(Show.size(node.size)).monospacedDigit().frame(width: 76, alignment: .trailing)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { look() }
        .contextMenu {
            Button("Quick Look") { look() }
            Button("Show in Folder") { browser?.locate(node) }
            if canKeep { Button("Keep This One Instead") { model.keepInstead(node) } }
        }
        .help(node.path)
    }

    private func look() {
        guard let browser else { return }
        // From the run loop: Quick Look can't load a file while the main queue is busy.
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated { QuickLook.shared.toggle([node], in: browser) }
        }
    }
}

private struct Picture: NSViewRepresentable {
    let node: Node
    func makeNSView(context: Context) -> FileIconView { FileIconView(frame: .zero) }
    func updateNSView(_ view: FileIconView, context: Context) {
        if view.node?.key != node.key { view.show(node) }
    }
    static func dismantleNSView(_ view: FileIconView, coordinator: ()) { view.clear() }
}
