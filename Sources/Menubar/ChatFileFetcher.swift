import Combine
import CryptoKit
import Foundation

/// Gets a message's file from its agent's host when this device doesn't have it, one at a time. Losing the host doesn't stop
/// it. All operations run on the main thread.
final class ChatFileFetcher: ObservableObject {
    enum Outcome: String {
        /// `ChatPictures` has it.
        case here
        case stopped
        /// The host doesn't have it any more, as it was sent.
        case notFound
        /// The host isn't connected.
        case away
        /// Twice it wasn't the file that was sent.
        case damaged
    }
    /// What the card of a file says of it: how much has come, or why it hasn't.
    struct Shown: Equatable {
        let id: String
        var percent: Int?
        var failure: Outcome?
    }
    private struct Fetch {
        let file: AgentChatFile
        let digest: String
        let target: AtemSessionTarget
        let done: (Outcome) -> Void
        /// The connection the pieces were asked for on.
        var attachment: String?
        /// Where the pieces start that the host hasn't sent yet, by the message's ID.
        var waiting: [String: UInt64] = [:]
        /// The next piece. Nil after one that has to be asked for again: first the others come.
        var next: UInt64?
        var heardAt: TimeInterval = 0
        var notBefore: TimeInterval = 0
        var isSecondTry = false
    }
    /// What has come of a file, in `ChatPictures.parts`. It stays until the app closes, and the next try goes on from there.
    private struct Part {
        var received: UInt64 = 0
        var hash = SHA256()
    }
    private static let window = 2
    private static let patience: TimeInterval = 20

    @Published private(set) var shown: Shown?
    /// A picture has its small copy now.
    var pictured: ((String) -> Void)?
    private var fetch: Fetch?
    /// By the file's digest.
    private var parts: [String: Part] = [:]
    private let now: () -> TimeInterval

    init(now: @escaping () -> TimeInterval) { self.now = now }

    func isGetting(_ id: String) -> Bool { fetch?.file.file_id == id }

    /// Takes the place of the file that is on its way. `client` is the host's connection, if there is one now.
    func get(_ file: AgentChatFile, from target: AtemSessionTarget, through client: AtemSessionClient?, done: @escaping (Outcome) -> Void) {
        stop()
        fetch = Fetch(file: file, digest: file.digest ?? "", target: target, done: done)
        if ChatPictures.keep(file) { end(.here) }
        else if file.digest == nil { end(.notFound) }
        else if file.size == 0 {
            // There is nothing to ask for, and another try wouldn't change it.
            fetch?.isSecondTry = true
            take(Data(), at: 0)
        } else if let client, client.hasRegistrySnapshot { show(); advance(client) }
        else { end(.away) }
    }

    /// What has come stays for the next try.
    func stop() {
        if fetch == nil { shown = nil } else { end(.stopped) }
    }

    /// Another account is on this device, or none.
    func clear() {
        stop()
        parts = [:]
        try? FileManager.default.removeItem(at: ChatPictures.parts)
    }

    /// Asks for the next pieces, if the file is on this host.
    func advance(_ client: AtemSessionClient) {
        guard var fetch, let context = client.context, client.hasRegistrySnapshot,
              fetch.target.atem_device_id == context.device, fetch.target.account_id == context.account else { return }
        guard fetch.target == client.target(sessionId: fetch.target.session_id, process: fetch.target.process_gen),
              client.registry[fetch.target.session_id]?.state == "running" else { end(.notFound); return }
        if fetch.attachment != client.welcome?.attachment_gen || now() - fetch.heardAt >= Self.patience {
            (fetch.attachment, fetch.waiting) = (client.welcome?.attachment_gen, [:])
        }
        if fetch.waiting.isEmpty { (fetch.next, fetch.heardAt) = (parts[fetch.digest]?.received ?? 0, now()) }
        while now() >= fetch.notBefore, fetch.waiting.count < Self.window, let offset = fetch.next, offset < fetch.file.size {
            guard let id = client.sendFile("file_get", to: fetch.target, { ($0.file_id, $0.offset) = (fetch.file.file_id, offset) }) else {
                fetch.notBefore = now() + 1
                break
            }
            fetch.waiting[id] = offset
            fetch.next = offset + UInt64(ChatFileDraft.limits.pieceBytes)
        }
        self.fetch = fetch
    }

