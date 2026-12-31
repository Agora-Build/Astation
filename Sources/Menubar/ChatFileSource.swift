import AppKit
import ImageIO
import UniformTypeIdentifiers

/// A file somebody picked, dropped or pasted. Another app may still have to write it, or iCloud to bring it.
struct ChatFileSource {
    struct File {
        let url: URL
        var name: String?
        /// This app's own copy, in `folder`.
        var isCopy = false
    }

    /// Holds this app's own copies until their messages are sent.
    static var folder = FileManager.default.temporaryDirectory.appendingPathComponent("astation-chat-files")

    let file: () async throws -> File

    /// Reads the file, so not for the main thread.
    func draft() async throws -> ChatFileDraft {
        let found = try await file(), sent = Self.jpeg(of: found) ?? found
        do {
            let draft = try ChatFileDraft(sent.url, name: sent.name, isCopy: sent.isCopy)
            ChatPictures.keep(draft)
            return draft
        } catch {
            if sent.isCopy { try? FileManager.default.removeItem(at: sent.url) }
            throw error
        }
    }

    /// The file isn't wanted after all.
    func discard() async {
        if let found = try? await file(), found.isCopy { try? FileManager.default.removeItem(at: found.url) }
    }

    /// The copies an earlier run left.
    static func removeLeftovers() {
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func place() throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder.appendingPathComponent(UUID().uuidString)
    }

    /// Most agents can't read Apple's HEIC.
    private static func jpeg(of file: File) -> File? {
        guard let source = CGImageSourceCreateWithURL(file.url as CFURL, nil),
              let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }), type.conforms(to: .heic) || type.conforms(to: .heif),
              let url = try? place(), let target = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImageFromSource(target, source, CGImageSourceGetPrimaryImageIndex(source),
            [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(target) else { return nil }
        if file.isCopy { try? FileManager.default.removeItem(at: file.url) }
        let name = file.name ?? file.url.lastPathComponent
        let isNamedJPEG = UTType(filenameExtension: (name as NSString).pathExtension) == .jpeg
        return File(url: url, name: isNamedJPEG ? name : (name as NSString).deletingPathExtension + ".jpg", isCopy: true)
    }
}

extension ChatFileSource {
    init(_ url: URL) { self.init { File(url: url) } }

    init(text: String, name: String) {
        self.init {
            guard let copy = try? Self.place(), (try? Data(text.utf8).write(to: copy)) != nil else { throw ChatFileDraft.Refusal.unreadable(name) }
            return File(url: copy, name: name, isCopy: true)
        }
    }

    /// A photo from the system's chooser.
    init(photo provider: NSItemProvider) {
        self.init {
            let unreadable = ChatFileDraft.Refusal.unreadable(provider.suggestedName ?? "The photo")
            guard let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) else { throw unreadable }
            return try await withCheckedThrowingContinuation { done in
                _ = provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                    // The file is gone when this returns.
                    guard let url, let copy = try? Self.place(), (try? FileManager.default.copyItem(at: url, to: copy)) != nil else {
                        done.resume(throwing: unreadable)
                        return
                    }
                    done.resume(returning: File(url: copy, name: url.lastPathComponent, isCopy: true))
                }
            }
        }
    }

    /// The files of one drag that the app they come from writes now, as Photos and browsers do.
    static func promised(_ receivers: [NSFilePromiseReceiver]) -> [ChatFileSource] {
        // macOS wants the same folder for all of them.
        let folder = try? place()
        if let folder { try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // Older apps promise several files at once.
        let counts = receivers.map { max($0.fileTypes.count, 1) }
        var left = counts.reduce(0, +)
        return zip(receivers, counts).flatMap { promise, count in
            let (files, arrived) = AsyncStream<File?>.makeStream()
            if let folder {
                promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: promises) { url, error in
                    let copy = try? place()
                    let moved = error == nil && copy.map { (try? FileManager.default.moveItem(at: url, to: $0)) != nil } == true
                    let file = moved ? copy.map { File(url: $0, name: url.lastPathComponent, isCopy: true) } : nil
                    // Too late: nobody waits for it now.
                    if case .terminated = arrived.yield(file), let copy { try? FileManager.default.removeItem(at: copy) }
                    left -= 1
                    if left == 0 { try? FileManager.default.removeItem(at: folder) }
                }
                // Send waits for them, so not forever.
                DispatchQueue.global().asyncAfter(deadline: .now() + patience) { arrived.finish() }
            } else { arrived.finish() }
            return (0..<count).map { index in
                ChatFileSource {
                    for await file in files { if let file { return file } else { break } }
                    throw ChatFileDraft.Refusal.unreadable(promise.fileNames.dropFirst(index).first ?? "The file")
                }
            }
        }
    }

    static var patience: TimeInterval = 120

    /// One at a time, so they are counted safely.
    private static let promises: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
}

// MARK: - Drag and paste

extension ChatFileSource {
    private static let pictures: [UTType] = [.png, .jpeg, .gif, .webP, .heic, .tiff]
    private static let filesOnly: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]

    static let draggedTypes = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
        + [.fileURL] + pictures.map { NSPasteboard.PasteboardType($0.identifier) }

    /// A drag with both comes with the picture itself as the promise, and maybe a small one as the file.
    private static func classes(dragged: Bool) -> [AnyClass] { (dragged ? [NSFilePromiseReceiver.self] : []) + [NSURL.self] }

    /// The picture on it, unless there is text too, as from a web page or Excel: then it is the text one wants.
    /// A picture copied in a browser has its own address as text.
    private static func picture(on board: NSPasteboard) -> UTType? {
        if let text = board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            guard !text.contains(where: \.isWhitespace), ["http", "https", "data", "blob"].contains(URL(string: text)?.scheme?.lowercased())
            else { return nil }
        }
        return board.availableType(from: pictures.map { NSPasteboard.PasteboardType($0.identifier) }).flatMap { UTType($0.rawValue) }
    }

    static func isOn(_ board: NSPasteboard, dragged: Bool = false) -> Bool {
        board.canReadObject(forClasses: classes(dragged: dragged), options: filesOnly) || picture(on: board) != nil
    }

    static func read(_ board: NSPasteboard, dragged: Bool = false) -> [ChatFileSource] {
        let found = board.readObjects(forClasses: classes(dragged: dragged), options: filesOnly) ?? []
        guard found.isEmpty else {
            // One more than a message can have, so its owner reads that there were too many.
            let promises = found.compactMap { $0 as? NSFilePromiseReceiver }.prefix(ChatFileDraft.maximumFiles + 1)
            return found.compactMap { ($0 as? URL).map { ChatFileSource($0) } } + promised(Array(promises))
        }
        guard let type = picture(on: board), let data = board.data(forType: .init(type.identifier)) else { return [] }
        return [ChatFileSource(picture: data, type)]
    }

    private init(picture data: Data, _ type: UTType, at date: Date = Date()) {
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "yyyy-MM-dd 'at' h.mm.ss a"
        let ending = type == .tiff ? "png" : type.preferredFilenameExtension ?? "png"
        self.init(name: "Screenshot " + time.string(from: date) + "." + ending) {
            type == .tiff ? NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) : data
        }
    }

    /// A picture that isn't a file yet.
    init(name: String, picture: @escaping () -> Data?) {
        self.init {
            guard let picture = picture(), let url = try? Self.place(), (try? picture.write(to: url)) != nil else {
                throw ChatFileDraft.Refusal.unreadable("The picture")
            }
            return File(url: url, name: name, isCopy: true)
        }
    }
}
