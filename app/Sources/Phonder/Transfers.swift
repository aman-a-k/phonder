import SwiftUI

/// What to do when an item with the same name is already there.
enum Clash: String {
    case replace, skip, keepBoth
}

/// One copy, move or delete, as shown in the progress window.
@MainActor
final class Transfer: ObservableObject, Identifiable {
    let id = UUID()
    let title: String
    let symbol: String
    @Published var detail = "Preparing…"
    /// `nil` while the amount of work isn't known.
    @Published var fraction: Double?
    @Published var isStopping = false
    fileprivate var task: Task<Void, Never>?

    init(title: String, symbol: String) {
        self.title = title
        self.symbol = symbol
    }

    func stop() {
        isStopping = true
        detail = "Stopping…"
        task?.cancel()
    }

    fileprivate func update(_ message: JSON) {
        guard !isStopping else { return }
        guard let progress = message["progress"] as? JSON else {
            detail = "Preparing…"
            fraction = nil
            return
        }
        let (done, total) = (progress.int("done"), progress.int("total"))
        guard progress["totalFiles"] != nil else {
            // A count of items, not of bytes.
            fraction = total > 0 ? Double(done) / Double(total) : nil
            detail = "\(done) of \(total)"
            return
        }
        fraction = total > 0 ? min(1, Double(done) / Double(total)) : nil
        detail = "\(Show.size(done)) of \(Show.size(total))"
        let speed = (progress["speed"] as? NSNumber)?.doubleValue ?? 0
        if speed > 1000, total > done {
            detail += " · \(Show.size(Int64(speed)))/s · \(Self.remaining(Double(total - done) / speed))"
        }
    }

    private static func remaining(_ seconds: Double) -> String {
        switch seconds {
        case ..<5: return "a few seconds left"
        case ..<60: return "about \(Int(seconds / 5) * 5) seconds left"
        case ..<3600:
            let minutes = Int((seconds / 60).rounded(.up))
            return "about \(minutes) minute\(minutes == 1 ? "" : "s") left"
        default:
            return String(format: "about %.1f hours left", seconds / 3600)
        }
    }
}

/// Runs copies and shows them in one small window, as Finder does.
@MainActor
final class TransferCenter: ObservableObject {
    static let shared = TransferCenter()

    @Published private(set) var active: [Transfer] = []
    private var window: NSPanel?

    /// Starts a job. Problems are shown to the person, except when `quiet`.
    /// The result is `nil` if the job was stopped or failed.
    @discardableResult
    func run(_ title: String, symbol: String, op: String, _ arguments: JSON, quiet: Bool = false) async -> JSON? {
        let transfer = Transfer(title: title, symbol: symbol)
        active.append(transfer)
        showSoon(transfer)
        let work = Task { () -> Result<JSON, Error> in
            do {
                let answer = try await Engine.shared.call(op, arguments) { [weak transfer] in transfer?.update($0) }
                return .success(answer.json)
            } catch {
                return .failure(error)
            }
        }
        transfer.task = Task { await withTaskCancellationHandler { _ = await work.value } onCancel: { work.cancel() } }
        let result = await work.value
        active.removeAll { $0 === transfer }
        if active.isEmpty { window?.orderOut(nil) }
        switch result {
        case .success(let json):
            if !quiet { Problems.show(json.list("failed"), during: title) }
            return json
        case .failure(let error):
            if !quiet { Problems.show(error, during: title) }
            return nil
        }
    }

    /// Quick jobs finish before the window would only flash up.
    private func showSoon(_ transfer: Transfer) {
        Task {
            try? await Task.sleep(nanoseconds: 500_000_000)
            if active.contains(where: { $0 === transfer }) { showWindow() }
        }
    }

    func showWindow() {
        if window == nil {
            let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 430, height: 90),
                                styleMask: [.titled, .closable, .utilityWindow, .nonactivatingPanel],
                                backing: .buffered, defer: true)
            panel.title = "Copy"
            panel.isReleasedWhenClosed = false
            panel.hidesOnDeactivate = false
            let hosting = NSHostingController(rootView: TransfersView(center: self))
            hosting.sizingOptions = .preferredContentSize
            panel.contentViewController = hosting
            panel.center()
            panel.setFrameAutosaveName("Transfers")
            window = panel
        }
        window?.orderFront(nil)
    }

    func stopAll() { active.forEach { $0.stop() } }
}