    /// The host's answer to a `file_get`.
    func answered(_ asked: AtemSessionMessage, by reply: AtemSessionMessage, through client: AtemSessionClient) {
        guard let offset = fetch?.waiting.removeValue(forKey: asked.id), let file = fetch?.file else { return }
        fetch?.heardAt = now()
        if reply.op == "file_data" {
            let piece = reply.data.flatMap { Data(base64Encoded: $0) }
            let isDue = reply.file_id == file.file_id && reply.offset == offset
                && piece?.count == Int(min(UInt64(ChatFileDraft.limits.pieceBytes), file.size - offset))
            if isDue, let piece { take(piece, at: offset) } else { again() }
        } else if reply.code == "busy" {
            fetch?.next = nil
            if fetch?.waiting.isEmpty == true { fetch?.notBefore = now() + 1 }
        } else { end(.notFound) }
        advance(client)
    }

    private func take(_ piece: Data, at offset: UInt64) {
        guard let fetch else { return }
        var part = parts[fetch.digest] ?? Part()
        // The one before it is still to come, and then this one again.
        guard offset == part.received else { self.fetch?.next = nil; return }
        let url = ChatPictures.parts.appendingPathComponent(fetch.digest)
        guard (try? write(piece, to: url, at: offset)) != nil else { again(); return }
        part.hash.update(data: piece)
        part.received += UInt64(piece.count)
        parts[fetch.digest] = part
        guard part.received == fetch.file.size else { show(); return }
        guard ChatFileDraft.digest(part.hash) == fetch.digest, ChatPictures.keep(fetch.file, from: url) else { again(); return }
        drop(fetch.digest)
        end(.here)
    }

    private func write(_ piece: Data, to url: URL, at offset: UInt64) throws {
        if offset == 0 {
            try FileManager.default.createDirectory(at: ChatPictures.parts, withIntermediateDirectories: true)
            try piece.write(to: url)
        } else {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seek(toOffset: offset)
            try file.write(contentsOf: piece)
        }
    }

    /// What came isn't the file that was sent. It goes, and the file comes once more.
    private func again() {
        guard let fetch else { return }
        if fetch.isSecondTry { end(.damaged); return }
        drop(fetch.digest)
        self.fetch?.isSecondTry = true
        self.fetch?.waiting = [:]
        show()
    }

    private func drop(_ digest: String) {
        parts[digest] = nil
        try? FileManager.default.removeItem(at: ChatPictures.parts.appendingPathComponent(digest))
    }

    private func show() {
        guard let fetch else { return }
        let come = Shown(id: fetch.file.file_id, percent: Int((parts[fetch.digest]?.received ?? 0) * 100 / fetch.file.size))
        if shown != come { shown = come }
    }

    private func end(_ outcome: Outcome) {
        guard let fetch else { return }
        self.fetch = nil
        if outcome == .notFound || outcome == .damaged, !fetch.digest.isEmpty { drop(fetch.digest) }
        shown = outcome == .here || outcome == .stopped ? nil : Shown(id: fetch.file.file_id, failure: outcome)
        if outcome == .here { makeSmall(fetch.file) }
        fetch.done(outcome)
    }

    /// The chat shows it as one that was sent from here.
    private func makeSmall(_ file: AgentChatFile) {
        guard file.isPicture, ChatPictures.url(file.file_id) == nil, let original = ChatPictures.original(file.file_id) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            ChatPictures.keepSmall(file.file_id, of: original)
            DispatchQueue.main.async {
                self?.pictured?(file.file_id)
                self?.objectWillChange.send()
            }
        }
    }
}
