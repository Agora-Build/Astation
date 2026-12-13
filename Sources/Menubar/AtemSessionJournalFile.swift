import Darwin
import Foundation

extension AtemSessionJournal {
    static func persistent(at file: URL? = nil) -> AtemSessionJournal {
        let url = file ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Astation", isDirectory: true).appendingPathComponent("remote-session-receipts.json")
        let directory = url.deletingLastPathComponent()
        return AtemSessionJournal(load: {
            guard FileManager.default.fileExists(atPath: url.path) else { return Snapshot() }
            let data = try Data(contentsOf: url)
            guard data.count <= 4_194_304 else { throw AtemSessionJSON.Invalid.limit }
            _ = try AtemSessionJSON.parse(data, limit: 4_194_304)
            return try JSONDecoder().decode(Snapshot.self, from: data)
        }, save: { state in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(state)
            guard data.count <= 4_194_304 else { throw AtemSessionJSON.Invalid.limit }
            // RecoveryKit.save uses a restricted temporary file, fsync, and rename.
            try RecoveryKit.save(String(decoding: data, as: UTF8.self), to: url)
            let descriptor = Darwin.open(directory.path, O_RDONLY)
            guard descriptor >= 0 else { throw POSIXError(.EIO) }
            defer { Darwin.close(descriptor) }
            guard fsync(descriptor) == 0 else { throw POSIXError(.EIO) }
        })
    }
}
