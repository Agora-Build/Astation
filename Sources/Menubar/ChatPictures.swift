import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Small copies of the pictures sent from this device, by their file's ID. The host doesn't give a picture back, so
/// another device shows its name only.
enum ChatPictures {
    static var folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("chat-pictures")

    /// Makes one; not for the main thread. A file that isn't a picture this device can read makes none.
    static func keep(_ file: ChatFileDraft) {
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

    static func url(_ fileID: String) -> URL? {
        let url = path(fileID)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    static func rename(_ old: String, to new: String) { try? FileManager.default.moveItem(at: path(old), to: path(new)) }

    /// Hosts let the files go after 7 days, and so does this device.
    static func removeOld(now: Date = Date()) {
        for url in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            guard let made = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  now.timeIntervalSince(made) > 7 * 86_400 else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func path(_ fileID: String) -> URL { folder.appendingPathComponent(fileID) }
}
