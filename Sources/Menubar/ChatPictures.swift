import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Copies of the files sent from this device, by their ID: a small one of a picture, which the chat shows, and the whole
/// file, to open it. The host doesn't give a file back, so another device shows its name only.
enum ChatPictures {
    /// Of the small copies.
    static var folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("chat-pictures")
    /// Each whole file has a folder of its ID, and there its own name.
    private static var originals: URL { folder.deletingLastPathComponent().appendingPathComponent("chat-originals") }

    /// Makes them; not for the main thread. A file that isn't a picture this device can read makes no small one.
    static func keep(_ file: ChatFileDraft) {
        keepOriginal(file)
        guard file.isPicture, let source = CGImageSourceCreateWithURL(file.url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 760] as CFDictionary),
              (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)) != nil else { return }
        let opaque = [.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo)
        guard let target = CGImageDestinationCreateWithURL(path(file.id) as CFURL,
            (opaque ? UTType.jpeg : .png).identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(target, image, nil)
        CGImageDestinationFinalize(target)
    }

    private static func keepOriginal(_ file: ChatFileDraft) {
        let place = originals.appendingPathComponent(file.id)
        // A name is never a path.
        let name = (file.name as NSString).lastPathComponent
        let copy = place.appendingPathComponent(["", "/", ".", ".."].contains(name) ? "File" : name)
        do {
            try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
            // APFS clones it, so it takes no more room.
            try FileManager.default.copyItem(at: file.url, to: copy)
            // It stays as it was sent, whatever app opens it. A file locked in the Finder couldn't be removed.
            try FileManager.default.setAttributes([.immutable: false, .posixPermissions: 0o444], ofItemAtPath: copy.path)
        } catch { try? FileManager.default.removeItem(at: place) }
    }

    /// The small copy.
    static func url(_ fileID: String) -> URL? {
        let url = path(fileID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// The whole file.
    static func original(_ fileID: String) -> URL? {
        let place = originals.appendingPathComponent(fileID)
        // The Finder may leave its own file there.
        return (try? FileManager.default.contentsOfDirectory(at: place, includingPropertiesForKeys: nil))?
            .first { $0.lastPathComponent != ".DS_Store" }
    }

    static func rename(_ old: String, to new: String) {
        for folder in [folder, originals] {
            try? FileManager.default.moveItem(at: folder.appendingPathComponent(old), to: folder.appendingPathComponent(new))
        }
    }

    static func remove(_ fileID: String) {
        for folder in [folder, originals] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(fileID)) }
    }

    /// Another account is on this device, or none.
    static func removeOriginals() { try? FileManager.default.removeItem(at: originals) }

    /// Hosts let the files go after 7 days, and so does this device.
    static func removeOld(now: Date = Date()) {
        for folder in [folder, originals] {
            for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
                guard let made = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      now.timeIntervalSince(made) > 7 * 86_400 else { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func path(_ fileID: String) -> URL { folder.appendingPathComponent(fileID) }
}
