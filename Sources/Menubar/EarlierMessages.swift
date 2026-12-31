import AstationRemote
import CryptoKit
import Foundation

/// The owner's messages and the links of each chat, saved only on this Mac: one file per chat, in a folder per account.
final class EarlierMessages: ObservableObject {
    struct Message: Codable, Equatable, EarlierEntry {
        let text: String
        var at: Date
        var used: Date
        var key: String { text }
    }
    struct Link: Codable, Equatable, EarlierEntry {
        enum From: String, Codable { case you, agent, other }
        let url: String
        var at: Date
        var used: Date
        var from: From
        var key: String { url }
        /// The address as a list shows it.
        var title: String { url.range(of: "://").map { String(url[$0.upperBound...]) } ?? url }
    }
    /// Its lists have the newest first.
    struct Chat: Codable, Equatable {
        var name = ""
        var messages: [Message] = []
        var links: [Link] = []
    }
    struct ChatID: Hashable {
        let host: String
        let session: String
    }
    /// A message in the list of all chats.
    struct Sent: Equatable {
        let message: Message
        let chat: String
        fileprivate let file: String
    }
    /// The text boxes of a chat.
    enum Box: String { case message, task }
    private struct Unsent: Codable { let text: String; let at: Date }
    /// One state of a message in the app. The host counts them anew for each conversation.
    private struct Version: Equatable {
        let conversation: String
        let sequence: UInt64?
        let unfinished: Bool
    }

