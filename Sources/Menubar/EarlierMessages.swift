import AstationRemote
import CryptoKit
import Foundation

/// The owner's messages and the links of each chat, its canvas and its real-time discussions, saved only on this Mac: each
/// in a file per chat, in a folder per account.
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
        /// What the message said it is.
        var about: String?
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
    /// The text boxes of a chat. A change of a schedule has the schedule's ID in place of a session's.
    enum Box: String { case message, task, question, schedule }
    private struct Unsent: Codable { let text: String; let at: Date }
    /// One state of a message in the app. The host counts them anew for each conversation.
    private struct Version: Equatable {
        let conversation: String
        let sequence: UInt64?
        let unfinished: Bool
    }

    static let most = 500, mostTalks = 50
    private static let mostUnsent = 50, unsentFile = "unsent"
    /// What the phones' message boxes take.
    static let longest = 32_768
    static var standardFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Astation/Chats", isDirectory: true)
    }

    /// Without one, nothing is written.
    private let folder: URL?
    private(set) var account: String?
    /// By file name. A chat keeps here what doesn't fit into its file.
    private var chats: [String: Chat] = [:]
    private var seen: [ChatID: [String: Version]] = [:]
    private var hasAll = false
    private var all: [Sent]?
    /// What the text boxes hold, nil until the file is read.
    private var unsent: [String: Unsent]?
    private var unsentWaits = false
    private var canvases: [ChatID: ChatCanvas] = [:]
    /// Those the disk doesn't have yet.
    private var newCanvases: Set<ChatID> = []
    private var talks: [ChatID: [EarlierTalk]] = [:]
    private var newTalks: Set<ChatID> = []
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
        (unsent, unsentWaits, underway, canvases, newCanvases, talks, newTalks) = (nil, false, [:], [:], [], [:], [])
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
        if let chat = chats[file] { return chat }
        guard accountFolder != nil else { return Chat() }
        let chat: Chat = saved(file) ?? Chat()
        chats[file] = chat
        return chat
    }

    /// Nil without one, and for one that can't be read.
    private func saved<Content: Decodable>(_ file: String) -> Content? {
        accountFolder.flatMap { try? Data(contentsOf: $0.appendingPathComponent(file)) }.flatMap { try? JSONDecoder().decode(Content.self, from: $0) }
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

    /// A chat's canvas, which has a file of its own.
    func canvas(in id: ChatID) -> ChatCanvas {
        if let canvas = canvases[id] { return canvas }
        let canvas: ChatCanvas = saved(Self.canvasFile(id)) ?? ChatCanvas()
        canvases[id] = canvas
        return canvas
    }

    func keep(_ canvas: ChatCanvas, in id: ChatID) {
        guard account != nil, canvas != self.canvas(in: id) else { return }
        canvases[id] = canvas
        newCanvases.insert(id)
        writeUnsentSoon()
    }

    /// A chat's real-time discussions, oldest first.
    func talks(in id: ChatID) -> [EarlierTalk] {
        if let talks = talks[id] { return talks }
        let talks: [EarlierTalk] = saved(Self.talksFile(id)) ?? []
        self.talks[id] = talks
        return talks
    }

    /// A new one, or more of the newest.
    func keep(_ talk: EarlierTalk, in id: ChatID) {
        guard account != nil else { return }
        talks[id] = (talks(in: id).filter { $0.at != talk.at } + [talk]).suffix(Self.mostTalks)
        newTalks.insert(id)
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
        let texts: [String: Unsent] = saved(Self.unsentFile) ?? [:]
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
        for id in newCanvases {
            let canvas = canvas(in: id)
            if canvas != ChatCanvas() { write(Self.canvasFile(id)) { canvas } }
            else if let url = accountFolder?.appendingPathComponent(Self.canvasFile(id)) { disk.async { Self.remove(url) } }
        }
        newCanvases = []
        for id in newTalks {
            let talks = talks(in: id)
            write(Self.talksFile(id)) { talks }
        }
        newTalks = []
    }

    private static func key(_ id: ChatID, _ box: Box) -> String { name(id.host + "\n" + id.session) + " " + box.rawValue }

    // MARK: - Files

    private var accountFolder: URL? { account.flatMap { folder?.appendingPathComponent(Self.name($0), isDirectory: true) } }

    private static func file(_ id: ChatID) -> String { name(id.host + "\n" + id.session) + ".json" }

    private static func canvasFile(_ id: ChatID) -> String { name(id.host + "\n" + id.session) + ".canvas" }

    private static func talksFile(_ id: ChatID) -> String { name(id.host + "\n" + id.session) + ".talks" }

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
        for (url, about) in ChatLinks.described(in: words, unfinished: unfinished) {
            var link = EarlierMessages.Link(url: url, at: at, used: at, from: from, about: about)
            if let index = links.firstIndex(where: { $0.url == url }) {
                link.about = about ?? links[index].about
                links[index].about = links[index].about ?? about
            }
            Self.add(link, to: &links)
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
    static func find(in text: String, unfinished: Bool = false) -> [String] { described(in: text, unfinished: unfinished).map(\.url) }

    /// The same, each with the words that say what it is.
    static func described(in text: String, unfinished: Bool = false) -> [(url: String, about: String?)] {
        let whole = text as NSString, matches = address.matches(in: text, range: NSRange(location: 0, length: whole.length))
        var found: [(url: String, about: String?)] = []
        for (index, match) in matches.enumerated() {
            let end = NSMaxRange(match.range), rest = NSRange(location: end, length: whole.length - end)
            if unfinished, rest.length == 0 { continue }
            if login.firstMatch(in: text, options: .anchored, range: rest) != nil { continue }
            var url = whole.substring(with: match.range)
            while let last = url.last, ".,;:!?'*_~".contains(last) || last == ")" && url.count(where: { $0 == ")" }) > url.count(where: { $0 == "(" }) {
                url.removeLast()
            }
            let start = match.range.location
            let said = about(whole, start, start + url.utf16.count,
                last: index > 0 ? NSMaxRange(matches[index - 1].range) : 0,
                next: index + 1 < matches.count ? matches[index + 1].range.location : whole.length)
            if let had = found.firstIndex(where: { $0.url == url }) { found[had].about = found[had].about ?? said } else { found.append((url, said)) }
        }
        return found
    }

    /// The link's own text in Markdown, or else the words before it on its line, after it, or on the line above.
    /// `last` is where the link before it ends, `next` where the one after it starts. The phones have the same rules.
    private static func about(_ text: NSString, _ start: Int, _ end: Int, last: Int, next: Int) -> String? {
        let line = text.lineRange(for: NSRange(location: start, length: 0))
        let before = text.substring(with: NSRange(location: max(line.location, last), length: start - max(line.location, last)))
        if let label = before.firstMatch(of: #/\[([^\[\]]+)\]\(<?$/#)?.1, !label.contains("://"), let words = checked(String(label).replacing(#/\*+|`+|__|~~/#, with: "")) {
            return words
        }
        if let words = checked(clean(before, cell: { $0.last }, sentence: #/^.*(?:[.!?]\s+|[。！？]\s*)/#)) { return words }
        if next >= NSMaxRange(line) {
            let after = text.substring(with: NSRange(location: end, length: NSMaxRange(line) - end))
            if let said = after.firstMatch(of: #/^[)>\]*_`]*\s*[-–—:(|（：]\s*(.+)/#)?.1,
               let words = checked(clean(String(said), cell: { $0.first }, sentence: #/(?:[.!?](?:\s|$)|[。！？]).*$/#)) { return words }
        }
        let written = text.rangeOfCharacter(from: .whitespacesAndNewlines.inverted, options: .backwards, range: NSRange(location: 0, length: line.location))
        let above = written.location == NSNotFound ? ""
            : text.substring(with: text.lineRange(for: written)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard above.utf16.count <= 100, !above.contains("://"), !above.contains(#/[.!?。！？]$/#) else { return nil }
        return checked(clean(above, cell: { $0.last }, sentence: #/^.*(?:[.!?]\s+|[。！？]\s*)/#))
    }

    /// Without Markdown's signs, of a table only the nearest cell, and of several sentences only the nearest.
    private static func clean(_ text: String, cell: ([Substring]) -> Substring?, sentence: Regex<Substring>) -> String {
        let cells = text.replacing(#/\*+|`+|__|~~/#, with: "").split(separator: "|").filter { $0.contains(#/\S/#) }
        var words = String(cell(cells) ?? "")
        words.replace(#/^\s*(?:(?:[-+•>]|#{1,6}|\d+[.)]|\[[ xX]\])\s+)*/#, with: "")
        words = trim(words)
        words.replace(sentence, with: "")
        words = trim(words)
        while let filler = words.firstMatch(of: #/(?i)(?:^|\s)(?:see|look|check|open|visit|here|this|is|are|at|via|on|and|or|link|url)$/#) {
            words.removeSubrange(filler.range)
            words = trim(words)
        }
        return words
    }

    private static func trim(_ text: String) -> String {
        var words = text.replacing(#/^[\s)\]}>,.;:·、，：–—-]+/#, with: "")
        words.replace(#/[\s(\[{<,.;:·、，：（–—-]+$/#, with: "")
        while words.hasSuffix(")"), !words.contains("(") { words.removeLast() }
        return words
    }

    private static func checked(_ words: String) -> String? {
        guard words.contains(#/[\p{L}\p{N}]/#) else { return nil }
        return String(words.replacing(#/\s+/#, with: " ").trimmingCharacters(in: .whitespaces).prefix(200))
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
