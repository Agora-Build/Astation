import AstationRemote
import AtemClient
import Combine
import CryptoKit
import Foundation
import UniformTypeIdentifiers

/// A file picked for a message. Reading it takes its digest, so make one off the main thread.
struct ChatFileDraft: Identifiable, Equatable {
    enum Refusal: LocalizedError, Equatable {
        case tooBig(String), folder(String), unreadable(String)
        var errorDescription: String? {
            switch self {
            case .tooBig(let name): return "\(name) is too big. A file can have up to 50 MB."
            case .folder(let name): return "\(name) is a folder. Compress it first, then add the file."
            case .unreadable(let name): return "\(name) can’t be read."
            }
        }
    }
    static let limits = chatFileLimits()
    static let maximumFiles = Int(limits.files)

    /// The host knows the file by it. A new one takes its place when the host has let the old one go.
    fileprivate(set) var id = UUID().uuidString.lowercased()
    let url: URL
    let name: String
    let size: UInt64
    let digest: String
    let mediaType: String
    /// This app's own copy, removed once the host has the message.
    let isCopy: Bool

    var isPicture: Bool { mediaType.hasPrefix("image/") }

    init(_ url: URL, name: String? = nil, isCopy: Bool = false) throws {
        let shown = chatFileName(name: name ?? url.lastPathComponent)
        var url = url
        url.removeAllCachedResourceValues()
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentTypeKey])
        guard let values, let size = values.fileSize else {
            throw values?.isDirectory == true ? Refusal.folder(shown) : Refusal.unreadable(shown)
        }
        guard values.isDirectory != true else { throw Refusal.folder(shown) }
        guard UInt64(size) <= Self.limits.fileBytes else { throw Refusal.tooBig(shown) }
        guard let file = try? FileHandle(forReadingFrom: url) else { throw Refusal.unreadable(shown) }
        defer { try? file.close() }
        var hash = SHA256(), read = 0
        while let part = try? file.read(upToCount: 1 << 20), !part.isEmpty { hash.update(data: part); read += part.count }
        guard read == size else { throw Refusal.unreadable(shown) }
        self.url = url
        self.name = shown
        self.size = UInt64(size)
        self.isCopy = isCopy
        digest = Self.digest(hash)
        mediaType = (UTType(filenameExtension: (shown as NSString).pathExtension) ?? values.contentType)?
            .preferredMIMEType ?? "application/octet-stream"
    }

    static func digest(_ hash: SHA256) -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }

    /// What opens it later stays in `ChatPictures`.
    func removeCopy() { if isCopy { try? FileManager.default.removeItem(at: url) } }

    /// It won't be sent.
    func discard() {
        removeCopy()
        ChatPictures.remove(id)
    }
}

/// Sends chat messages, each after its files are on the host. The messages wait here until the chat shows them, not in
/// a view or a connection: closing the chat or losing the host doesn't stop them.
final class ChatFileSender: ObservableObject {
    struct Message: Identifiable, Equatable {
        enum State: Equatable {
            /// It is on its way with its files, or waits for the host to come back.
            case sending
            /// The host has every file, and the message.
            case sent
            /// The agent was working when it got the message. It reads it at its next step.
            case queued
            /// Another device controls this agent. Nothing goes on until the owner takes over.
            case held(AtemSessionController)
            /// The agent has a menu open, which would take the message's keys.
            case menu
            case failed(String)
            /// Its text and files belong in the message box again, with why unless the owner asked for it.
            case back(String?)
        }
        let id: String
        let target: AtemSessionTarget
        let text: String
        /// A real-time discussion sent it.
        let discussed: Bool
        /// A shell command the owner confirmed. It goes to the host once: trying again needs another yes.
        fileprivate(set) var isShell = false
        /// Another device sent it. It is here only while the owner takes it back.
        fileprivate(set) var isAnothers = false
        /// The host keeps it until the agent can take it.
        fileprivate(set) var isKept = false
        /// The owner takes it back, and the host hasn't answered yet.
        fileprivate(set) var isAskedBack = false
        /// The chat in which the host was asked.
        fileprivate var askedIn: String?
        /// It has files that this device doesn't have.
        fileprivate var lacksFiles = false
        fileprivate(set) var files: [ChatFileDraft]
        fileprivate(set) var state = State.sending
        /// The bytes the host has of all files.
        fileprivate(set) var received: UInt64 = 0
        var total: UInt64 { files.reduce(0) { $0 + $1.size } }

