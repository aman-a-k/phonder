import AVFoundation
import AppKit
import ImageIO
import QuickLookThumbnailing
import UniformTypeIdentifiers

/// Pictures of photos and videos, read from the phone a little at a time.
@MainActor
final class Thumbnails {
    static let shared = Thumbnails()

    private struct Request {
        let node: Node
        let deliver: (NSImage?) -> Void
    }

    private let memory = NSCache<NSString, NSImage>()
    private var failed: Set<String> = []
    private var queue: [(key: String, node: Node)] = []
    private var listeners: [String: [UUID: (NSImage?) -> Void]] = [:]
    private var isBusy = false
    private let folder: URL

    /// Photos larger than this are read only if they carry no small preview.
    private static let wholeFileLimit: Int64 = 25_000_000
    /// Larger documents keep their icon, since the whole file has to be read to draw the first page.
    private static let documentLimit: Int64 = 25_000_000
    private static let headLength = 192 * 1024
    nonisolated private static let pixels = 512

    private init() {
        memory.countLimit = 3000
        folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.phonder.app/Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func clearSaved() {
        for item in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: item)
        }
    }

    static func key(_ node: Node) -> String {
        let stamp = Int(node.modified?.timeIntervalSince1970 ?? 0)
        let safePhone = node.key.phone.filter { $0.isLetter || $0.isNumber || $0 == "-" }
        return "\(safePhone)-\(node.key.storage)-\(node.key.handle)-\(node.size)-\(stamp)"
    }

    func cached(_ node: Node) -> NSImage? {
        guard node.hasPicture else { return nil }
        return memory.object(forKey: Self.key(node) as NSString)
    }

    /// A picture file to look at until the real one arrives. It is as large as the real one would be
    /// on screen, so that the Quick Look panel doesn't change size when they swap.
    func standIn(for node: Node) -> URL? {
        guard let small = cached(node)?.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return iconFile(for: node) }
        let real = max(node.pixels.width, node.pixels.height)
        let longest = min(2400, real > 0 ? real : 2400)
        let scale = max(1, longest / CGFloat(max(small.width, small.height)))
        let (width, height) = (Int(CGFloat(small.width) * scale), Int(CGFloat(small.height) * scale))
        guard let canvas = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        canvas.interpolationQuality = .medium
        canvas.draw(small, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let large = canvas.makeImage() else { return nil }
        let file = folder.appendingPathComponent("stand-in-\(Self.key(node)).jpg")
        try? FileManager.default.removeItem(at: file)
        Self.write(large, to: file)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// The file's icon, for files without a picture. With nothing at all to show, Quick Look would
    /// freeze the app for half a second before it opened.
    @discardableResult
    func iconFile(for node: Node) -> URL? {
        var area = NSRect(x: 0, y: 0, width: 256, height: 256)
        guard let icon = node.icon.cgImage(forProposedRect: &area, context: nil, hints: nil) else { return nil }
        let name = node.type.identifier.filter { $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" }
        let file = folder.appendingPathComponent("icon-\(name).png")
        if FileManager.default.fileExists(atPath: file.path) { return file }
        guard let out = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, icon, nil)
        return CGImageDestinationFinalize(out) ? file : nil
    }

    /// Asks for a picture. Call the returned closure when it is no longer needed, for example
    /// because its row has scrolled away.
    func request(_ node: Node, then deliver: @escaping (NSImage?) -> Void) -> () -> Void {
        guard node.hasPicture else { return {} }
        let key = Self.key(node)
        if let image = memory.object(forKey: key as NSString) {
            deliver(image)
            return {}
        }
        guard !failed.contains(key) else { return {} }
        let ticket = UUID()
        listeners[key, default: [:]][ticket] = deliver
        // What was asked for last is what is on screen now, so it goes first.
        queue.removeAll { $0.key == key }
        queue.append((key, node))
        next()
        return { [weak self] in self?.listeners[key]?[ticket] = nil }
    }

    private func next() {
        guard !isBusy else { return }
        while !queue.isEmpty {
            // Photos and videos first. A document has to be read completely and can take longer.
            let (key, node) = queue.remove(at: queue.lastIndex { $0.node.isImage || $0.node.isVideo } ?? queue.count - 1)
            guard listeners[key]?.isEmpty == false else {
                listeners[key] = nil
                continue
            }
            isBusy = true
            Task {
                let image = await self.make(node, key)
                if let image { self.memory.setObject(image, forKey: key as NSString) } else { self.failed.insert(key) }
                let waiting = self.listeners.removeValue(forKey: key) ?? [:]
                waiting.values.forEach { $0(image) }
                self.isBusy = false
                self.next()
            }
            return
        }
    }

    private func make(_ node: Node, _ key: String) async -> NSImage? {
        let file = folder.appendingPathComponent(key + ".jpg")
        if let saved = NSImage(contentsOf: file) { return saved }
        let picture: CGImage?
        if node.isVideo {
            picture = await frame(of: node)
        } else if node.isImage {
            picture = await photo(node)
        } else if node.isAudio {
            picture = await cover(of: node)
        } else {
            picture = await document(node)
        }
        guard let picture else { return nil }
        Task.detached(priority: .utility) { Self.write(picture, to: file) }
        return NSImage(cgImage: picture, size: .zero)
    }

    private func photo(_ node: Node) async -> CGImage? {
        // Camera photos carry a small preview near the start, along with which way is up.
        let length = Int(min(Int64(Self.headLength), node.size))
        if let head = try? await PhoneFile.read(node, 0, length),
           let image = await Self.decode(head, onlyEmbedded: Int64(length) < node.size) { return image }
        if node.size <= Self.wholeFileLimit, let whole = await PhoneFile.readAll(node) {
            return await Self.decode(whole, onlyEmbedded: false)
        }
        let answer = try? await Engine.shared.call(
            "thumbnail", node.reference.merging(["phone": node.key.phone]) { $1 })
        guard let data = answer?.data else { return nil }
        return await Self.decode(data, onlyEmbedded: false)
    }

    nonisolated private static func decode(_ data: Data, onlyEmbedded: Bool) async -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if onlyEmbedded {
            options[kCGImageSourceCreateThumbnailFromImageIfAbsent] = false
            options[kCGImageSourceCreateThumbnailFromImageAlways] = false
        } else {
            options[kCGImageSourceCreateThumbnailFromImageAlways] = true
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Album art. Only the part of the file that holds it is read.
    private func cover(of node: Node) async -> CGImage? {
        let loader = PhoneMediaLoader(node)
        let limit = Task {
            try await Task.sleep(nanoseconds: 8_000_000_000)
            loader.asset.cancelLoading()
        }
        defer {
            limit.cancel()
            loader.stop()
        }
        guard let facts = try? await loader.asset.load(.commonMetadata),
              let art = AVMetadataItem.metadataItems(from: facts, filteredByIdentifier: .commonIdentifierArtwork).first,
              let data = try? await art.load(.dataValue) else { return nil }
        return await Self.decode(data, onlyEmbedded: false)
    }

    /// The first page of a document.
    private func document(_ node: Node) async -> CGImage? {
        guard node.size <= Self.documentLimit else { return nil }
        let copy = LocalCopies.shared.existing(node)
        if node.isPDF {
            var data = copy.flatMap { try? Data(contentsOf: $0) }
            if data == nil { data = await PhoneFile.readAll(node) }
            guard let data else { return nil }
            return await Self.firstPage(of: data, pixels: CGFloat(Self.pixels))
        }
        if let copy { return await Self.drawing(of: copy) }
        guard let data = await PhoneFile.readAll(node) else { return nil }
        let place = FileManager.default.temporaryDirectory.appendingPathComponent("phonder-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: place) }
        let file = place.appendingPathComponent(node.name.replacingOccurrences(of: "/", with: "_"))
        do {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            try data.write(to: file)
        } catch {
            return nil
        }
        return await Self.drawing(of: file)
    }

    private static func drawing(of file: URL) async -> CGImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: file, size: CGSize(width: pixels, height: pixels), scale: 1, representationTypes: .thumbnail)
        guard let page = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return nil }
        let image = page.cgImage
        return onPaper(CGSize(width: image.width, height: image.height)) { canvas, area in canvas.draw(image, in: area) }
    }

    /// Draws page 1. `nil` if the file is damaged or needs a password.
    nonisolated static func firstPage(of data: Data, pixels: CGFloat) async -> CGImage? {
        guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
              pdf.isUnlocked, let page = pdf.page(at: 1) else { return nil }
        var size = page.getBoxRect(.cropBox).size
        guard size.width > 0, size.height > 0 else { return nil }
        if page.rotationAngle % 180 != 0 { size = CGSize(width: size.height, height: size.width) }
        let scale = pixels / max(size.width, size.height)
        let large = CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
        return onPaper(large) { canvas, _ in
            canvas.saveGState()
            canvas.scaleBy(x: scale, y: scale)
            canvas.concatenate(page.getDrawingTransform(
                .cropBox, rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: true))
            canvas.drawPDFPage(page)
            canvas.restoreGState()
        }
    }

    /// White, with a thin edge so that a page stands out on a white window.
    nonisolated private static func onPaper(_ size: CGSize, draw: (CGContext, CGRect) -> Void) -> CGImage? {
        guard let canvas = CGContext(
            data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return nil }
        let area = CGRect(origin: .zero, size: size)
        canvas.setFillColor(CGColor(gray: 1, alpha: 1))
        canvas.fill(area)
        canvas.interpolationQuality = .high
        draw(canvas, area)
        let edge = max(1, max(size.width, size.height) / 256)
        canvas.setStrokeColor(CGColor(gray: 0, alpha: 0.18))
        canvas.stroke(area.insetBy(dx: edge / 2, dy: edge / 2), width: edge)
        return canvas.makeImage()
    }

    private func frame(of node: Node) async -> CGImage? {
        let loader = PhoneMediaLoader(node)
        let generator = AVAssetImageGenerator(asset: loader.asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: Self.pixels, height: Self.pixels)
        // A phone that is slow to answer must not hold up every other picture.
        let limit = Task {
            try await Task.sleep(nanoseconds: 12_000_000_000)
            generator.cancelAllCGImageGeneration()
        }
        defer {
            limit.cancel()
            loader.stop()
        }
        return try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600)).image
    }

    nonisolated private static func write(_ image: CGImage, to file: URL) {
        guard let out = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        CGImageDestinationFinalize(out)
    }
}

