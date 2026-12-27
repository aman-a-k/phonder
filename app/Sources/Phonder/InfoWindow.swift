import SwiftUI

/// Finder's Get Info, for something on a phone.
@MainActor
enum InfoWindow {
    private static var open: [Node.Key: NSWindow] = [:]

    static func show(_ node: Node) {
        if let window = open[node.key] { return window.makeKeyAndOrderFront(nil) }
        let hosting = NSHostingController(rootView: NodeInfoView(node: node))
        hosting.sizingOptions = .preferredContentSize
        let window = NSWindow(contentViewController: hosting)
        window.title = "\(node.name) Info"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.tabbingMode = .disallowed
        window.center()
        open[node.key] = window
        var token: NSObjectProtocol?
        token = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated { open[node.key] = nil }
            token.map(NotificationCenter.default.removeObserver)
        }
        window.makeKeyAndOrderFront(nil)
    }
}

private struct NodeInfoView: View {
    let node: Node
    @State private var picture: NSImage?
    @State private var measured: String?

    private var storage: StorageInfo? {
        PhoneStore.shared.phone(node.key.phone)?.storage(node.key.storage)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(nsImage: picture ?? node.icon).resizable().scaledToFit().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.name).font(.headline).textSelection(.enabled).lineLimit(3)
                    Text(size).foregroundStyle(.secondary)
                }
            }
            Divider()
            Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 6) {
                row("Kind", node.isRoot ? "Phone storage" : node.kind)
                if node.isRoot, let storage {
                    row("Capacity", Show.size(storage.capacity))
                    row("Available", Show.size(storage.free))
                    row("Used", Show.size(storage.capacity - storage.free))
                } else {
                    row("Size", size)
                    row("Where", node.trail.dropLast().map(\.name).joined(separator: " ▸ "))
                    if node.created != nil { row("Created", Show.date(node.created)) }
                    row("Modified", Show.date(node.modified))
                    if node.pixels.width > 0 {
                        row("Dimensions", "\(Int(node.pixels.width)) × \(Int(node.pixels.height))")
                    }
                }
                if let phone = PhoneStore.shared.phone(node.key.phone) {
                    row("Phone", phone.name)
                    if !phone.version.isEmpty, node.isRoot { row("Version", phone.version) }
                    if let speed = phone.speed, node.isRoot { row("Connection", speed) }
                }
            }
        }
        .padding(18)
        .frame(width: 320, alignment: .leading)
        .task { await measure() }
        .onAppear { _ = Thumbnails.shared.request(node) { picture = $0 } }
    }

    private func row(_ title: String, _ value: String) -> some View {
        GridRow {
            Text("\(title):").foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .font(.callout)
    }

    private var size: String {
        if node.isRoot, let storage { return "\(Show.size(storage.free)) available" }
        return node.isFolder ? measured ?? "Calculating size…" : Show.size(node.size)
    }

    private func measure() async {
        guard node.isFolder, !node.isRoot else { return }
        do {
            let json = try await Engine.shared.call(
                "measure", ["phone": node.key.phone, "items": [node.reference]]).json
            measured = "\(Show.size(json.int("bytes"))) for \(Show.count(Int(json.int("files")), "file"))"
        } catch {
            measured = "Unknown"
        }
    }
}
