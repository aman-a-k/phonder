import AppKit
import Quartz

/// Drives the real app against the simulated phone, checks the results on disk, and takes pictures
/// of every view. The build runs it with PHONDER_DEMO and PHONDER_SELFTEST set.
@MainActor
final class SelfTest {
    private let browser: Browser
    private let output: URL
    private let phone: URL
    private var report: [String] = []
    private var failures = 0

    init(_ browser: Browser, output: URL) {
        self.browser = browser
        self.output = output
        phone = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PHONDER_DEMO"] ?? "/nonexistent")
            .appendingPathComponent("internal")
    }

    private func check(_ what: String, _ passed: Bool) {
        report.append("\(passed ? "ok  " : "FAIL") \(what)")
        if !passed { failures += 1 }
        print(report.last!)
        fflush(stdout)
    }

    private func wait(_ what: String, seconds: Double = 12, until ready: () -> Bool) async {
        let end = Date().addingTimeInterval(seconds)
        while !ready(), Date() < end { try? await Task.sleep(nanoseconds: 50_000_000) }
        check(what, ready())
    }

    private func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

    private func onPhone(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: phone.appendingPathComponent(path).path)
    }

    private func node(_ path: String) async -> Node? {
        guard var at = PhoneStore.shared.phones.first?.roots.first else { return nil }
        for part in path.split(separator: "/") {
            _ = try? await PhoneStore.shared.load(at)
            guard let next = at.children?.first(where: { $0.name == part }) else { return nil }
            at = next
        }
        _ = at.isFolder ? try? await PhoneStore.shared.load(at) : nil
        return at
    }

    private func photograph(_ name: String, _ window: NSWindow? = nil) async {
        await pause(1.2)
        guard let window = window ?? browser.window else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        task.arguments = ["-x", "-o", "-l\(window.windowNumber)", output.appendingPathComponent("\(name).png").path]
        try? task.run()
        while task.isRunning { try? await Task.sleep(nanoseconds: 50_000_000) }
        // Works without the screen recording permission, but leaves out blurred backgrounds.
        if let view = window.contentView?.superview, let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?
                .write(to: output.appendingPathComponent("\(name)-plain.png"))
        }
    }

    func run() async {
        try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        Problems.log = { [weak self] in
            self?.report.append("     message: \($0)")
            print("     message: \($0)")
        }
        UserDefaults.standard.set(true, forKey: Preference.showPathBar)
        browser.window?.setContentSize(NSSize(width: 1100, height: 680))
        browser.window?.center()
        await wait("finds the phone") { PhoneStore.shared.phones.first?.state == .ready }
        await wait("fills the sidebar") { PhoneStore.shared.phones.first?.favorites.count ?? 0 >= 5 }
        await wait("shows the storage") { self.browser.folder?.isRoot == true && self.browser.folder?.children != nil }
        browser.setMode(.icons)
        await photograph("1-storage")

        if let camera = await node("DCIM/Camera") {
            browser.go(to: camera)
            await wait("opens a folder") { self.browser.folder?.key == camera.key }
            let photos = camera.children?.filter(\.isImage) ?? []
            await wait("draws photo thumbnails", seconds: 30) { photos.allSatisfy { Thumbnails.shared.cached($0) != nil } }
            if let sideways = photos.first(where: { $0.name.contains("portrait") }),
               let size = Thumbnails.shared.cached(sideways)?.size {
                check("turns portrait photos upright", size.height > size.width)
            }
            if let video = camera.children?.first(where: \.isVideo) {
                await wait("draws video thumbnails", seconds: 20) { Thumbnails.shared.cached(video) != nil }
            }
            if let downloads = await node("Download"), let college = await node("Documents/College"),
               let documents = await node("Documents"), let music = await node("Music") {
                browser.go(to: downloads)
                let pages = (downloads.children ?? []).filter(\.isPDF)
                await wait("draws PDF pages") { !pages.isEmpty && pages.allSatisfy { Thumbnails.shared.cached($0) != nil } }
                if let ticket = pages.first(where: { $0.name.contains("pass") }),
                   let size = Thumbnails.shared.cached(ticket)?.size {
                    check("turns rotated PDF pages", size.width > size.height)
                }
                await photograph("12-downloads")
                browser.go(to: documents)
                let files = (documents.children ?? []).filter(\.isDocument)
                await wait("draws the first page of documents", seconds: 25) {
                    files.contains { $0.name.hasSuffix(".txt") && Thumbnails.shared.cached($0) != nil }
                }
                await photograph("13-documents")
                browser.go(to: music)
                await wait("draws album art") { (music.children ?? []).contains { Thumbnails.shared.cached($0) != nil } }
                await photograph("14-music")
                browser.go(to: college)
                await pause(1)
                check("damaged PDFs keep their icon", (college.children ?? []).allSatisfy { Thumbnails.shared.cached($0) == nil })
                browser.go(to: camera)
                await pause(0.6)
            }
            if let first = photos.first { browser.fileView?.select([first.key]) }
            await photograph("2-icons")
            browser.setMode(.list)
            await photograph("3-list")
            check("keeps the selection between views", browser.selected.count == 1)
            browser.setMode(.columns)
            await photograph("4-columns")
            browser.setMode(.gallery)
            await pause(1.5)
            await photograph("5-gallery")
            browser.window?.appearance = NSAppearance(named: .darkAqua)
            browser.setMode(.icons)
            await photograph("6-dark")
            browser.window?.appearance = nil
            InfoWindow.show(camera)
            await pause(1)
            if let info = NSApp.windows.first(where: { $0.title == "Camera Info" }) {
                await photograph("7-info", info)
                info.close()
            } else {
                check("opens Get Info", false)
            }
        } else {
            check("opens a folder", false)
        }

        await editing()
        await copying()
        await deleting()
        await speed()
        await grouping()
        await tidying()
        await handing()
        await shortcuts()
        await searching()
        await history()
        finish()
    }

    private func editing() async {
        guard let documents = await node("Documents") else { return check("finds Documents", false) }
        for mode in ViewMode.allCases where mode != .gallery {
            browser.go(to: documents)
            browser.setMode(mode)
            await pause(0.4)
            check("adds to the folder on screen \(mode.title)", browser.fileView?.activeFolder?.key == documents.key)
            print("     in: \(browser.fileView?.activeFolder?.trail.map(\.name) ?? []), selected: \(browser.selected.map(\.name))")
            browser.newFolder(nil)
            await wait("makes a folder \(mode.title)") { self.onPhone("Documents/untitled folder") }
            await wait("starts renaming \(mode.title)") { self.browser.window?.firstResponder is NSTextView }
            if let editor = browser.window?.firstResponder as? NSTextView {
                editor.string = "Made \(mode.title)"
                editor.didChangeText()
                browser.window?.makeFirstResponder(browser.focusTarget)
            }
            await wait("renames it \(mode.title)") { self.onPhone("Documents/Made \(mode.title)") }
            await pause(1)
            if let made = await node("Documents/Made \(mode.title)") {
                await FileActions.delete([made])
                check("deletes it \(mode.title)", !onPhone("Documents/Made \(mode.title)"))
            }
        }
    }

    private func grouping() async {
        guard let camera = await node("DCIM/Camera") else { return check("finds the camera folder", false) }
        browser.go(to: camera)
        browser.setMode(.icons)
        await pause(0.6)
        await press("2", [.command, .control])
        let count = browser.shownItems.count
        let titles = GroupKey.kind.split(browser.shownItems).map(\.title)
        check("⌃⌘2 groups by kind", browser.groupKey == .kind && titles == ["Images", "Videos"])
        await photograph("15-groups")
        for mode in [ViewMode.list, .icons] {
            browser.setMode(mode)
            await pause(0.4)
            let wanted = Set(browser.shownItems.map(\.key))
            browser.fileView?.select(wanted)
            check("groups hold every item \(mode.title)", browser.selected.count == count)
            if mode == .list { await photograph("16-groups-list") }
        }
        let now = Date()
        func made(_ days: Double, _ size: Int64) -> Node {
            let file = Node(key: .init(phone: "x", storage: 1, handle: UInt64(days) + 1), name: "a.txt", isFolder: false, parent: nil)
            file.update(["name": "a.txt", "size": size, "modified": now.timeIntervalSince1970 - days * 86400])
            return file
        }
        let ages = GroupKey.modified.split([made(1, 1), made(5000, 5), made(0, 2_000_000), made(5, 3), made(20, 4)], now: now)
        check("groups dates like Finder",
              Array(ages.map(\.title).prefix(4)) == ["Today", "Yesterday", "Previous 7 Days", "Previous 30 Days"] && ages.count == 5)
        await press("0", [.command, .control])
        check("⌃⌘0 stops grouping", browser.groupKey == .none)
    }

    private func tidying() async {
        let same = Data((0..<300_000).map { UInt8($0 % 249) })
        let day = 86400.0
        func put(_ path: String, _ data: Data, _ age: Double) {
            let file = phone.appendingPathComponent(path)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: file)
            try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-age * day)], ofItemAtPath: file.path)
        }
        put("Download/Invoice.pdf", same, 40)
        put("Download/Invoice (1).pdf", same, 10)
        put("Documents/Renamed copy.pdf", same, 2)
        put("DCIM/.thumbnails/1.jpg", Data(count: 9000), 5)
        put("Download/film.mp4.crdownload", Data(count: 70_000), 5)
        await pause(2)
        guard let phone = PhoneStore.shared.phones.first else { return }
        await press("o", [.command, .option])
        check("⌥⌘O opens the overview", browser.isOverview && browser.selected.isEmpty)
        let model = Overview.of(phone)
        await wait("looks through the phone", seconds: 40) { model.stage == .ready }
        await photograph("17-overview")
        let group = model.copies.first { $0.files.contains { $0.name == "Invoice.pdf" } }
        check("finds copies under other names", group?.files.count == 3)
        check("keeps the latest one", group?.keep.name == "Renamed copy.pdf")
        check("finds the cache", model.cache.contains { $0.name == "1.jpg" })
        check("suggests installers and unfinished downloads",
              Set(model.suggestions.map(\.id)).isSuperset(of: ["apps", "unfinished"]))
        model.page = .suggestions
        await photograph("18-suggestions")
        check("suggestions start unticked", model.ticked.isEmpty)
        model.page = .cache
        await photograph("19-cache")
        await model.deleteTicked()
        check("deletes the cache", !onPhone("DCIM/.thumbnails/1.jpg"))
        model.page = .copies
        await photograph("20-duplicates")
        // Leave the other copies among the made-up photos alone.
        model.tickAll(false)
        model.tick(Array(group?.extra ?? []), true)
        await model.deleteTicked()
        check("deletes the older copies", !onPhone("Download/Invoice.pdf") && !onPhone("Download/Invoice (1).pdf"))
        check("leaves the latest copy", onPhone("Documents/Renamed copy.pdf"))
        check("takes them off the list", !model.copies.contains { $0.files.contains { $0.name.hasPrefix("Invoice") } })
        await press("[")
        check("⌘[ leaves the overview", !browser.isOverview)
    }

    /// Giving files to other apps.
    private func handing() async {
        guard let camera = await node("DCIM/Camera"), let video = camera.children?.first(where: \.isVideo) else {
            return check("finds a video", false)
        }
        // An app's private folder. Only the promised file may ever appear in it.
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("other-app-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for isReady in [false, true] {
            LocalCopies.shared.clear()
            if isReady { _ = await LocalCopies.shared.fetch(video) }
            let provider = PhoneItemProvider.make(video)
            let offersFile = provider.writableTypes(for: .general).contains(.fileURL)
            check(isReady ? "offers a file that is ready" : "promises a file that isn’t ready", offersFile == isReady)
            let target = folder.appendingPathComponent("ready-\(isReady).mp4")
            var answered = false, strangers = false
            PromiseKeeper.shared.filePromiseProvider(provider, writePromiseTo: target) { error in answered = error == nil }
            for _ in 0..<200 where !answered {
                await pause(0.02)
                let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
                if names.contains(where: { !$0.hasPrefix("ready-") }) { strangers = true }
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.int64Value
            check("hands a video to another app", answered && !strangers && size == video.size)
        }
        browser.go(to: camera)
        browser.setMode(.icons)
        await pause(0.6)
        browser.fileView?.select([video.key])
        browser.copy(nil)
        await Clipboard.makeReady()
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        check("⌘C gives other apps a real file", urls?.count == 1 && urls?.first?.lastPathComponent == video.name)
        check("⌘C still knows the phone item", DraggedItem.read(from: .general).first?.key == video.key)
    }

    /// Deleting and moving must not disturb the other items, or keep the person waiting.
    private func speed() async {
        guard let camera = await node("DCIM/Camera"), let pictures = await node("Pictures") else {
            return check("finds the camera folder", false)
        }
        browser.setMode(.icons)
        browser.go(to: camera)
        func icons(_ view: NSView?) -> [FileIconView] {
            guard let view else { return [] }
            return (view as? FileIconView).map { [$0] } ?? view.subviews.flatMap(icons)
        }
        func onScreen() -> [FileIconView] { icons(browser.fileView?.view).filter { $0.node != nil } }
        await wait("shows every picture") { onScreen().count >= 11 && onScreen().allSatisfy(\.showsPicture) }
        let photos = browser.shownItems.filter(\.isImage)
        guard photos.count > 4 else { return check("has photos", false) }

        // With the preview open, it goes on to the next photo.
        browser.fileView?.select([photos[1].key])
        browser.previewItems(nil)
        await pause(1.2)
        let start = Date()
        browser.deleteItems(nil)
        let shown = Date().timeIntervalSince(start)
        check("a deleted file leaves the window within 50 ms", shown < 0.05 && !browser.shownItems.contains { $0.key == photos[1].key })
        check("the preview goes on to the next file", browser.selected.first?.key == photos[2].key)
        var lost = false
        var taken: TimeInterval?
        while Date().timeIntervalSince(start) < 3.5 {
            await pause(0.02)
            if !onScreen().allSatisfy(\.showsPicture) { lost = true }
            if taken == nil, onPhone("Deleted/\(photos[1].name)") { taken = Date().timeIntervalSince(start) }
        }
        check("the other files keep their pictures", !lost && onScreen().count >= 10)
        check("a deleted file is in Deleted soon", (taken ?? 9) < 0.5)
        report.append(String(format: "     deleting: window %.0f ms, phone %.0f ms", shown * 1000, (taken ?? 9) * 1000))
        if QuickLook.shared.isOpen { browser.previewItems(nil) }
        browser.undoManagerForTest.undo()
        await wait("⌘Z brings the photo back") { self.onPhone("DCIM/Camera/\(photos[1].name)") }

        // Without the preview, in every view, and at the end of the folder.
        await pause(1)
        for mode in ViewMode.allCases {
            browser.setMode(mode)
            await pause(0.5)
            let shown = browser.shownItems
            for (index, next) in [(2, 3), (shown.count - 1, shown.count - 2)] {
                let target = shown[index]
                browser.fileView?.select([target.key])
                browser.deleteItems(nil)
                check("deleting \(mode.title) selects the one next to it", browser.selected.map(\.key) == [shown[next].key])
                await wait("moves it to Deleted") { self.onPhone("Deleted/\(target.name)") }
                check("the selection stays", browser.selected.map(\.key) == [shown[next].key])
                await pause(0.3)
                browser.undoManagerForTest.undo()
                await wait("⌘Z brings it back") { self.onPhone("DCIM/Camera/\(target.name)") }
                await pause(0.6)
            }
        }
        browser.setMode(.icons)

        // Moving to a folder that has been listed.
        await pause(1)
        let items = photos.prefix(4).compactMap { photo in browser.shownItems.first { $0.name == photo.name } }.map(DraggedItem.init)
        let began = Date()
        let handles = await FileActions.relocate(items, to: pictures, copy: false, isFresh: true)
        let spent = Date().timeIntervalSince(began)
        report.append(String(format: "     moving 4 files: %.0f ms", spent * 1000))
        check("moves files quickly", handles.count == 4 && spent < 0.5)
        check("moved files leave their folder", !browser.shownItems.contains { node in items.contains { $0.key == node.key } })
        check("moved files are in the new folder", handles.allSatisfy { handle in pictures.children?.contains { $0.key.handle == handle } == true })
        let back = zip(items, handles).map { DraggedItem(key: pictures.key.with($1), parent: pictures.key, name: $0.name, isFolder: false) }
        _ = await FileActions.relocate(back, to: camera, copy: false)
        await wait("moves them back") { items.allSatisfy { self.onPhone("DCIM/Camera/\($0.name)") } }
        await pause(2.5)
    }

    private func deleting() async {
        let top = phone.appendingPathComponent("Documents")
        for name in ["Bin me.txt", "Bin/me.txt", "Again.txt"] {
            let file = top.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("one".utf8).write(to: file)
        }
        await pause(1.5)
        guard let documents = await node("Documents") else { return check("finds Documents", false) }
        browser.setMode(.icons)
        browser.go(to: documents)
        await pause(1)
        let items = ["Bin", "Again.txt", "Bin me.txt"].compactMap { name in browser.shownItems.first { $0.name == name } }
        check("lists the files to delete", items.count == 3)
        // Quick presses, before the Deleted folder exists.
        let backspace = String(UnicodeScalar(NSBackspaceCharacter)!)
        for item in items {
            browser.fileView?.select([item.key])
            await press(backspace, wait: 0.05)
            check("⌘⌫ takes “\(item.name)” away at once", !browser.shownItems.contains { $0.key == item.key })
        }
        var cameBack = false
        for _ in 0..<20 {
            await pause(0.05)
            if browser.shownItems.contains(where: { node in items.contains { $0.key == node.key } }) { cameBack = true }
        }
        check("deleted items don’t flash back", !cameBack)
        await wait("⌘⌫ moves to Deleted") {
            self.onPhone("Deleted/Bin me.txt") && self.onPhone("Deleted/Bin/me.txt") && self.onPhone("Deleted/Again.txt")
        }
        check("nothing is left behind", !onPhone("Documents/Bin me.txt") && !onPhone("Documents/Bin") && !onPhone("Deleted 2"))
        await wait("Deleted is in the sidebar") {
            PhoneStore.shared.phones.first?.favorites.contains { $0.title == Deleted.name } == true
        }
        await pause(1)
        await press("z")
        await wait("⌘Z brings the last one back") { self.onPhone("Documents/\(items[2].name)") }
        await pause(1)
        check("⌘Z leaves the others in Deleted", onPhone("Deleted/\(items[0].name)") && onPhone("Deleted/\(items[1].name)"))
        await press("z")
        await wait("⌘Z again brings back the one before") { self.onPhone("Documents/\(items[1].name)") }
        await pause(1)
        check("⌘Z still leaves the first in Deleted", onPhone("Deleted/\(items[0].name)"))
        await press("z", [.command, .shift])
        await wait("⇧⌘Z deletes it again") { self.onPhone("Deleted/\(items[1].name)") }
        await pause(1)

        // The same name again gets a number, and goes back under its own name.
        let twin = items[1].name
        try? Data("two".utf8).write(to: top.appendingPathComponent(twin))
        await pause(1.5)
        _ = await node("Documents")
        if let second = documents.children?.first(where: { $0.name == twin }) { _ = await Deleted.add([second]) }
        guard let bin = await node("Deleted") else { return check("finds Deleted", false) }
        check("keeps both when the name is taken", bin.children?.count == 3 && !onPhone("Documents/\(twin)"))
        browser.go(to: bin)
        await pause(0.8)
        await photograph("11-deleted")
        if let second = bin.children?.first(where: { $0.name.contains(" 2") }) {
            browser.fileView?.select([second.key])
            browser.putBack(nil)
            await wait("puts it back under its own name") {
                (try? String(contentsOf: top.appendingPathComponent(twin), encoding: .utf8)) == "two"
            }
        } else {
            check("numbers the second one", false)
        }
        await pause(1)
        await press(backspace, [.command, .shift])
        await wait("⇧⌘⌫ empties Deleted") {
            (try? FileManager.default.contentsOfDirectory(atPath: self.phone.appendingPathComponent("Deleted").path))?.isEmpty == true
        }
        check("emptying leaves other files alone", onPhone("Documents/\(twin)") && onPhone("Documents/\(items[2].name)"))
    }

    private func copying() async {
        let mac = FileManager.default.temporaryDirectory.appendingPathComponent("phonder-selftest-\(UUID().uuidString)")
        let files = FileManager.default
        try? files.createDirectory(at: mac.appendingPathComponent("Send me/inner"), withIntermediateDirectories: true)
        try? Data("hello".utf8).write(to: mac.appendingPathComponent("Send me/inner/hello.txt"))
        defer { try? files.removeItem(at: mac) }
        guard let documents = await node("Documents"), let camera = await node("DCIM/Camera") else { return }

        await FileActions.add([mac.appendingPathComponent("Send me")], to: documents)
        check("copies a folder to the phone", onPhone("Documents/Send me/inner/hello.txt"))

        let photos = Array((camera.children ?? []).filter(\.isImage).prefix(3))
        let saved = await FileActions.save(photos, to: mac.appendingPathComponent("Saved"))
        check("saves photos to the Mac", saved.count == 3 && saved.allSatisfy {
            files.contentsEqual(atPath: $0.path, andPath: phone.appendingPathComponent("DCIM/Camera/\($0.lastPathComponent)").path)
        })
        ClashPrompt.automatic = .keepBoth
        let again = await FileActions.save(Array(photos.prefix(1)), to: mac.appendingPathComponent("Saved"))
        check("keeps both when a name is taken", again.first?.lastPathComponent.contains(" 2.") == true)

        // What Finder does when items are dropped on it.
        let dropped = mac.appendingPathComponent("Dropped")
        try? files.createDirectory(at: dropped, withIntermediateDirectories: true)
        var delivered = 0
        for photo in photos {
            let provider = PhoneItemProvider.make(photo)
            let name = PromiseKeeper.shared.filePromiseProvider(provider, fileNameForType: provider.fileType)
            PromiseKeeper.shared.filePromiseProvider(provider, writePromiseTo: dropped.appendingPathComponent(name)) {
                if $0 == nil { delivered += 1 }
            }
        }
        await wait("delivers items dragged to Finder") { delivered == photos.count }

        // Copy and paste between folders, through the real pasteboard.
        browser.setMode(.icons)
        browser.go(to: camera)
        await pause(0.6)
        browser.fileView?.select([photos[0].key])
        browser.copy(nil)
        browser.go(to: documents)
        await pause(0.6)
        browser.paste(nil)
        await wait("pastes a copy") { self.onPhone("Documents/\(photos[0].name)") }
        await wait("selects what was pasted") { self.browser.selected.first?.name == photos[0].name }
        browser.duplicateItems(nil)
        let twin = (photos[0].name as NSString).deletingPathExtension + " copy.jpg"
        await wait("duplicates") { self.onPhone("Documents/\(twin)") }
        check("leaves the original alone", onPhone("DCIM/Camera/\(photos[0].name)"))

        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([mac.appendingPathComponent("Send me/inner/hello.txt") as NSURL])
        browser.paste(nil)
        await wait("pastes files copied in Finder") { self.onPhone("Documents/hello.txt") }

        await quickLook(camera, photos)
    }

    /// Quick Look freezes the app for this long when it can't get at a file. The build machine is slow
    /// and uneven, so anything below it passes.
    private static let freeze = 0.5

    /// The name of the file the Quick Look panel is showing.
    private var previewed: String? {
        guard QuickLook.shared.isOpen else { return nil }
        guard let item = QLPreviewPanel.shared().currentPreviewItem as? PreviewItem, item.isComplete else { return nil }
        return item.previewItemURL.lastPathComponent
    }

    /// Types a key into the file list, the way the keyboard does. Returns how long the app was busy.
    @discardableResult
    private func type(_ keyCode: UInt16) async -> TimeInterval {
        guard let raw = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
              let event = NSEvent(cgEvent: raw) else {
            check("types key \(keyCode)", false)
            return 0
        }
        // From the run loop, because real keys don't arrive inside a task either.
        return await withCheckedContinuation { done in
            RunLoop.main.perform(inModes: [.common]) {
                MainActor.assumeIsolated {
                    let start = Date()
                    self.browser.focusTarget?.keyDown(with: event)
                    done.resume(returning: Date().timeIntervalSince(start))
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    private func quickLook(_ camera: Node, _ photos: [Node]) async {
        browser.go(to: camera)
        await pause(0.6)
        for mode in [ViewMode.list, .columns, .gallery, .icons] {
            browser.setMode(mode)
            await pause(0.4)
            browser.fileView?.select([photos[1].key])
            browser.focusFiles()
            // The first look at a file, with nothing copied yet, must not wait for the phone.
            await pause(0.4)
            try? FileManager.default.removeItem(at: LocalCopies.shared.location(of: photos[1]).deletingLastPathComponent())
            let start = Date()
            _ = Thumbnails.shared.standIn(for: photos[1])
            let drawing = Date().timeIntervalSince(start)
            let took = await type(49)
            let item = QLPreviewPanel.shared().currentPreviewItem as? PreviewItem
            check("the preview opens at once as \(mode) (\(Int(took * 1000)) ms, of which \(Int(drawing * 1000)) for the picture)",
                  QuickLook.shared.isOpen && took < Self.freeze)
            check("it starts with the small picture", item?.previewItemURL != nil)
            await wait("space previews the photo as \(mode)") { self.previewed == photos[1].name }
            if mode == .icons {
                await photograph("10-quicklook", QLPreviewPanel.shared())
                browser.fileView?.select([photos[2].key])
                browser.selectionChanged()
                await wait("the preview follows the selection") { self.previewed == photos[2].name }
                let next = browser.shownItems.firstIndex { $0.key == photos[2].key }.map { $0 + 1 }
                if let next, browser.shownItems.indices.contains(next) {
                    await wait("gets the next file ready") { LocalCopies.shared.existing(self.browser.shownItems[next]) != nil }
                }
            }
            await type(49)
            await wait("space closes the preview as \(mode)") { !QuickLook.shared.isOpen }
        }
        if let video = camera.children?.first(where: { $0.name.hasSuffix(".mp4") }) {
            browser.fileView?.select([video.key])
            await type(49)
            await wait("space previews a video") { self.previewed == video.name }
            await type(49)
            await wait("space closes the video") { !QuickLook.shared.isOpen }
        }
        // Files without a picture must open at once too.
        if let documents = await node("Documents"),
           let file = documents.children?.first(where: { !$0.isFolder && !$0.isImage && !$0.isVideo }) {
            browser.go(to: documents)
            await pause(0.6)
            browser.fileView?.select([file.key])
            await pause(0.5)
            try? FileManager.default.removeItem(at: LocalCopies.shared.location(of: file).deletingLastPathComponent())
            let took = await type(49)
            check("a document opens at once (\(Int(took * 1000)) ms)", QuickLook.shared.isOpen && took < Self.freeze)
            await wait("space previews a document") { self.previewed == file.name }
            await type(49)
            await wait("space closes the document") { !QuickLook.shared.isOpen }
            browser.go(to: camera)
            await pause(0.6)
        }
        try? FileManager.default.removeItem(at: LocalCopies.shared.location(of: photos[0]).deletingLastPathComponent())
        browser.fileView?.select([photos[0].key])
        await wait("gets a selected photo ready") { LocalCopies.shared.existing(photos[0]) != nil }
    }

    /// AppKit looks at the physical key as well as the character.
    private static let keyCodes: [String: UInt16] = [
        "a": 0, "h": 4, "z": 6, "c": 8, "v": 9, "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "]": 30, "o": 31, "[": 33, "p": 35,
        "l": 37, String(UnicodeScalar(NSBackspaceCharacter)!): 51, String(UnicodeScalar(NSDownArrowFunctionKey)!): 125, String(UnicodeScalar(NSUpArrowFunctionKey)!): 126,
    ]

    /// Presses a shortcut through the menu bar.
    private func press(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command, wait: Double = 0.7) async {
        // Built from the physical key, so that macOS fills in the characters as it does for real typing.
        let raw = Self.keyCodes[key].flatMap { CGEvent(keyboardEventSource: nil, virtualKey: $0, keyDown: true) }
        raw?.flags = CGEventFlags(rawValue: UInt64(modifiers.rawValue))
        let event = raw.flatMap(NSEvent.init(cgEvent:))
        let used = event.map { NSApp.mainMenu?.performKeyEquivalent(with: $0) ?? false } ?? false
        if !used { check("\(event.map(\.description) ?? key) is used", false) }
        await pause(wait)
    }

    private func shortcuts() async {
        browser.window?.makeKeyAndOrderFront(nil)
        guard let camera = await node("DCIM/Camera"), let documents = await node("Documents") else { return }
        let up = String(UnicodeScalar(NSUpArrowFunctionKey)!), down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        browser.go(to: camera)
        await pause(0.5)
        for (key, mode) in [("2", ViewMode.list), ("3", .columns), ("4", .gallery), ("1", .icons)] {
            await press(key)
            check("⌘\(key) changes the view", browser.mode == mode)
        }
        await press(up)
        check("⌘↑ opens the enclosing folder", browser.folder?.name == "DCIM")
        check("⌘↑ selects the folder it came from", browser.selected.first?.name == "Camera")
        await press(down)
        check("⌘↓ opens the selection", browser.folder?.key == camera.key)
        await press("[")
        check("⌘[ goes back", browser.folder?.name == "DCIM")
        await press("]")
        check("⌘] goes forward", browser.folder?.key == camera.key)
        await press("o", [.command, .shift])
        check("⇧⌘O opens Documents", browser.folder?.key == documents.key)
        await press("l", [.command, .option])
        check("⌥⌘L opens Downloads", browser.folder?.name == "Download")
        await press("h", [.command, .shift])
        check("⇧⌘H opens the storage", browser.folder?.isRoot == true)
        if let phone = PhoneStore.shared.phones.first {
            await browser.go(toPath: "/sdcard/Documents/College", on: phone, default: phone.roots[0])
            check("goes to a typed path", browser.folder?.name == "College")
        }
        await press("p", [.command, .shift])
        check("⇧⌘P shows the preview", Preference.flag(Preference.showPreview))
        browser.go(to: camera)
        await pause(0.6)
        browser.fileView?.select(Set(camera.children!.prefix(1).map(\.key)))
        await photograph("9-preview")
        await press("p", [.command, .shift])
        await press("a")
        check("⌘A selects everything", browser.selected.count == camera.children?.count)
        await press("a", [.command, .option])
        check("⌥⌘A selects nothing", browser.selected.isEmpty)

        // Move with ⌘C and ⌥⌘V, then take it back with ⌘Z.
        guard let file = camera.children?.first(where: { $0.name == "Night sky.jpg" }) else { return }
        browser.fileView?.select([file.key])
        await press("c")
        browser.go(to: documents)
        await pause(0.6)
        await press("v", [.command, .option])
        await wait("⌥⌘V moves") { self.onPhone("Documents/Night sky.jpg") && !self.onPhone("DCIM/Camera/Night sky.jpg") }
        await pause(1)
        await press("z")
        await wait("⌘Z undoes a move") { self.onPhone("DCIM/Camera/Night sky.jpg") && !self.onPhone("Documents/Night sky.jpg") }
        await pause(1)
        if let notes = await node("Documents")?.children?.first(where: { $0.name == "Notes.txt" }) {
            browser.rename(notes, to: "Renamed.txt")
            await wait("renames a file") { self.onPhone("Documents/Renamed.txt") }
            await pause(1)
            await press("z")
            await wait("⌘Z undoes a rename") { self.onPhone("Documents/Notes.txt") }
        }

        // Two commands must not share a shortcut.
        var seen: Set<String> = []
        func visit(_ menu: NSMenu) {
            for item in menu.items {
                if let sub = item.submenu, sub !== NSApp.servicesMenu, sub !== NSApp.windowsMenu { visit(sub) }
                // macOS adds a few items of its own to the Edit menu.
                let isOurs = !["orderFrontCharacterPalette:", "startDictation:"].contains(item.action?.description ?? "")
                guard isOurs, !item.keyEquivalent.isEmpty else { continue }
                let id = "\(item.keyEquivalentModifierMask.rawValue)-\(item.keyEquivalent)"
                if !seen.insert(id).inserted { check("“\(item.title)” has its own shortcut", false) }
            }
        }
        NSApp.mainMenu.map(visit)
    }

    private func searching() async {
        guard let root = PhoneStore.shared.phones.first?.roots.first else { return }
        browser.go(to: root)
        let field = NSSearchField()
        field.stringValue = "beach"
        browser.searchChanged(field)
        await wait("searches the phone") {
            self.browser.fileView?.select([])
            return self.browser.isSearching && self.browser.shownCount > 0
        }
        await photograph("8-search")
        field.stringValue = ""
        browser.searchChanged(field)
        check("leaves the search", !browser.isSearching && browser.folder?.key == root.key)
    }

    private func history() async {
        guard let camera = await node("DCIM/Camera"), let documents = await node("Documents") else { return }
        browser.go(to: camera)
        browser.go(to: documents)
        browser.goBack(nil)
        check("goes back", browser.folder?.key == camera.key)
        browser.goForward(nil)
        check("goes forward", browser.folder?.key == documents.key)
        browser.showEnclosing(nil)
        check("goes to the enclosing folder", browser.folder?.isRoot == true)

        // A photo taken while the folder is open.
        browser.go(to: documents)
        await pause(1)
        try? Data("new".utf8).write(to: phone.appendingPathComponent("Documents/arrived.txt"))
        await wait("notices new files on the phone") { documents.children?.contains { $0.name == "arrived.txt" } == true }

        if let phone = PhoneStore.shared.phones.first {
            PhoneStore.shared.eject(phone)
            await wait("ejects") { PhoneStore.shared.phones.isEmpty }
            check("returns to the welcome screen", browser.folder == nil)
            await photograph("0-welcome")
        }
    }

    private func finish() {
        report.append(failures == 0 ? "PASSED" : "FAILED \(failures)")
        try? report.joined(separator: "\n").write(
            to: output.appendingPathComponent("report.txt"), atomically: true, encoding: .utf8)
        exit(failures == 0 ? 0 : 1)
    }
}