struct TransfersView: View {
    @ObservedObject var center: TransferCenter

    var body: some View {
        VStack(spacing: 0) {
            if center.active.isEmpty {
                Text("Nothing is being copied.").foregroundStyle(.secondary).padding(24)
            }
            ForEach(center.active) { transfer in
                TransferRow(transfer: transfer)
                if transfer.id != center.active.last?.id { Divider() }
            }
        }
        .frame(width: 430)
    }
}

private struct TransferRow: View {
    @ObservedObject var transfer: Transfer

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: transfer.symbol)
                .font(.system(size: 24)).foregroundStyle(.tint).frame(width: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(transfer.title).lineLimit(1).truncationMode(.middle)
                ProgressView(value: transfer.fraction).progressViewStyle(.linear)
                Text(transfer.detail).font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }
            Button(action: transfer.stop) {
                Image(systemName: "xmark.circle.fill").font(.system(size: 16)).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .disabled(transfer.isStopping)
            .help("Stop")
            .accessibilityLabel("Stop")
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
    }
}

/// Explains what went wrong.
@MainActor
enum Problems {
    /// Set by the self-test, which has nobody to press OK.
    static var log: ((String) -> Void)?

    static func show(_ error: Error, during action: String? = nil) {
        if error is CancellationError || (error as? EngineError)?.isCancel == true { return }
        alert(action.map { "“\($0)” couldn’t be finished." } ?? "That didn’t work.", error.localizedDescription)
    }

    static func show(_ failed: [JSON], during action: String) {
        guard !failed.isEmpty else { return }
        let lines = failed.prefix(6).map {
            let name = $0.text("name")
            return name.isEmpty ? $0.text("message") : "\(name): \($0.text("message"))"
        }
        let more = failed.count > 6 ? "\nand \(failed.count - 6) more." : ""
        alert("\(Show.count(failed.count, "item")) couldn’t be handled.", lines.joined(separator: "\n") + more)
    }

    static func alert(_ title: String, _ text: String) {
        if let log { return log("\(title) \(text)") }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.alertStyle = .warning
        alert.runModal()
    }
}

/// Asks what to do about names that are already taken.
@MainActor
enum ClashPrompt {
    struct Entry {
        let name: String
        let isFolder: Bool
    }

    /// Set by the self-test.
    static var automatic: Clash?

    /// One choice per entry (`nil` where the name is free), or `nil` if the person stopped.
    static func resolve(_ entries: [Entry], existing: (String) -> Bool?) -> [Clash?]? {
        var choices: [Clash?] = []
        var forAll: Clash?
        let clashing = entries.filter { existing($0.name) != nil }.count
        var asked = 0
        for entry in entries {
            guard let isFolder = existing(entry.name) else {
                choices.append(nil)
                continue
            }
            asked += 1
            if let decided = forAll ?? automatic {
                choices.append(decided)
                continue
            }
            let merge = isFolder && entry.isFolder
            let alert = NSAlert()
            alert.messageText = "\(entry.isFolder ? "A folder" : "An item") named “\(entry.name)” already exists in this location."
            alert.informativeText = merge
                ? "Merging adds the new items to the existing folder and replaces files that have the same name."
                : "Do you want to replace it with the one you’re copying?"
            alert.addButton(withTitle: "Keep Both")
            alert.addButton(withTitle: "Stop")
            alert.addButton(withTitle: merge ? "Merge" : "Replace")
            if clashing > asked {
                alert.addButton(withTitle: "Skip")
                alert.showsSuppressionButton = true
                alert.suppressionButton?.title = "Apply to All"
            }
            let answer: Clash
            switch alert.runModal() {
            case .alertFirstButtonReturn: answer = .keepBoth
            case .alertSecondButtonReturn: return nil
            case .alertThirdButtonReturn: answer = .replace
            default: answer = .skip
            }
            if alert.suppressionButton?.state == .on { forAll = answer }
            choices.append(answer)
        }
        return choices
    }
}
