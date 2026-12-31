import AstationRemote
import AtemClient
import Combine
import Foundation

/// The open channel to a host, as its commands use it.
@MainActor
protocol AtemSessionCommandLink: AnyObject {
    func commandsOnRequest() throws -> any CommandRequestProtocol
    func commandRunRequest(session: String, text: String) throws -> any CommandRequestProtocol
    func chatCommandRequest(session: String, text: String) throws -> any CommandRequestProtocol
    /// The sent request's ID.
    func perform(_ operation: RemoteAgentOperation) throws -> String
}

/// The shell commands of one host's sessions: the switch, the runs with their output, what is typed, and the owner's yes to
/// a `!` command of an agent's chat. Kept over a new connection and in memory only: no command, no output and nothing typed
/// goes to the disk, the log or the Station.
@MainActor
final class AtemSessionCommands: ObservableObject {
    /// What the owner reads before Touch ID or Face ID. It has the text that is signed, not the one in the box.
    struct Question: Identifiable {
        let id = UUID()
        fileprivate let statement: CommandStatement
        fileprivate var asked: AskedInChat?
        /// nil: turn commands on.
        var run: CommandRunStatement? { statement.run }
        /// It is for the agent's chat, and not for the CMD tab.
        var isInChat: Bool { asked != nil }
        /// What the agent does with a command of its chat.
        var agentsPart: String? {
            asked.map { $0.chat.provider == "codex" ? "Codex runs it. It keeps the output for your next message." : "\($0.chat.agent) runs it and reads the output." }
        }

        /// The start of the command, for the system's own window.
        var start: String {
            let text = (run?.text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return text.count > 60 ? text.prefix(60) + "…" : text
        }

        /// Under a command that doesn't fit. It counts the command's own lines, not the wrapped ones.
        var length: String {
            let text = run?.text ?? "", breaks = text.utf8.count { $0 == 10 }, lines = text.hasSuffix("\n") ? breaks : breaks + 1
            return "\(lines) \(lines == 1 ? "line" : "lines"). Scroll to read all of it."
        }

        /// The same but for its age and ID. Byte by byte, since Swift takes two spellings of an accent for one.
        fileprivate func fits(_ other: CommandStatement) -> Bool {
            func parts(_ statement: CommandStatement) -> [Data?] {
                [statement.account, statement.signer, statement.hostId, statement.channelId, statement.run?.sessionId,
                 statement.run?.processGen, statement.run?.text].map { $0.map { Data($0.utf8) } }
            }
            return parts(statement) == parts(other)
        }
    }

    /// The chat a `!` command is for, as the app has it now.
    struct Chat {
        let target: AtemSessionTarget
        /// nil: its host is away.
        let client: AtemSessionClient?
        let sender: ChatFileSender
        /// The host's name.
        let host: String
        /// An Atem task runs in the agent.
        var hasTask = false

        fileprivate var provider: String { client?.registry[target.session_id]?.provider ?? "" }
        var agent: String { ["claude": "Claude", "codex": "Codex"][provider] ?? (provider.isEmpty ? "the agent" : provider) }
    }
    enum ChatOutcome: Equatable {
        /// It is a message of the chat now.
        case sent
        /// The owner said no.
        case cancelled
        /// Nothing was sent, and why.
        case refused(String)
    }
    fileprivate struct AskedInChat {
        let chat: Chat
        /// The message that is tried again.
        let again: String?
        let done: (ChatOutcome) -> Void

        @MainActor func end(_ outcome: ChatOutcome) {
            if let again, case .refused(let why) = outcome { chat.sender.notRun(again, why) }
            done(outcome)
        }
    }

    struct Run: Identifiable, Equatable {
        fileprivate(set) var info: CommandRun
        fileprivate(set) var output = AtemCommandOutput()
        /// When `info` came, by this device's own clock.
        fileprivate var heardAt: TimeInterval
        fileprivate(set) var isStopping = false
        /// The host had nothing more to read. Its next word on this run may bring more.
        fileprivate var isAtEnd = false

        var id: String { info.runId }
        var isRunning: Bool { info.state == .running }
        var isFailed: Bool { info.state == .exited && info.exitCode != 0 }
        /// All there is of it so far is here.
        var isRead: Bool { output.next >= info.size || isAtEnd }