        /// Not while the host may have the message: sent again, the agent would get it twice.
        var canCancel: Bool { ![.sent, .queued].contains(state) && !given }

        fileprivate struct Submission: Equatable {
            var at: TimeInterval
            var attachment: String?
        }
        fileprivate(set) var requestID: String
        fileprivate var submitted: Submission?
        /// The host was given it and hasn't refused it.
        fileprivate var given = false
        fileprivate var tries = 0
        fileprivate var takeover: AtemSessionController?
        fileprivate struct Closing: Equatable {
            /// When the host was first there for it.
            var since: TimeInterval?
            /// The request that closes the menu.
            var request: String?
        }
        /// The agent's menu closes before the message goes.
        fileprivate var closing: Closing?
    }
    /// The file on its way to one host. The Station's queue to a host is shared, so there is one at a time.
    private struct Upload {
        let message: String
        var index = 0
        /// The connection the file was opened on. Another one needs it opened again.
        var attachment: String?
        var opened = false
        var next: UInt64 = 0
        var received: UInt64 = 0
        /// Pieces the host hasn't answered yet, by the message's ID.
        var waiting: [String: UInt64] = [:]
        var heardAt: TimeInterval
        var notBefore: TimeInterval = 0
    }
    private static let window = 4
    private static let patience: TimeInterval = 20
    private static let maximumTries = 5