/// Reads parts of a file on the phone.
@MainActor
enum PhoneFile {
    static func read(_ node: Node, _ offset: Int64, _ length: Int) async throws -> Data {
        guard length > 0 else { return Data() }
        let answer = try await Engine.shared.call("read", node.reference.merging(
            ["phone": node.key.phone, "offset": offset, "length": length]) { $1 })
        return answer.data ?? Data()
    }

    static func readAll(_ node: Node) async -> Data? {
        var data = Data()
        while Int64(data.count) < node.size {
            let length = Int(min(4_000_000, node.size - Int64(data.count)))
            guard let part = try? await read(node, Int64(data.count), length), !part.isEmpty else { return nil }
            data.append(part)
        }
        return data
    }
}

/// Lets AVFoundation play or look into a video without copying it off the phone first.
@MainActor
final class PhoneMediaLoader: NSObject {
    let asset: AVURLAsset
    private let node: Node
    private let delegate: Delegate

    init(_ node: Node) {
        self.node = node
        let name = node.name.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(.init(charactersIn: "."))) ?? "video"
        asset = AVURLAsset(url: URL(string: "phonder://item/\(name)")!)
        delegate = Delegate(node)
        super.init()
        asset.resourceLoader.setDelegate(delegate, queue: .main)
    }

    func stop() { delegate.stop() }

    private final class Delegate: NSObject, AVAssetResourceLoaderDelegate {
        private let node: Node
        private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]

        init(_ node: Node) { self.node = node }

        @MainActor func stop() {
            tasks.values.forEach { $0.cancel() }
            tasks = [:]
        }

        func resourceLoader(
            _ loader: AVAssetResourceLoader,
            shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest
        ) -> Bool {
            MainActor.assumeIsolated {
                if let info = request.contentInformationRequest {
                    info.contentType = node.type.identifier
                    info.contentLength = node.size
                    info.isByteRangeAccessSupported = true
                }
                guard let wanted = request.dataRequest else {
                    request.finishLoading()
                    return true
                }
                tasks[ObjectIdentifier(request)] = Task { await self.serve(request, wanted) }
                return true
            }
        }

        func resourceLoader(_ loader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
            MainActor.assumeIsolated { tasks.removeValue(forKey: ObjectIdentifier(request))?.cancel() }
        }

        @MainActor
        private func serve(_ request: AVAssetResourceLoadingRequest, _ wanted: AVAssetResourceLoadingDataRequest) async {
            var offset = wanted.requestedOffset
            let end = wanted.requestsAllDataToEndOfResource
                ? node.size : min(node.size, offset + Int64(wanted.requestedLength))
            do {
                while offset < end {
                    try Task.checkCancellation()
                    let part = try await PhoneFile.read(node, offset, Int(min(1_048_576, end - offset)))
                    try Task.checkCancellation()
                    if part.isEmpty { break }
                    wanted.respond(with: part)
                    offset += Int64(part.count)
                }
                if !request.isCancelled { request.finishLoading() }
            } catch {
                if !request.isCancelled { request.finishLoading(with: error) }
            }
            tasks[ObjectIdentifier(request)] = nil
        }
    }
}