        /// It counts on from what the host said, since the two clocks may differ.
        func state(at now: TimeInterval) -> String {
            let took = isRunning ? info.elapsedMs + UInt64(max(0, now - heardAt) * 1000) : info.elapsedMs
            let time = String(format: "%d:%02d", took / 60_000, took / 1000 % 60)
            switch info.state {
            case .running: return "Running · \(time)"
            case .exited: return info.exitCode == 0 ? "Done · \(time)" : "Exit \(info.exitCode ?? 1) · \(time)"
            case .stopped: return "Stopped · \(time)"
            case .timedOut: return "Stopped after 30 minutes"
            case .failed: return "Couldn’t start"
            }
        }
    }

    /// One session's CMD tab.
    struct Page {
        var draft = "" { didSet { if draft != oldValue { note = nil } } }
        fileprivate(set) var runs: [Run] = []
        /// Why the last command didn't run.
        fileprivate(set) var note: String?
        /// The host's list came on this connection.
        fileprivate(set) var isListed = false
        /// Why it doesn't come.
        fileprivate(set) var refusal: String?
        /// The command on its way. Its text stays in the box until the host has it.
        fileprivate(set) var sent: Sent?
        var isRunning: Bool { runs.contains(where: \.isRunning) }
    }
    struct Sent {
        let id: String
        fileprivate let connection: UUID
        fileprivate let runtime: String
    }

    private enum Pending: Equatable {
        case set, open(String?), run(String, String), stop(String, String), read(String, String, from: UInt64)
    }

    static let maximumRuns = 20

    /// The switch as the host last said it, kept while it connects again. nil: it runs no commands for this device.
    @Published private(set) var on: Bool?
    /// The host said it on this connection.
    @Published private(set) var isReady = false
    /// This device may turn the switch.
    @Published private(set) var manages = false
    /// The switch's change is on its way.
    @Published private(set) var isChanging = false
    /// Why the switch didn't change.
    @Published private(set) var switchNote: String? {
        // It has no agent that could have been started again.
        didSet { if switchNote == Self.startedAgain { switchNote = Self.lostNow } }
    }
    @Published private(set) var question: Question?
    /// The system's window is open.
    @Published private(set) var isConfirming = false
    @Published private var pages: [String: Page] = [:]

    private weak var link: AtemSessionCommandLink?
    private var isOffered = false
    private var connection = UUID()
    private var runtime = ""
    private var pending: [String: Pending] = [:]
    /// The session on the screen, and the one the host was asked for.
    private var shown: String?
    private var opened: String?
    /// Runs whose card is or was on the screen.
    private var seen: Set<String> = []
    private let sign: (SignRequest, Question) async throws -> Data
    private let now: () -> TimeInterval

    /// `sign` asks the owner afresh each time, and throws `CancellationError` when the answer is no.
    init(now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         sign: @escaping (SignRequest, Question) async throws -> Data) {
        (self.now, self.sign) = (now, sign)
    }

    // MARK: The connection

    /// A new channel is ready. `offered`: the host runs commands and this device may control it, so it says next whether
    /// they are on.
    func connected(_ link: AtemSessionCommandLink, runtime: String, offered: Bool, manages: Bool) {
        disconnected()
        self.link = link
        self.runtime = runtime
        self.manages = manages
        isOffered = offered
        connection = UUID()
        guard offered else { on = nil; return }
        // The host ends this device's older connections when it reads this. What they sent and it doesn't know by then never
        // ran, so it goes out before anything asks for receipts.
        if let id = try? link.perform(.commandOpen(session: nil)) { pending[id] = .open(nil) }
    }

    /// `old`: only if it is still the one in use.
    func disconnected(_ old: AtemSessionCommandLink? = nil) {
        guard old == nil || old === link else { return }
        link = nil
        opened = nil
        pending = [:]
        isReady = false
        if let question { end(question, question.run == nil ? Self.lostNow : Self.lost) }
        if isChanging { isChanging = false; switchNote = Self.lostNow }
        for id in pages.keys {
            pages[id]?.isListed = false
            for index in pages[id]!.runs.indices { pages[id]!.runs[index].isStopping = false }
        }
    }