    static let most = 500
    private static let mostUnsent = 50, unsentFile = "unsent"
    /// What the phones' message boxes take.
    static let longest = 32_768
    static var standardFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Astation/Chats", isDirectory: true)
    }

    /// Without one, nothing is written.
    private let folder: URL?
    private var account: String?
    /// By file name. A chat keeps here what doesn't fit into its file.
    private var chats: [String: Chat] = [:]
    private var seen: [ChatID: [String: Version]] = [:]
    private var hasAll = false
    private var all: [Sent]?
    /// What the text boxes hold, nil until the file is read.
    private var unsent: [String: Unsent]?
    private var unsentWaits = false
    private var drawings: [ChatID: Drawing] = [:]
    /// Those the disk doesn't have yet.
    private var newDrawings: Set<ChatID> = []
    /// The messages no host has yet, by chat.
    private var underway: [ChatID: String] = [:]
    private let disk = DispatchQueue(label: "build.agora.EarlierMessages", qos: .utility)

    init(folder: URL? = nil) { self.folder = folder }

    // MARK: - The account

    /// Another account's messages go. With none signed in, nothing is saved. False when it is the same account.
    @discardableResult
    func use(account: String) -> Bool {
        guard account != self.account else { return false }
        forget()
        self.account = account
        guard let folder else { return true }
        let own = Self.name(account)
        disk.sync {
            for other in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where other != own {
                Self.remove(folder.appendingPathComponent(other))
            }
        }
        return true
    }

    /// For signing out.
    func deleteAll() {
        forget()
        account = nil
        if let folder { disk.sync { Self.remove(folder) } }
    }

    private func forget() {
        objectWillChange.send()
        (chats, seen, hasAll, all) = ([:], [:], false, nil)
        (unsent, unsentWaits, underway, drawings, newDrawings) = (nil, false, [:], [:], [])
    }

    private static func remove(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) } catch { Log.error("Earlier messages couldn't be deleted (\((error as NSError).code))") }
    }

    func finishWriting() {
        writeUnsent()
        disk.sync {}
    }

    // MARK: - Reading

    func chat(_ id: ChatID) -> Chat { chat(file: Self.file(id)) }

    /// Every chat's messages, newest first.
    func sentMessages() -> [Sent] {
        if let all { return all }
        if !hasAll, let folder = accountFolder {
            for file in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] where file.hasSuffix(".json") { _ = chat(file: file) }
            hasAll = true
        }
        let list = chats.flatMap { file, chat in chat.messages.map { Sent(message: $0, chat: chat.name, file: file) } }
            .sorted { $0.message.at > $1.message.at }
        all = list
        return list
    }

    private func chat(file: String) -> Chat {
        guard let account = accountFolder else { return chats[file] ?? Chat() }
        if let chat = chats[file] { return chat }
        let chat = (try? Data(contentsOf: account.appendingPathComponent(file))).flatMap { try? JSONDecoder().decode(Chat.self, from: $0) } ?? Chat()
        chats[file] = chat
        return chat
    }

    // MARK: - Adding

    /// Reads a chat as it is shown, each version of its messages once. `working`: the agent still writes the newest one.
    func read(_ messages: [AgentChatWire], of id: ChatID, name: String, working: Bool) {
        guard account != nil else { return }
        let file = Self.file(id), before = chat(file: file)
        var chat = before, seen = self.seen[id] ?? [:]
        for (index, message) in messages.enumerated() {
            guard let messageID = message.messageId else { continue }
            let version = Version(conversation: message.conversationId, sequence: message.sequence,
                unfinished: working && index == messages.count - 1 && message.role != "user")
            guard seen[messageID] != version, let at = message.createdAt?.date else { continue }
            seen[messageID] = version
            let (words, from) = message.said
            chat.add(words, from: from, at: at, unfinished: version.unfinished)
        }
        self.seen[id] = seen
        chat.name = name
        if chat != before { save(chat, as: file) }
    }

    /// A message on its way to the host.
    func send(_ text: String, to id: ChatID, name: String, at: Date = Date()) {
        guard account != nil else { return }
        let file = Self.file(id)
        var chat = chat(file: file)
        chat.name = name
        chat.add(text, from: .you, at: at)
        save(chat, as: file)
    }

    /// The owner took this one from a list, so it stays longer.
    func use(_ link: Link, of id: ChatID, at: Date = Date()) { use(link, \.links, Self.file(id), at) }
    func use(_ message: Message, of id: ChatID, at: Date = Date()) { use(message, \.messages, Self.file(id), at) }
    func use(_ sent: Sent, at: Date = Date()) { use(sent.message, \.messages, sent.file, at) }

    private func use<Entry: EarlierEntry>(_ entry: Entry, _ list: WritableKeyPath<Chat, [Entry]>, _ file: String, _ at: Date) {
        var chat = chat(file: file)
        guard let index = chat[keyPath: list].firstIndex(where: { $0.key == entry.key }) else { return }
        chat[keyPath: list][index].used = max(at, entry.used)
        save(chat, as: file)
    }

    // MARK: - Text that wasn't sent yet

    func unsentText(in id: ChatID, _ box: Box = .message) -> String { unsentTexts()[Self.key(id, box)]?.text ?? "" }

    /// Saved a moment later, so after a crash the box has it again.
    func keep(_ text: String, in id: ChatID, _ box: Box = .message) {
        guard account != nil else { return }
        var texts = unsentTexts()
        guard text != texts[Self.key(id, box)]?.text ?? "" else { return }
        texts[Self.key(id, box)] = text.isEmpty ? nil : Unsent(text: text, at: Date())
        unsent = texts
        writeUnsentSoon()
    }

    /// The drawing on a chat's whiteboard, which has a file of its own.
    func drawing(in id: ChatID) -> Drawing {
        if let drawing = drawings[id] { return drawing }
        let drawing = accountFolder.flatMap { try? Data(contentsOf: $0.appendingPathComponent(Self.drawingFile(id))) }
            .flatMap { try? JSONDecoder().decode(Drawing.self, from: $0) } ?? Drawing()
        drawings[id] = drawing
        return drawing
    }

    func keep(_ drawing: Drawing, in id: ChatID) {
        guard account != nil, drawing != self.drawing(in: id) else { return }
        drawings[id] = drawing
        newDrawings.insert(id)
        writeUnsentSoon()
    }

    /// After a crash these are in the box again, before what was typed since.
    func keep(underway texts: [ChatID: String]) {
        guard account != nil, texts != underway else { return }
        underway = texts
        writeUnsentSoon()
    }

    private func writeUnsentSoon() {
        guard !unsentWaits else { return }
        unsentWaits = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.writeUnsent() }
    }

    private func unsentTexts() -> [String: Unsent] {
        if let unsent { return unsent }
        let texts = accountFolder.flatMap { try? Data(contentsOf: $0.appendingPathComponent(Self.unsentFile)) }
            .flatMap { try? JSONDecoder().decode([String: Unsent].self, from: $0) } ?? [:]
        unsent = texts
        return texts
    }

    private func writeUnsent() {
        guard unsentWaits else { return }
        unsentWaits = false
        var texts = unsentTexts()
        for (id, text) in underway {
            let key = Self.key(id, .message)
            texts[key] = Unsent(text: [text, texts[key]?.text].compactMap { $0 }.joined(separator: "\n"), at: Date())
        }
        write(Self.unsentFile) { Dictionary(uniqueKeysWithValues: texts.sorted { $0.value.at > $1.value.at }.prefix(Self.mostUnsent).map { ($0, $1) }) }
        for id in newDrawings {
            let drawing = drawing(in: id)
            if !drawing.isEmpty { write(Self.drawingFile(id)) { drawing } }
            else if let url = accountFolder?.appendingPathComponent(Self.drawingFile(id)) { disk.async { Self.remove(url) } }
        }
        newDrawings = []
    }

    private static func key(_ id: ChatID, _ box: Box) -> String { name(id.host + "\n" + id.session) + " " + box.rawValue }

    // MARK: - Files

    private var accountFolder: URL? { account.flatMap { folder?.appendingPathComponent(Self.name($0), isDirectory: true) } }

    private static func file(_ id: ChatID) -> String { name(id.host + "\n" + id.session) + ".json" }

    private static func drawingFile(_ id: ChatID) -> String { name(id.host + "\n" + id.session) + ".drawing" }

    private static func name(_ text: String) -> String { SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined() }

    private func save(_ chat: Chat, as file: String) {
        objectWillChange.send()
        chats[file] = chat
        all = nil
        guard !(chat.messages.isEmpty && chat.links.isEmpty) else { return }
        write(file) { Chat(name: chat.name, messages: Self.lastUsed(chat.messages), links: Self.lastUsed(chat.links)) }
    }

    private func write<Content: Encodable>(_ file: String, _ content: @escaping () -> Content) {
        guard let folder, let account = accountFolder else { return }
        disk.async {
            do {
                for folder in [folder, account] {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
                }
                var root = folder, noBackup = URLResourceValues()
                noBackup.isExcludedFromBackup = true
                try root.setResourceValues(noBackup)
                // It writes a file only the owner can read, and then puts it in place.
                try RecoveryKit.save(String(decoding: JSONEncoder().encode(content()), as: UTF8.self), to: account.appendingPathComponent(file))
            } catch { Log.warn("A chat's messages couldn't be saved (\((error as NSError).code))") }
        }
    }

    private static func lastUsed<Entry: EarlierEntry>(_ list: [Entry]) -> [Entry] {
        guard list.count > most else { return list }
        let kept = Set(list.sorted { $0.used > $1.used }.prefix(most).map(\.key))
        return list.filter { kept.contains($0.key) }
    }
}