    @Published private(set) var messages: [Message] = []
    /// The requests of a discussion's messages that the agent has, by the message's ID. Only while the app runs.
    private(set) var discussed: [String: String] = [:]
    var onChange: (() -> Void)?
    /// Asks the owner once more for a shell command that didn't run.
    var askAgain: ((Message, AtemSessionClient?) -> Void)?
    private var uploads: [String: Upload] = [:]
    private var reading: (file: String, handle: FileHandle)?
    private let now: () -> TimeInterval
    /// Files go the other way too, without waiting for these.
    let fetcher: ChatFileFetcher

    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) { (self.now, fetcher) = (now, ChatFileFetcher(now: now)) }

    func messages(for target: AtemSessionTarget) -> [Message] {
        messages.filter { $0.target.account_id == target.account_id && $0.target.atem_device_id == target.atem_device_id
            && $0.target.session_id == target.session_id }
    }

    /// Queues a message. `client` is the one its host is reached through now, if any.
    @discardableResult
    func send(_ text: String, files: [ChatFileDraft], to target: AtemSessionTarget, through client: AtemSessionClient?,
              discussed: Bool = false) -> String {
        let id = UUID().uuidString.lowercased()
        messages.append(Message(id: id, target: target, text: text, discussed: discussed, files: files, requestID: id))
        onChange?()
        if let client { advance(client) }
        return id
    }

    /// Sends a shell command right after the owner's yes, `again` in the place of the message that didn't get through.
    /// False: it can't go now, and nothing was sent.
    func run(_ text: String, _ signed: CredSigned, request: String, to target: AtemSessionTarget,
             through client: AtemSessionClient, again: String? = nil) -> Bool {
        let old = messages.firstIndex { $0.id == again }
        guard client.submit(target, kind: "prompt", text: text, command: signed, requestID: request,
                            takeover: client.controls(target) ? nil : old.flatMap { messages[$0].takeover }) != nil else { return false }
        var message = Message(id: old.map { messages[$0].id } ?? request, target: target, text: text, discussed: false, files: [], requestID: request)
        (message.isShell, message.given) = (true, true)
        message.submitted = .init(at: now(), attachment: client.welcome?.attachment_gen)
        if let old { messages[old] = message } else { messages.append(message) }
        onChange?()
        return true
    }

    /// Keeps a shell command in the chat until its owner takes over the agent from `holder`. False: they are doing that.
    func hold(_ text: String, for target: AtemSessionTarget, by holder: AtemSessionController, again: String? = nil) -> Bool {
        if let old = messages.firstIndex(where: { $0.id == again }) {
            guard messages[old].takeover == nil else { return false }
            change(old, .held(holder))
        } else {
            let id = UUID().uuidString.lowercased()
            var message = Message(id: id, target: target, text: text, discussed: false, files: [], requestID: id)
            (message.isShell, message.state) = (true, .held(holder))
            messages.append(message)
            onChange?()
        }
        return true
    }

    /// Why a shell command couldn't be tried again.
    func notRun(_ id: String, _ why: String) {
        guard let index = messages.firstIndex(where: { $0.id == id && $0.isShell }) else { return }
        messages[index].takeover = nil
        change(index, .failed(why))
    }

    /// The host doesn't know these requests. The shell commands among them never ran, unless one was sent just now.
    func neverArrived(_ requests: Set<String>, through client: AtemSessionClient) -> Set<String> {
        let lost = messages.filter { message in
            guard message.isShell, requests.contains(message.requestID), let submitted = message.submitted else { return false }
            return submitted.attachment != client.welcome?.attachment_gen || now() - submitted.at >= Self.patience
        }
        for message in lost {
            guard let index = messages.firstIndex(where: { $0.id == message.id }) else { continue }
            refuse(index, .failed(AtemSessionCommands.lost))
        }
        return Set(lost.map(\.requestID))
    }

    /// Takes back a message the host doesn't have yet. Its text and files go back into the box; the copies stay.
    @discardableResult
    func cancel(_ id: String, through client: AtemSessionClient?) -> Message? {
        guard let index = messages.firstIndex(where: { $0.id == id }), messages[index].canCancel else { return nil }
        let message = messages.remove(at: index)
        if let host = uploads.first(where: { $0.value.message == id })?.key { uploads[host] = nil }
        for file in message.files { client?.sendFile("file_drop", to: message.target) { $0.file_id = file.id } }
        onChange?()
        if let client { advance(client) }
        return message
    }

    /// Another account is on this Mac, or none.
    func clear() {
        messages.flatMap(\.files).forEach { $0.removeCopy() }
        (messages, uploads, reading, discussed) = ([], [:], nil, [:])
        fetcher.clear()
    }

    /// Takes back a message that waits on the host, whoever sent it. It is `back` once the host says so: the agent may
    /// have it already.
    func askBack(_ request: String, through client: AtemSessionClient?) {
        if !messages.contains(where: { $0.requestID == request }), let (target, kept) = client?.keptMessage(request), kept.text != nil {
            adopt(kept, target)
            messages[messages.count - 1].isAnothers = true
        }
        guard let index = messages.firstIndex(where: { $0.requestID == request }), messages[index].isKept, !messages[index].isAskedBack else { return }
        messages[index].isAskedBack = true
        onChange?()
        if let client { advance(client) }
    }

    /// The host's answer. Without the message it is on its way to the agent, or its sender has it.
    func answered(askedBack request: String?, cancelled: Bool) {
        guard let index = messages.firstIndex(where: { $0.requestID == request }), messages[index].isAskedBack else { return }
        if cancelled { giveBack(index) }
        else if messages[index].isAnothers { remove(index) }
        else { (messages[index].isAskedBack, messages[index].askedIn) = (false, nil); onChange?() }
    }

    /// The host has a message that isn't here.
    private func adopt(_ kept: AgentChatKept, _ target: AtemSessionTarget) {
        var message = Message(id: kept.requestId, target: target, text: kept.text ?? "", discussed: false, files: [], requestID: kept.requestId)
        (message.state, message.given, message.isKept, message.lacksFiles) = (.sent, true, true, !kept.files.isEmpty)
        messages.append(message)
    }

    /// One more message waits on the host. One of this device's that isn't here is from before the app started again.
    func keeps(_ kept: AgentChatKept, of target: AtemSessionTarget, isOwn: Bool) {
        if let index = messages.firstIndex(where: { $0.requestID == kept.requestId }) {
            guard !messages[index].isKept else { return }
            messages[index].isKept = true
        } else {
            guard isOwn else { return }
            adopt(kept, target)
            messages[messages.count - 1].submitted = .init(at: now())
        }
        onChange?()
    }

    /// Of an agent's messages only these wait on the host.
    func keeps(only requests: [String], of target: AtemSessionTarget) {
        for index in messages.indices where messages[index].target == target && messages[index].isKept != requests.contains(messages[index].requestID) {
            messages[index].isKept.toggle()
            onChange?()
        }
    }

    /// The host knows nothing any more of what an agent that is gone was sent.
    func forgotten(_ target: AtemSessionTarget) {
        for index in messages.indices where messages[index].target == target && messages[index].given {
            refuse(index, .failed(Self.unclear))
        }
    }

    /// Goes on with a message that stopped; `takeover` moves control of the agent here. A menu that is in the way is closed.
    func retry(_ id: String, takeover: Bool = false, through client: AtemSessionClient?) {
        guard let index = messages.firstIndex(where: { $0.id == id }) else { return }
        switch messages[index].state {
        case .held(let holder): messages[index].takeover = takeover ? holder : nil
        case .menu, .failed: break
        default: return
        }
        if messages[index].isShell { askAgain?(messages[index], client); return }
        let closes = messages[index].state == .menu || messages[index].closing != nil
        messages[index].closing = closes ? .init() : nil
        messages[index].state = .sending
        messages[index].tries = 0
        messages[index].submitted = nil
        onChange?()
        if let client { advance(client) }
    }

    /// The chat shows the message, so it no longer waits here.
    func arrived(request: String) {
        guard let index = messages.firstIndex(where: { $0.requestID == request }) else { return }
        if messages[index].discussed { discussed[messages[index].id] = request }
        remove(index)
    }

    private func remove(_ index: Int) {
        messages.remove(at: index).files.forEach { $0.removeCopy() }
        onChange?()
    }

    /// The chat marks a discussion's messages.
    func isDiscussed(request: String?) -> Bool {
        discussed.values.contains { $0 == request } || messages.contains { $0.discussed && $0.requestID == request }
    }

    /// Takes the messages to `client`'s host one step further.
    func advance(_ client: AtemSessionClient) {
        guard let context = client.context, client.hasRegistrySnapshot else { return }
        fetcher.advance(client)
        follow(client, context)
        for index in messages.indices where messages[index].isAskedBack && messages[index].target.atem_device_id == context.device
            && messages[index].target.account_id == context.account {
            // Asked again in another chat: the answer may have been lost with the last one.
            guard let chat = client.openChat(messages[index].target), chat != messages[index].askedIn,
                  client.askChat("cancel", messages[index].target, request: messages[index].requestID) else { continue }
            messages[index].askedIn = chat
        }
        // One without files doesn't wait for another one's files.
        for hasFiles in [false, true] {
            if let index = messages.firstIndex(where: {
                $0.state == .sending && !$0.isShell && $0.files.isEmpty != hasFiles
                    && $0.target.atem_device_id == context.device && $0.target.account_id == context.account
            }) { proceed(index, client, context) }
        }
    }

    private func proceed(_ index: Int, _ client: AtemSessionClient, _ context: AtemSessionContext) {
        let message = messages[index]
        guard message.target == client.target(sessionId: message.target.session_id, process: message.target.process_gen),
              client.registry[message.target.session_id]?.state == "running" else {
            messages[index].given = false
            stop(index, "This agent isn’t running any more.")
            return
        }
        if isChatCommand(text: message.text) {
            // A discussion may write one. Tried again, it asks its owner.
            messages[index].isShell = true
            stop(index, AtemSessionCommands.chatReason("", "a ! command needs its confirmation"))
            return
        }
        if !message.files.isEmpty, message.text.first(where: { !$0.isWhitespace }) == "/" {
            stop(index, "A command can’t have files.")
            return
        }
        guard message.closing == nil || closedMenu(index, client) else { return }
        guard !message.files.isEmpty else { submit(index, client); return }
        if uploads[context.device]?.message != message.id { uploads[context.device] = Upload(message: message.id, heardAt: now()) }
        guard var upload = uploads[context.device], now() >= upload.notBefore else { return }
        if upload.attachment != client.welcome?.attachment_gen {
            (upload.attachment, upload.opened, upload.waiting) = (client.welcome?.attachment_gen, false, [:])
            uploads[context.device] = upload
        }
        if (upload.opened || !upload.waiting.isEmpty), now() - upload.heardAt >= Self.patience {
            reopen(context.device, after: 0)
            upload = uploads[context.device] ?? upload
        }
        // One the host may have goes again as it was. The host says so if it needs the files again.
        guard !message.given, message.files.indices.contains(upload.index) else { submit(index, client); return }
        if upload.opened { put(client, context.device) }
        else if upload.waiting.isEmpty {
            let file = message.files[upload.index]
            guard let id = client.sendFile("file_open", to: message.target, {
                $0.file = AtemSessionFile(file_id: file.id, name: file.name, size: file.size, digest: file.digest, media_type: file.mediaType)
            }) else { return }
            uploads[context.device]?.waiting[id] = 0
            uploads[context.device]?.heardAt = now()
        }
    }

    /// The host's answer to one of a file's messages.
    func answered(_ asked: AtemSessionMessage, by reply: AtemSessionMessage, through client: AtemSessionClient) {
        guard asked.op != "file_get" else { fetcher.answered(asked, by: reply, through: client); return }
        guard asked.op != "file_drop", let host = client.context?.device, let upload = uploads[host],
              let sentTo = uploads[host]?.waiting.removeValue(forKey: asked.id),
              let index = messages.firstIndex(where: { $0.id == upload.message }), messages[index].state == .sending,
              messages[index].files.indices.contains(upload.index) else { return }
        uploads[host]?.heardAt = now()
        let file = messages[index].files[upload.index]
        guard reply.op == "file_state", let received = reply.received, reply.file_id == file.id else {
            refused(reply.code, index: index, host: host)
            advance(client)
            return
        }
        if received > upload.received { messages[index].tries = 0 }
        uploads[host]?.received = received
        messages[index].received = messages[index].files.prefix(upload.index).reduce(0) { $0 + $1.size } + min(received, file.size)
        if reply.ready == true {
            uploads[host]?.index += 1
            uploads[host]?.opened = false
            uploads[host]?.received = 0
            uploads[host]?.waiting = [:]
            reading = nil
        } else if asked.op == "file_open" {
            uploads[host]?.opened = true
            uploads[host]?.next = received
        } else if received != sentTo { reopen(host, after: 0) }
        onChange?()
        advance(client)
    }

    private func put(_ client: AtemSessionClient, _ host: String) {
        while let upload = uploads[host], upload.opened, upload.waiting.count < Self.window,
              let index = messages.firstIndex(where: { $0.id == upload.message }) {
            let message = messages[index], file = message.files[upload.index]
            guard upload.next < file.size else { return }
            guard let piece = piece(of: file, at: upload.next) else { stop(index, "\(file.name) changed. Add it again."); return }
            let end = upload.next + UInt64(piece.count)
            guard let id = client.sendFile("file_put", to: message.target, {
                $0.file_id = file.id; $0.offset = upload.next; $0.data = piece.base64EncodedString()
            }) else {
                // The connection doesn't take it now. What the host has decides where to go on.
                uploads[host]?.opened = false
                uploads[host]?.waiting = [:]
                uploads[host]?.notBefore = now() + 1
                return
            }
            uploads[host]?.waiting[id] = end
            uploads[host]?.next = end
        }
    }

    private func piece(of file: ChatFileDraft, at offset: UInt64) -> Data? {
        if reading?.file != file.id {
            try? reading?.handle.close()
            reading = (try? FileHandle(forReadingFrom: file.url)).map { (file.id, $0) }
        }
        let count = min(UInt64(ChatFileDraft.limits.pieceBytes), file.size - offset)
        guard let handle = reading?.handle, (try? handle.seek(toOffset: offset)) != nil,
              let data = try? handle.read(upToCount: Int(count)), data.count == Int(count) else { return nil }
        return data
    }

    /// Asks the host again what it has of the current file, and goes on from there.
    private func reopen(_ host: String, after delay: TimeInterval) {
        guard let upload = uploads[host], let index = messages.firstIndex(where: { $0.id == upload.message }) else { return }
        messages[index].tries += 1
        guard messages[index].tries <= Self.maximumTries else { stop(index, "The files couldn’t be sent. Try again."); return }
        uploads[host]?.opened = false
        uploads[host]?.waiting = [:]
        uploads[host]?.heardAt = now()
        uploads[host]?.notBefore = now() + delay
    }

    private func refused(_ code: String?, index: Int, host: String) {
        guard let upload = uploads[host] else { return }
        let name = messages[index].files[upload.index].name
        switch code {
        case "no_space": stop(index, "The host has no room for these files.")
        case "digest_mismatch": stop(index, "\(name) changed. Add it again.")
        case "session_closed", "stale_target", "unknown_session": stop(index, "This agent isn’t running any more.")
        case "forbidden", "unauthorized": stop(index, "This device may not send files to this agent.")
        case "request_id_reused":
            let old = messages[index].files[upload.index].id, new = UUID().uuidString.lowercased()
            messages[index].files[upload.index].id = new
            // It says something else now than the request the host refused.
            messages[index].requestID = UUID().uuidString.lowercased()
            ChatPictures.rename(old, to: new)
            reopen(host, after: 0)
        default: reopen(host, after: TimeInterval(messages[index].tries + 1))
        }
    }

    /// Closes the agent's menu, which needs control. True once none is open.
    private func closedMenu(_ index: Int, _ client: AtemSessionClient) -> Bool {
        guard let closing = messages[index].closing else { return true }
        let target = messages[index].target, since = closing.since ?? now()
        messages[index].closing?.since = since
        let record = closing.request.flatMap { id in client.journal.snapshot.requests.first { $0.requestId == id } }
        // Only an open menu is closed: without one, the same request would stop the agent's work.
        if record?.receipt?.state == .completed || (closing.request == nil && client.chatSnapshot(target)?.status?.menu != true) {
            messages[index].closing = nil
            return true
        }
        if record?.refusal != nil || record?.receipt?.state.final == true || now() - since >= Self.patience {
            stop(index, "The menu didn’t close. Close it in the agent’s terminal.")
        } else if closing.request != nil {
            return false
        } else if client.controls(target) {
            messages[index].closing?.request = client.submit(target, kind: "interrupt")
        } else if let holder = client.registry[target.session_id]?.controller, messages[index].takeover == nil,
                  holder.controller_session != client.welcome?.controller_session {
            change(index, .held(holder))
        } else {
            client.acquire(target, takeover: messages[index].takeover != nil)
        }
        return false
    }

    private func submit(_ index: Int, _ client: AtemSessionClient) {
        if messages[index].takeover != nil, client.controls(messages[index].target) {
            // Control came here meanwhile. The host refused the last request, so this is a new one.
            messages[index].takeover = nil
            messages[index].requestID = UUID().uuidString.lowercased()
        }
        let message = messages[index]
        guard message.submitted == nil,
              client.submit(message.target, kind: "prompt", text: message.text, files: message.files.map(\.id),
                requestID: message.requestID, takeover: message.takeover, again: true) != nil else { return }
        messages[index].submitted = .init(at: now(), attachment: client.welcome?.attachment_gen)
        messages[index].given = true
        messages[index].takeover = nil
        onChange?()
    }

    /// Reads what became of the messages the host was given.
    private func follow(_ client: AtemSessionClient, _ context: AtemSessionContext) {
        for message in messages where message.submitted != nil && message.target.atem_device_id == context.device
            && message.target.account_id == context.account {
            guard let index = messages.firstIndex(where: { $0.id == message.id }) else { continue }
            let record = client.journal.snapshot.requests.first { $0.requestId == message.requestID }
            if message.isShell { followShell(index, record); continue }
            if let receipt = record?.receipt {
                switch receipt.state {
                case .rejected where receipt.detail == Self.menuOpen: refuse(index, .menu)
                case .rejected where receipt.detail == "cancelled":
                    // Whoever took it back has its text.
                    if message.isAskedBack { giveBack(index) } else { remove(index) }
                case .rejected where message.state == .sent && !Self.isCommand(message.text):
                    giveBack(index, receipt.detail.map(Self.sentence) ?? "The host couldn’t give this message to the agent.")
                case .rejected: refuse(index, .failed(receipt.detail.map(Self.sentence) ?? "The host refused this message."))
                case .outcome_unknown where receipt.detail == "write interrupted":
                    refuse(index, .failed(Self.unclear))
                case .completed where receipt.detail == "delivered while busy"
                    && ["working", "waiting"].contains(client.registry[message.target.session_id]?.activity ?? ""):
                    change(index, .queued)
                case .completed, .outcome_unknown: arrived(request: message.requestID)
                case .accepted, .executing: change(index, .sent)
                }
            } else if let refusal = record?.refusal {
                messages[index].given = false
                if refusal.code == "lease_held", let holder = refusal.controller { change(index, .held(holder)); continue }
                guard message.state == .sending else { continue }
                messages[index].submitted = nil
                if refusal.code == "files_not_ready", message.tries < Self.maximumTries {
                    messages[index].tries += 1
                    uploads[context.device] = nil
                } else if refusal.detail == Self.menuOpen {
                    refuse(index, .menu)
                } else {
                    refuse(index, .failed(refusal.detail.map(Self.sentence)
                        ?? (refusal.code == "invalid_request" && Self.isCommand(message.text) ? Self.noCommands : Self.notTaken)))
                }
            } else if message.submitted?.attachment != client.welcome?.attachment_gen {
                messages[index].submitted = .init(at: now(), attachment: client.welcome?.attachment_gen)
            } else if message.state == .sending, let submitted = message.submitted, now() - submitted.at >= Self.patience {
                // The same request again is safe: the host answers with the first one's receipt.
                stop(index, "It isn’t clear whether the host has this message. Try again.")
            }
        }
    }

    /// Nothing here sends a shell command a second time.
    private func followShell(_ index: Int, _ record: AtemSessionRequestRecord?) {
        if let receipt = record?.receipt {
            switch receipt.state {
            case .rejected: refuse(index, .failed(AtemSessionCommands.chatReason("", receipt.detail)))
            case .outcome_unknown where receipt.detail == "write interrupted": refuse(index, .failed(Self.unclear))
            case .completed, .outcome_unknown: arrived(request: messages[index].requestID)
            case .accepted, .executing: change(index, .sent)
            }
        } else if let refusal = record?.refusal {
            if refusal.code == "lease_held", let holder = refusal.controller {
                messages[index].given = false
                change(index, .held(holder))
            } else { refuse(index, .failed(AtemSessionCommands.chatReason(refusal.code, refusal.detail))) }
        }
    }

    /// The host's words when a menu is in the way.
    private static let menuOpen = "a menu is open in the agent; close it, then send"
    private static let unclear = "It isn’t clear whether the agent got this message."
    private static let notTaken = "The host didn’t take this message. Try again."
    private static let noCommands = "Commands can’t be sent from the chat yet."

    /// Of these the host gives only the code.
    private static func isCommand(_ text: String) -> Bool { text.first { !$0.isWhitespace } == "/" }

    private static func sentence(_ detail: String) -> String { detail.prefix(1).uppercased() + detail.dropFirst() + "." }

    /// Sent again, it is another request.
    private func refuse(_ index: Int, _ state: Message.State) {
        messages[index].given = false
        messages[index].requestID = UUID().uuidString.lowercased()
        stop(index, state)
    }

    private func giveBack(_ index: Int, _ why: String? = nil) {
        (messages[index].isKept, messages[index].isAskedBack, messages[index].isAnothers) = (false, false, false)
        let notes = [why, messages[index].lacksFiles ? "This message had files. Add them again." : nil].compactMap { $0 }
        refuse(index, .back(notes.isEmpty ? nil : notes.joined(separator: " ")))
    }

    private func stop(_ index: Int, _ reason: String) { stop(index, .failed(reason)) }

    private func stop(_ index: Int, _ state: Message.State) {
        if let host = uploads.first(where: { $0.value.message == messages[index].id })?.key { uploads[host] = nil }
        messages[index].closing = nil
        change(index, state)
    }

    private func change(_ index: Int, _ state: Message.State) {
        guard messages[index].state != state else { return }
        messages[index].state = state
        onChange?()
    }
}