    /// Reads a `session` message of the commands; false: it isn't one.
    func receive(op: String?, json: String) -> Bool {
        guard ["commands", "command", "command_runs", "command_text"].contains(op) else { return false }
        if let message = try? commandMessageRead(messageJson: json) { receive(message) }
        return true
    }

    func receive(_ message: CommandMessage) {
        switch message {
        case .commands(let re, let on):
            if let re, pending.removeValue(forKey: re) == .set { isChanging = false }
            guard link != nil else { return }
            (self.on, isReady) = (on, true)
            if let question, on == (question.run == nil) {
                self.question = nil
                question.asked?.end(.refused(Self.reason("", "commands are off on this host")))
            }
            if !on {
                opened = nil
                for id in pages.keys { pages[id]?.isListed = false }
            }
            open()
        case .command(let re, let session, let run):
            if let re { pending[re] = nil }
            take(run, session)
        case .commandRuns(let re, let session, let runs):
            guard pending.removeValue(forKey: re) == .open(session), let session, session == opened else { return }
            list(runs, session)
        case .commandText(let re, let id, let from, let text, let next):
            guard case .read(let session, id, let asked)? = pending.removeValue(forKey: re) else { return }
            change(id, session) { run in
                if next > asked { run.output.add(text, from: from, next: next) }
                run.isAtEnd = text.isEmpty || next <= asked
            }
            read(id, session)
        }
    }

    /// The host refused one of the requests sent here; false: it wasn't one.
    func refused(re: String, code: String, detail: String?) -> Bool {
        guard let request = pending.removeValue(forKey: re) else { return false }
        let why = Self.reason(code, detail)
        switch request {
        case .set: (isChanging, switchNote) = (false, why)
        case .open(let session?):
            if let sent = pages[session]?.sent, sent.connection != connection { pages[session]?.sent = nil }
            pages[session]?.refusal = why
        case .open(nil): break
        case .run(let session, let id) where pages[session]?.sent?.id == id:
            pages[session]?.sent = nil
            pages[session]?.note = why
        case .run: break
        case .stop(let session, let id):
            change(id, session) { $0.isStopping = false }
            pages[session]?.note = why
        case .read(let session, let id, _): change(id, session) { $0.isAtEnd = true }
        }
        return true
    }

    /// The account is signed out, or another one is signed in.
    func forget() {
        disconnected()
        (on, manages, switchNote, pages, seen, shown) = (nil, false, nil, [:], [], nil)
    }

    // MARK: The switch

    func askToTurnOn() {
        guard isReady, on == false, manages, !isChanging, question == nil, let link else { return }
        switchNote = nil
        do { question = Question(statement: try link.commandsOnRequest().statement()) } catch { switchNote = Self.reason(error) }
    }

    func turnOff() {
        guard isReady, on == true, manages, !isChanging, let link else { return }
        switchNote = nil
        do {
            pending[try link.perform(.commandsSet(on: nil))] = .set
            isChanging = true
        } catch { switchNote = Self.reason(error) }
    }

    // MARK: Running

    func page(_ session: String) -> Page { pages[session] ?? Page() }

    func type(_ text: String, _ session: String) {
        guard pages[session]?.sent == nil else { return }
        pages[session, default: Page()].draft = text
    }

    /// The session's tab is on the screen, until it is hidden.
    func show(_ session: String) {
        shown = session
        if pages[session] == nil { pages[session] = Page() }
        open()
    }

    func hide(_ session: String) {
        guard shown == session else { return }
        shown = nil
        guard opened != nil else { return }
        opened = nil
        pages[session]?.isListed = false
        if let id = try? link?.perform(.commandOpen(session: nil)) { pending[id] = .open(nil) }
    }

    func canRun(_ session: String) -> Bool {
        let page = page(session)
        return isReady && on == true && page.isListed && page.sent == nil && !page.isRunning && question == nil
            && page.draft.contains { !$0.isWhitespace } && Self.problem(page.draft) == nil
    }

    /// Other spaces, as a paste may have them, are no problem: Run makes ordinary ones of them.
    private static func problem(_ text: String) -> CommandTextProblem? {
        let problem = commandTextProblem(text: text)
        return problem == .otherSpace ? nil : problem
    }