protocol EarlierEntry {
    var key: String { get }
    var at: Date { get set }
    /// Its own time, or a later one at which the owner took it from a list.
    var used: Date { get set }
}

private extension EarlierMessages.Chat {
    mutating func add(_ words: String, from: EarlierMessages.Link.From, at: Date, unfinished: Bool = false) {
        let text = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if from == .you, !text.isEmpty, text.utf16.count <= EarlierMessages.longest {
            Self.add(EarlierMessages.Message(text: text, at: at, used: at), to: &messages)
        }
        for url in ChatLinks.find(in: words, unfinished: unfinished) {
            Self.add(EarlierMessages.Link(url: url, at: at, used: at, from: from), to: &links)
        }
    }

    /// Each one stands there once, at its newest time.
    private static func add<Entry: EarlierEntry>(_ entry: Entry, to list: inout [Entry]) {
        var entry = entry
        if let index = list.firstIndex(where: { $0.key == entry.key }) {
            guard entry.at > list[index].at else { return }
            entry.used = max(entry.used, list.remove(at: index).used)
        }
        list.insert(entry, at: list.firstIndex { $0.at <= entry.at } ?? list.endIndex)
    }
}

extension AgentChatWire {
    private static let framing = try! NSRegularExpression(pattern: #"^\[atem [0-9A-Z]{4}-[0-9A-Z]{4}-[0-9A-Z]{4}\] "#)

    /// Its words, and whose they are. Among a user's messages are those of other agents.
    var said: (words: String, from: EarlierMessages.Link.From) {
        let words = written
        guard role == "user" else { return (words, .agent) }
        if let framed { return (words, framed.sender.hasPrefix("member:") ? .you : .other) }
        if let message = FramedTask.parse(words, message: true) { return (message.prompt, .other) }
        let isFramed = Self.framing.firstMatch(in: words, range: NSRange(words.startIndex..., in: words)) != nil
        return (words, isFramed ? .other : .you)
    }
}

enum ChatLinks {
    private static let address = try! NSRegularExpression(pattern:
        #"https?://[A-Za-z0-9][A-Za-z0-9.-]*(?::[0-9]+)?(?:[/?#][A-Za-z0-9\-._~:/?#@!$&'()*+,;=%]*)?"#)
    /// The rest of a user name, or a password: what stands before it is no address.
    private static let login = try! NSRegularExpression(pattern: #":?[^\s/]*@"#)

    /// The web addresses in a message, each once. The phones find the same.
    /// `unfinished`: somebody still writes the text, so an address at its end may be half of one.
    static func find(in text: String, unfinished: Bool = false) -> [String] {
        let whole = text as NSString
        var found: [String] = []
        for match in address.matches(in: text, range: NSRange(location: 0, length: whole.length)) {
            let end = NSMaxRange(match.range), rest = NSRange(location: end, length: whole.length - end)
            if unfinished, rest.length == 0 { continue }
            if login.firstMatch(in: text, options: .anchored, range: rest) != nil { continue }
            var url = whole.substring(with: match.range)
            while let last = url.last, ".,;:!?'*_~".contains(last) || last == ")" && url.count(where: { $0 == ")" }) > url.count(where: { $0 == "(" }) {
                url.removeLast()
            }
            if !found.contains(url) { found.append(url) }
        }
        return found
    }
}

/// Astation's own commands in a chat's message box. The agent has the others.
enum ChatCommand: String, CaseIterable {
    case history = "/history", links = "/links"

    var title: String { self == .history ? "Your messages" : "Links in this chat" }

    /// Those that fit while the box holds nothing but the start of one.
    static func offered(for text: String) -> [ChatCommand] {
        text.isEmpty ? [] : allCases.filter { $0.rawValue.hasPrefix(text) }
    }

    /// The command `text` is, and nothing besides. A space before it makes it a message.
    static func of(_ text: String) -> ChatCommand? {
        text.hasPrefix("/") ? ChatCommand(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines)) : nil
    }

    /// What the agent gets. Two slashes start a command of its own, so one of them goes.
    static func sent(_ text: String) -> String {
        text.range(of: #"^//[A-Za-z][A-Za-z0-9_:-]*(?=\s|\z)"#, options: .regularExpression) == nil ? text : String(text.dropFirst())
    }

    /// A message that was sent, for the box: with one slash it would open a list there.
    static func typed(_ sent: String) -> String { ChatCommand(rawValue: sent) == nil ? sent : "/" + sent }
}
