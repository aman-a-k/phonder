import SwiftUI

enum Preference {
    static let showHidden = "showHidden"
    static let foldersFirst = "foldersFirst"
    static let confirmDelete = "confirmDelete"
    static let saveFolder = "saveFolder"
    static let viewMode = "viewMode"
    static let iconSize = "iconSize"
    static let showPathBar = "showPathBar"
    static let showStatusBar = "showStatusBar"
    static let showPreview = "showPreview"
    static let sortKey = "sortKey"
    static let groupKey = "groupKey"
    static let sortAscending = "sortAscending"

    static func register() {
        UserDefaults.standard.register(defaults: [
            showHidden: false, foldersFirst: true, confirmDelete: true,
            iconSize: 72.0, showPathBar: true, showStatusBar: true,
            viewMode: ViewMode.icons.rawValue, sortKey: SortKey.name.rawValue, sortAscending: true,
        ])
    }

    static func flag(_ key: String) -> Bool { UserDefaults.standard.bool(forKey: key) }

    /// Where "Save to Mac" puts files.
    static var destination: URL {
        if let path = UserDefaults.standard.string(forKey: saveFolder) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
    }
}

extension Notification.Name {
    static let preferencesChanged = Notification.Name("preferencesChanged")
}

struct SettingsView: View {
    @AppStorage(Preference.showHidden) private var showHidden = false
    @AppStorage(Preference.foldersFirst) private var foldersFirst = true
    @AppStorage(Preference.confirmDelete) private var confirmDelete = true
    @State private var destination = Preference.destination

    var body: some View {
        Form {
            LabeledContent("Save files to:") {
                HStack {
                    Image(nsImage: NSWorkspace.shared.icon(forFile: destination.path))
                        .resizable().frame(width: 16, height: 16)
                    Text(FileManager.default.displayName(atPath: destination.path))
                    Button("Choose…", action: choose)
                }
            }
            Toggle("Keep folders on top when sorting", isOn: $foldersFirst)
            Toggle("Show hidden files", isOn: $showHidden)
            Toggle("Ask before deleting for good", isOn: $confirmDelete)
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize()
        .onChange(of: showHidden) { _ in changed() }
        .onChange(of: foldersFirst) { _ in changed() }
    }

    private func changed() {
        NotificationCenter.default.post(name: .preferencesChanged, object: nil)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = destination
        guard panel.runModal() == .OK, let url = panel.url else { return }
        UserDefaults.standard.set(url.path, forKey: Preference.saveFolder)
        destination = url
    }
}