    private static func plain(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.map { $0.properties.generalCategory == .spaceSeparator ? " " : $0 }))
    }

    /// The line under the box: why Run is off, or why the last command didn't run.
    func hint(_ session: String, host: String) -> String? {
        let page = page(session)
        if !isReady { return "Not connected to \(host)." }
        if let why = page.refusal ?? page.note { return why }
        if page.isRunning { return "One command runs at a time." }
        return page.draft.isEmpty ? nil : Self.problem(page.draft).flatMap(Self.reason)
    }

    /// Asks the owner to confirm what is in the box.
    func askToRun(_ session: String) {
        guard canRun(session), let link else { return }
        let draft = page(session).draft
        if commandTextProblem(text: draft) == .otherSpace {
            pages[session]?.draft = Self.plain(draft)
            guard canRun(session) else { return }
        }
        do {
            let statement = try link.commandRunRequest(session: session, text: page(session).draft).statement()
            guard statement.run != nil else { throw RemoteChannelError.invalidInput }
            question = Question(statement: statement)
        } catch { pages[session]?.note = Self.reason(error) }
    }

    func cancelQuestion() {
        guard !isConfirming, let question else { return }
        self.question = nil
        question.asked?.end(.cancelled)
    }

    /// The question is over. `why`: nothing was sent.
    private func end(_ asked: Question, _ why: String?) {
        question = nil
        if let chat = asked.asked { chat.end(why.map(ChatOutcome.refused) ?? .cancelled) }
        else if let run = asked.run { pages[run.sessionId]?.note = why }
        else { switchNote = why }
    }

    /// Touch ID or Face ID, and then the signed statement goes to the host. A no sends nothing. The host takes a statement
    /// for five minutes, and the owner may have read for longer: a new one is signed, when it says what the owner read.
    func confirm(_ asked: Question) async {
        guard !isConfirming, question?.id == asked.id else { return }
        isConfirming = true
        do {
            let ready = try prepared(asked)
            guard asked.fits(ready.statement) else { throw asked.run == nil ? RemoteChannelError.staleLink : AnotherProcess() }
            let signature = try await sign(ready.request, asked)
            isConfirming = false
            // Its statement fits the connection it was made for and no other.
            guard question?.id == asked.id else { return }
            try ready.send(signature)
            question = nil
            if let chat = asked.asked { chat.end(.sent) }
            else if let run = asked.run { pages[run.sessionId]?.note = nil }
            else { switchNote = nil }
        } catch {
            isConfirming = false
            guard question?.id == asked.id else { return }
            end(asked, error is CancellationError ? nil : Self.reason(error, inChat: asked.isInChat))
        }
    }

    /// The statement that is signed, and what sends it then.
    private func prepared(_ asked: Question) throws -> (statement: CommandStatement, request: SignRequest, send: (Data) throws -> Void) {
        guard let link else { throw RemoteChannelError.notReady }
        if let chat = asked.asked, let text = asked.run?.text {
            let target = chat.chat.target, request = try link.chatCommandRequest(session: target.session_id, text: text)
            let statement = request.statement()
            return (statement, request.signRequest(), { signature in
                let signed = try request.finish(signature: signature)
                guard let client = chat.chat.client, chat.chat.sender.run(text, signed, request: statement.runId, to: target, through: client, again: chat.again)
                else { throw NotTaken() }
            })
        }
        let request = try asked.run.map { try link.commandRunRequest(session: $0.sessionId, text: $0.text) } ?? link.commandsOnRequest()
        let statement = request.statement()
        return (statement, request.signRequest(), { [self] signature in
            let signed = try request.finish(signature: signature)
            if let run = statement.run {
                pending[try link.perform(.commandRun(signed))] = .run(run.sessionId, statement.runId)
                pages[run.sessionId]?.sent = Sent(id: statement.runId, connection: connection, runtime: runtime)
            } else {
                pending[try link.perform(.commandsSet(on: signed))] = .set
                isChanging = true
            }
        })
    }

    func stop(_ run: String, _ session: String) {
        guard isReady, let link, let known = pages[session]?.runs.first(where: { $0.id == run }), known.isRunning, !known.isStopping else { return }
        do {
            pending[try link.perform(.commandStop(session: session, run: run))] = .stop(session, run)
            change(run, session) { $0.isStopping = true }
        } catch { pages[session]?.note = Self.reason(error) }
    }

    /// The run's card is on the screen, so its output is fetched.
    func appeared(_ run: String, _ session: String) {
        guard seen.insert(run).inserted else { return }
        read(run, session)
    }

    // MARK: A chat's `!` commands

    /// What a message box says without the blanks around it, when the host takes that for a shell command.
    nonisolated static func chatCommand(_ typed: String) -> String? {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        return isChatCommand(text: text) ? text : nil
    }

    /// Asks the owner to confirm `text` without the blanks around it. When it can't go, `done` hears why at once. While another
    /// device controls the agent, taking over comes first, on the message in the chat.
    func askInChat(_ text: String, hasFiles: Bool = false, in chat: Chat, again: String? = nil, done: @escaping (ChatOutcome) -> Void = { _ in }) {
        guard question == nil else { return }
        let text = Self.chatCommand(text) ?? text, asked = AskedInChat(chat: chat, again: again, done: done)
        // A discussion's message may have some.
        let hasFiles = hasFiles || chat.sender.messages(for: chat.target).contains { $0.id == again && !$0.files.isEmpty }
        if let why = problem(text, hasFiles: hasFiles, in: chat) { asked.end(.refused(why)); return }
        if let client = chat.client, let holder = client.registry[chat.target.session_id]?.controller,
           holder.controller_session != client.welcome?.controller_session, chat.sender.hold(text, for: chat.target, by: holder, again: again) {
            asked.end(.sent)
            return
        }
        do {
            guard let link else { throw RemoteChannelError.notReady }
            let statement = try link.chatCommandRequest(session: chat.target.session_id, text: Self.plain(text)).statement()
            guard statement.run != nil else { throw RemoteChannelError.invalidInput }
            question = Question(statement: statement, asked: asked)
        } catch { asked.end(.refused(Self.reason(error, inChat: true))) }
    }

    /// Why it can't go. The host looks again, in the same order.
    private func problem(_ text: String, hasFiles: Bool, in chat: Chat) -> String? {
        let away = "Not connected to \(chat.host)."
        guard let client = chat.client, client.hasRegistrySnapshot, link != nil else { return away }
        guard client.canReviewApprovals else { return Self.reason("", "needs control") }
        guard isOffered else { return Self.reason("", "host feature not available") }
        guard isReady, let on else { return away }
        guard on else {
            return "Commands are off on \(chat.host). " + (manages ? "Switch them on, on the host’s page." : "A manager can switch them on, on the host’s page.")
        }
        guard client.target(sessionId: chat.target.session_id, process: chat.target.process_gen) == chat.target,
              client.registry[chat.target.session_id]?.state == "running" else { return Self.reason("unknown_session", nil) }
        if !text.unicodeScalars.dropFirst().contains(where: { !$0.properties.isWhitespace }) { return Self.chatReason("", "a ! command is empty") }
        if text.utf8.contains(10) { return Self.chatReason("", "a command is one line") }
        if hasFiles { return Self.chatReason("", "a ! command takes no files") }
        if let why = Self.problem(text).flatMap(Self.reason) { return why }
        return takesOne(chat, client) ? nil : "A ! command runs only while \(chat.agent) is ready."
    }

    /// The agent is ready for one, as far as it is known here.
    private func takesOne(_ chat: Chat, _ client: AtemSessionClient) -> Bool {
        let target = chat.target, open = client.chatSnapshot(target)
        return client.registry[target.session_id]?.activity == "ready" && !chat.hasTask && open?.status?.menu != true
            && open?.status?.waiting == nil && open?.waiting.isEmpty != false
            // Codex asks some things without waiting for the answer.
            && !client.approvals.values.contains { $0.session_id == target.session_id && $0.process_gen == target.process_gen && !$0.isAsk }
            && !chat.sender.messages(for: target).contains { [.sending, .sent, .queued].contains($0.state) }
    }

    // MARK: The host's runs

    private func open() {
        guard isReady, on == true, let link, let shown, opened != shown else { return }
        pages[shown]?.refusal = nil
        do {
            pending[try link.perform(.commandOpen(session: shown))] = .open(shown)
            opened = shown
        } catch { pages[shown]?.refusal = Self.reason(error) }
    }

    /// The host's list is the truth. A command that was sent on an earlier connection and isn't in it never ran.
    private func list(_ list: [CommandRun], _ session: String) {
        var page = page(session)
        page.isListed = true
        page.runs = list.map { info in
            var run = page.runs.first { $0.id == info.runId } ?? Run(info: info, heardAt: 0)
            (run.info, run.heardAt, run.isAtEnd) = (info, now(), false)
            return run
        }
        if let sent = page.sent {
            if page.runs.contains(where: { $0.id == sent.id }) {
                page.sent = nil
                page.draft = ""
            } else if sent.connection != connection {
                page.sent = nil
                page.note = sent.runtime == runtime ? Self.lost : Self.restarted
            }
        }
        pages[session] = page
        for run in page.runs { read(run.id, session) }
    }

    private func take(_ info: CommandRun, _ session: String) {
        guard var page = pages[session] else { return }
        if let index = page.runs.firstIndex(where: { $0.id == info.runId }) {
            (page.runs[index].info, page.runs[index].heardAt, page.runs[index].isAtEnd) = (info, now(), false)
            if !page.runs[index].isRunning { page.runs[index].isStopping = false }
        } else {
            page.runs.append(Run(info: info, heardAt: now()))
            page.runs.removeFirst(max(0, page.runs.count - Self.maximumRuns))
        }
        if page.sent?.id == info.runId {
            page.sent = nil
            page.draft = ""
        }
        pages[session] = page
        read(info.runId, session)
    }

    private func change(_ id: String, _ session: String, _ body: (inout Run) -> Void) {
        guard let index = pages[session]?.runs.firstIndex(where: { $0.id == id }) else { return }
        body(&pages[session]!.runs[index])
    }

    /// Asks for the next part of a run's output, one at a time.
    private func read(_ id: String, _ session: String) {
        guard isReady, let link, seen.contains(id), let run = pages[session]?.runs.first(where: { $0.id == id }), !run.isRead,
              !pending.values.contains(where: { if case .read(session, id, _) = $0 { return true } else { return false } }),
              let sent = try? link.perform(.commandRead(session: session, run: id, from: run.output.next)) else { return }
        pending[sent] = .read(session, id, from: run.output.next)
    }

    // MARK: Words

    nonisolated static let lost = "The connection was lost before this ran."
    private static let lostNow = "The connection was lost. Try again."
    private static let restarted = "Atem was restarted, so it isn’t known whether this ran."
    private static let startedAgain = "The agent was started again. Try again."
    private struct AnotherProcess: Error {}
    private struct NotTaken: Error {}

    static func reason(_ problem: CommandTextProblem) -> String? {
        switch problem {
        case .empty, .otherSpace: return nil
        case .tooLong: return "This command is too long. It can have up to 16 KB."
        case .controlCharacter: return "This text has hidden control characters, so it can’t run."
        case .hiddenCharacter: return "This text has hidden characters, so it can’t run."
        case .blankAfterBackslash: return "There is a space after the \\ at the end of a line. Take it out."
        }
    }

    private static func reason(_ error: Error, inChat: Bool = false) -> String {
        if case .Request(let detail)? = error as? AtemError { return inChat ? chatReason("", detail) : reason("", detail) }
        if error is AnotherProcess { return startedAgain }
        return error is RemoteChannelError ? lostNow : reason("", nil)
    }

    /// The host's refusals, and the client's own before it sends anything.
    nonisolated static func reason(_ code: String, _ detail: String?) -> String {
        switch (code, detail) {
        case (_, "commands are off on this host"?): return "Commands are off on this host."
        case (_, "needs control"?), (_, "only the owner's devices"?): return "This device can’t control this host."
        case (_, "needs manage"?): return "Only a manager can turn this on."
        case (_, "the signature doesn't fit"?): return "The signature didn’t fit. Try again."
        case (_, "not attached"?): return lostNow
        case (_, "host feature not available"?): return "This host can’t run commands."
        case ("unknown_session", _), ("session_closed", _), (_, "unknown session"?): return "This agent has stopped."
        case ("busy", _): return "One command runs already."
        case (_, "confirmed too long ago"?): return "That took too long. Run it again."
        case ("stale_target", _) where detail != "its time doesn't fit": return startedAgain
        default: return "This didn’t work. Try again."
        }
    }

    /// The same for a `!` command of a chat.
    nonisolated static func chatReason(_ code: String, _ detail: String?) -> String {
        switch (code, detail) {
        case (_, "a ! command needs all five permissions"?): return "This needs all five permissions."
        case (_, "a ! command needs its confirmation"?): return "This needs your confirmation. Try again."
        case (_, "a ! command starts with the !"?): return "A ! command starts with the !."
        case (_, "a ! command is empty"?): return "Write a command after the !."
        case (_, "a command is one line"?): return "A ! command is one line."
        case (_, "a ! command takes no files"?): return "A ! command can’t have files."
        case (_, "a ! command never waits"?): return "A ! command never waits. Try again."
        case (_, "the agent is busy; wait for the current turn to finish"?): return "The agent is working. Try again when it is ready."
        case (_, "a task is running; send when it ends"?): return "A task is running. Try again when it ends."
        case (_, "an approval is waiting; answer it, then send"?): return "An approval comes first. Answer it, then try again."
        case (_, "the agent is asking a question in the terminal; answer it there, then send"?):
            return "A question in the terminal comes first. Answer it there, then try again."
        case (_, "a menu is open in the agent; close it, then send"?): return "The agent has a menu open. Close it, then try again."
        case (_, "the terminal has unsent input; finish or clear it there"?):
            return "Text is typed in the terminal. Send or clear it there, then try again."
        case (_, "other messages wait"?): return "Other messages wait. Try again when the agent has them."
        case ("busy", _): return "A ! command runs only while the agent is ready."
        default: return reason(code, detail)
        }
    }

    /// What Send to Agent puts in front of the message box's text, and the output as a file when both together are longer
    /// than a message may be.
    static func message(_ run: Run, before typed: String) -> (text: String, file: String?) {
        let whole = text(run) + "\n\n" + typed
        guard whole.utf8.count > maximumMessage else { return (whole, nil) }
        return ("$ \(run.info.text)\n\n" + typed, run.output.text)
    }
    static let maximumMessage = 32_768
    static let outputFile = "Command output.txt"

    /// The command and its output, as in a terminal.
    static func text(_ run: Run) -> String {
        let output = run.output.text
        return output.isEmpty ? "$ \(run.info.text)" : "$ \(run.info.text)\n" + (output.hasSuffix("\n") ? String(output.dropLast()) : output)
    }
}

