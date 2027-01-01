import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The files of the chats on this device, by their ID: a small copy of a picture, which the chat shows, and the whole file,
/// to open it. The same file is here once, however many messages have it. One from another device is here once it was opened
/// (`ChatFileFetcher`).
enum ChatPictures {
    /// Of the small copies.
    static var folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("chat-pictures")
    /// Each whole file has a folder of its digest, and there every name it was sent with.
    private static var originals: URL { folder.deletingLastPathComponent().appendingPathComponent("chat-originals") }
    /// Which of them an ID is.
    private static var records: URL { folder.deletingLastPathComponent().appendingPathComponent("chat-records") }
    /// Files that are still on their way from a host.
    static var parts: URL { folder.deletingLastPathComponent().appendingPathComponent("chat-parts") }
    private struct Record: Codable { let digest, name: String }
    /// One file may come in the background while another goes.
    private static let lock = NSLock()

    /// Makes them; not for the main thread.
    static func keep(_ file: ChatFileDraft) {
        keepOriginal(file.id, file.name, file.digest, from: file.url)
        if file.isPicture { keepSmall(file.id, of: file.url) }
    }

    /// The whole file of a message from `source`, or as it is here under another ID. False when this device doesn't have it.
    static func keep(_ file: AgentChatFile, from source: URL? = nil) -> Bool {
        if original(file.file_id) != nil { return true }
        guard let digest = file.digest, let source = source ?? content(digest) else { return false }
        keepOriginal(file.file_id, file.name, digest, from: source)
        return original(file.file_id) != nil
    }

    /// Not for the main thread. A file that isn't a picture this device can read makes none.
    static func keepSmall(_ fileID: String, of picture: URL) {
        guard let source = CGImageSourceCreateWithURL(picture as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 760] as CFDictionary),
              (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return }
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        guard let target = CGImageDestinationCreateWithURL(path(fileID) as CFURL,
            (opaque ? UTType.jpeg : .png).identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(target, image, nil)
        CGImageDestinationFinalize(target)
    }

    private static func keepOriginal(_ fileID: String, _ name: String, _ digest: String, from source: URL) {
        // A name is never a path.
        let name = (name as NSString).lastPathComponent
        let record = Record(digest: digest, name: ["", "/", ".", ".."].contains(name) ? "File" : name)
        let copy = path(record), place = copy.deletingLastPathComponent(), manager = FileManager.default
        lock.withLock {
            do {
                let known = content(digest)
                if known == nil {
                    try? manager.removeItem(at: place)
                    try manager.createDirectory(at: place, withIntermediateDirectories: true)
                }
                if !manager.fileExists(atPath: copy.path) {
                    // APFS clones it, so neither it nor another name for it takes more room.
                    try manager.copyItem(at: known ?? source, to: copy)
                    // It stays as it was sent, whatever app opens it. A file locked in the Finder couldn't be removed.
                    try manager.setAttributes([.immutable: false, .posixPermissions: 0o444], ofItemAtPath: copy.path)
                }
                // Its 7 days start again.
                try manager.setAttributes([.modificationDate: Date()], ofItemAtPath: place.path)
                try manager.createDirectory(at: records, withIntermediateDirectories: true)
                try JSONEncoder().encode(record).write(to: records.appendingPathComponent(fileID))
            } catch { if content(digest) == nil { try? manager.removeItem(at: place) } }
        }
    }

    private static func path(_ record: Record) -> URL {
        originals.appendingPathComponent(record.digest).appendingPathComponent(record.name)
    }

    private static func record(_ fileID: String) -> Record? {
        (try? Data(contentsOf: records.appendingPathComponent(fileID))).flatMap { try? JSONDecoder().decode(Record.self, from: $0) }
    }

    private static func named(_ digest: String) -> [Record] {
        ((try? FileManager.default.contentsOfDirectory(atPath: records.path)) ?? []).compactMap(record).filter { $0.digest == digest }
    }

    /// The file with this digest, whatever its name, if this device has it.
    static func content(_ digest: String) -> URL? {
        named(digest).map(path).first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// The small copy.
    static func url(_ fileID: String) -> URL? {
        let url = path(fileID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The whole file, under its own name.
    static func original(_ fileID: String) -> URL? {
        record(fileID).map(path).flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    static func rename(_ old: String, to new: String) {
        lock.withLock {
            for folder in [folder, records] {
                try? FileManager.default.moveItem(at: folder.appendingPathComponent(old), to: folder.appendingPathComponent(new))
            }
        }
    }

    /// The whole file stays as long as another ID has it.
    static func remove(_ fileID: String) {
        try? FileManager.default.removeItem(at: path(fileID))
        lock.withLock {
            guard let digest = record(fileID)?.digest else { return }
            try? FileManager.default.removeItem(at: records.appendingPathComponent(fileID))
            if named(digest).isEmpty { try? FileManager.default.removeItem(at: originals.appendingPathComponent(digest)) }
        }
    }

    /// Another account is on this device, or none.
    static func removeOriginals() {
        lock.withLock { for folder in [records, originals] { try? FileManager.default.removeItem(at: folder) } }
    }

    /// Hosts let the files go after 7 days, and so does this device. For the start of the app, when no part goes on.
    static func removeOld(now: Date = Date()) {
        lock.withLock {
            try? FileManager.default.removeItem(at: parts)
            for folder in [folder, records, originals] {
                for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                    guard let made = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                          now.timeIntervalSince(made) > 7 * 86_400 else { continue }
                    try? FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    private static func path(_ fileID: String) -> URL { folder.appendingPathComponent(fileID) }
}