/// A run's output as far as it is here. As on the host, a long one keeps its first and its last part.
struct AtemCommandOutput: Equatable {
    static let part = 131_072

    private(set) var head = ""
    /// The bytes that aren't here between `head` and `tail`.
    private(set) var leftOut: UInt64 = 0
    private(set) var tail = ""
    /// Where the next part begins, in bytes of the whole output.
    private(set) var next: UInt64 = 0

    mutating func add(_ text: String, from: UInt64, next: UInt64) {
        if from > self.next { leftOut += from - self.next }
        self.next = next
        if leftOut == 0, tail.isEmpty, head.utf8.count + text.utf8.count <= Self.part { head += text; return }
        tail += text
        // Cut now and then, not at each part.
        guard tail.utf8.count > Self.part * 2 else { return }
        var cut = tail.utf8.index(tail.endIndex, offsetBy: -Self.part)
        while cut.samePosition(in: tail.unicodeScalars) == nil { cut = tail.utf8.index(before: cut) }
        leftOut += UInt64(tail.utf8.distance(from: tail.startIndex, to: cut))
        tail = String(tail[cut...])
    }

    /// In the place of what was left out.
    var gap: String? {
        guard leftOut > 0 else { return nil }
        return "… \(Self.sizes.string(fromByteCount: Int64(leftOut))) left out …"
    }
    var text: String {
        guard let gap else { return head + tail }
        return head + (head.isEmpty || head.hasSuffix("\n") ? "" : "\n") + gap + "\n" + tail
    }

    private static let sizes: ByteCountFormatter = {
        let format = ByteCountFormatter()
        format.countStyle = .memory
        return format
    }()
}
