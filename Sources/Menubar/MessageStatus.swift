import AstationRemote
import AtemClient
import Foundation

/// A task asks for a result, a message doesn't.
typealias MessageKind = ItemKind

/// The one lifecycle messages and tasks share (Atem's messages-and-tasks contract, section 5). The statuses, the
/// reasons beside them (section 6) and what they mean for an item are the shared core's, as the hosts read them.
typealias MessageStatus = ItemStatus

extension ItemStatus {
    /// "Delivered": the wire name, with a capital.
    var label: String {
        let name = itemStatusInfo(status: self).name
        return name.prefix(1).uppercased() + name.dropFirst()
    }
}

/// What the owner can do to an item.
enum MessageAction: Equatable {
    case cancel, tryAgain, resume, markDone

    var title: String {
        switch self {
        case .cancel: return "Cancel"
        case .tryAgain: return "Try Again"
        case .resume: return "Resume"
        case .markDone: return "Mark Done"
        }
    }

    /// Try Again and Resume are the same request.
    func request(_ id: String, requestID: String = UUID().uuidString.lowercased()) -> WorkRequest {
        switch self {
        case .cancel: return .cancel(taskID: id)
        case .tryAgain, .resume: return .resume(taskID: id, requestID: requestID)
        case .markDone: return .done(taskID: id, requestID: requestID)
        }
    }
}

/// `work_cancel {task_id}`, `work_resume {task_id, request_id}` and `work_done {task_id, request_id}` (sections
/// 9 and 10). `work_cancel` takes a message's ID too.
enum WorkRequest: Equatable {
    case cancel(taskID: String)
    case resume(taskID: String, requestID: String)
    case done(taskID: String, requestID: String)
}

/// One item on one target, as a host lists it in `activity_list` (section 12). An entry holds no text, context
/// or answer, and an item sent to several hosts is one entry for each.
struct ActivityEntry: Equatable {
    enum Tone: Equatable { case plain, waiting, bad, good }

    /// The listing host's own sequence: the cursor its pages go by.
    let seq: UInt64
    let id: String
    let kind: MessageKind
    /// The sender as a principal: `host:<host_id>`, `member:<device_id>`, `service:<id>` or `browser:<grant_id>`.
    let from: String
    /// The target host's ID; nil when the item is for the people in Astation.
    let host: String?
    let status: MessageStatus
    /// The reason as the shared core reads it beside the status.
    var reason: ItemReason?
    /// The target host's counter for the item; 0 before its first receipt.
    let n: UInt64
    let createdAt: Date
    /// The item's group; nil for an item with none.
    var group: String? = nil
    /// The agents the item reached on its target host.
    var sessions: [String] = []
    /// The schedule it is a run of.
    var schedule: String? = nil

    /// The row an entry belongs to: its item on its target.
    var row: String { "\(id) \(host ?? "astation")" }

    /// A message ends at Consumed. Completed and Cancelled end either kind.
    var isFinal: Bool { itemFinished(kind: kind, status: status) }

    /// "Delivered · agent not ready"
    var line: String { reason.map { "\(status.label) · \($0.text)" } ?? status.label }

    /// The ID as a row shows it. A host's `atem message` commands take 8 or more of an ID's first characters.
    var shortID: String { String(id.prefix(8)) }

    /// "Truck → Genie", with `name` giving a principal's name.
    func route(name: (String) -> String) -> String {
        "\(name(from)) → \(host.map { name("host:" + $0) } ?? "Astation")"
    }

    /// The reason as a row shows it: `<host> is offline` names the host.
    func shownReason(name: (String) -> String) -> String? {
        guard let reason, reason.kind == .hostOffline, let host = reason.host else { return reason?.text }
        return name("host:" + host) + " is offline"
    }

    /// The steps the status bar draws: a message's four, or a task's six with Paused in Working's place while
    /// it is paused. None for a cancelled item, whose entry doesn't say where it stopped.
    var steps: [MessageStatus] {
        guard status != .cancelled else { return [] }
        let shared: [MessageStatus] = [.sent, .relayed, .delivered, .consumed]
        return kind == .message ? shared : shared + [status == .paused ? .paused : .working, .completed]
    }

    /// Where the item is in `steps`.
    var current: Int? { steps.firstIndex(of: status) }

    var tone: Tone {
        switch status {
        case .cancelled: return .bad
        case .completed: return .good
        case .consumed where kind == .message: return .good
        case .paused: return reason?.kind == .failed ? .bad : .waiting
        default: return reason == nil ? .plain : .waiting
        }
    }

    /// Cancel until Consumed for a message and until Completed for a task. A task Paused with its turn over
    /// waits for a decision: Try Again when it failed, otherwise Resume or Mark Done. Paused with its turn alive,
    /// it waits for an answer in the agent's chat and goes on by itself.
    var actions: [MessageAction] {
        guard !isFinal else { return [] }
        guard let reason, reason.turnOver == true else { return [.cancel] }
        return reason.kind == .failed ? [.tryAgain, .cancel] : [.resume, .markDone, .cancel]
    }

    /// A task Paused with its turn over goes on only when a person decides.
    var needsDecision: Bool { kind == .task && status == .paused && reason?.turnOver == true }

    /// Whether this entry replaces `listed`, the same row as an earlier read or another host gave it
    /// (`ItemStatus.replaces`). At the same `n` and status only the host that listed the row has something newer, its
    /// reason: `itsHostsLater` says this entry is that host's, with a later `seq`.
    func replaces(_ listed: ActivityEntry, itsHostsLater: Bool = false) -> Bool {
        guard row == listed.row, kind == listed.kind else { return false }
        return status.replaces(listed.status, n: n, heldN: listed.n) ?? itsHostsLater
    }
}

extension ActivityEntry {
    /// An entry as the shared core read it from a host's page or its `activity_changed`.
    init(_ entry: AtemClient.ActivityEntry) {
        var host: String?, sessions: [String] = []
        if case .host(let id, let reached) = entry.to { (host, sessions) = (id, reached) }
        self.init(seq: entry.seq, id: entry.id, kind: entry.kind, from: entry.from.sender, host: host, status: entry.status,
            reason: entry.reason, n: entry.n, createdAt: Date(timeIntervalSince1970: TimeInterval(entry.createdAt) / 1000),
            group: entry.groupId, sessions: sessions, schedule: entry.scheduleId)
    }
}

/// What a host answers to `activity_list {after}`: at most 64 entries in ascending `seq`.
struct ActivityAnswer: Equatable {
    var entries: [ActivityEntry]
    /// The next page's `after`.
    var next: UInt64
    var more: Bool
}

extension ActivityAnswer {
    init(_ page: ActivityPage) {
        self.init(entries: page.entries.map(ActivityEntry.init), next: page.next, more: page.more)
    }
}

enum ActivityReadError: Error {
    /// `stale_target`: `after` is beyond the host's last `seq`, so the read starts again from 0.
    case staleTarget
}

/// Why a read or a decision didn't go through, as its alert says it.
enum ActivityFailure: LocalizedError, Equatable {
    case notSent, noAnswer, refused(String), tooLarge

    init(_ error: RemoteHostReadError) {
        switch error {
        case .unavailable: self = .notSent
        case .disconnected, .timedOut: self = .noAnswer
        case .refused(let code): self = .refused(code)
        case .tooLarge: self = .tooLarge
        }
    }

    var errorDescription: String? {
        switch self {
        case .notSent: return "The request wasn’t sent. Try again."
        case .noAnswer: return "The host didn’t answer. Try again."
        case .refused(let code): return "Atem refused the request (\(code))."
        case .tooLarge: return "This task is too large. Shorten it and try again."
        }
    }
}

/// How the Activity list reads and acts. Each host lists its own items, sent and received, so either host of a
/// pair answers for an item, and Station keeps nothing.
struct ActivityReading {
    /// `activity_list {after}` on one host's channel, for every group: a channel's latest list decides which
    /// changes the host pushes on it, and the group pages and the Agents window share the channel. `after` is
    /// the `seq` of the last entry read from that host, 0 at first.
    var list: (_ host: String, _ after: UInt64) async throws -> ActivityAnswer
    /// A decision on the entry's item.
    var send: (_ request: WorkRequest, _ entry: ActivityEntry) async throws -> Void
}

/// Connects to a host this Mac has no channel to. `CancellationError` when the owner declined.
typealias ActivityConnect = @MainActor (_ host: String, _ owner: OwnerConfirmation) async throws -> Void

extension ActivityReading {
    /// Reads and decides over the hosts' channels. `items` gives a host's ready channel, nil while this Mac has
    /// none.
    static func hosts(_ items: @escaping @MainActor (_ host: String) -> RemoteHostItems?) -> ActivityReading {
        ActivityReading(
            list: { @MainActor host, after in
                guard let channel = items(host) else { throw ActivityFailure.notSent }
                let page: ActivityPage = try await withCheckedThrowingContinuation { reply in
                    channel.list(group: nil, after: after) { answer in
                        reply.resume(with: answer.mapError { error -> Error in
                            error == .refused("stale_target") ? ActivityReadError.staleTarget : ActivityFailure(error)
                        })
                    }
                }
                // A read cancelled meanwhile says nothing, and its cursor stays where it was.
                try Task.checkCancellation()
                return ActivityAnswer(page)
            },
            send: { @MainActor request, entry in
                // The target host acts at once. Without its channel the sending host passes the decision on
                // (section 9).
                let sender = entry.from.hasPrefix("host:") ? String(entry.from.dropFirst("host:".count)) : nil
                guard let channel = entry.host.flatMap(items) ?? sender.flatMap(items) else { throw ActivityFailure.notSent }
                let _: ItemInfo = try await withCheckedThrowingContinuation { reply in
                    let answer: RemoteHostItems.Answer<ItemInfo> = { reply.resume(with: $0.mapError(ActivityFailure.init)) }
                    switch request {
                    case .cancel(let id): channel.cancel(id: id, completion: answer)
                    case .resume(let id, let requestID): channel.resume(taskID: id, requestID: requestID, completion: answer)
                    case .done(let id, let requestID): channel.done(taskID: id, requestID: requestID, completion: answer)
                    }
                }
            })
    }
}

/// A group's messages and tasks, newest first, with one row for an item on each of its targets.
struct ActivityList: Equatable {
    private(set) var entries: [ActivityEntry] = []
    /// The host each row's entry came from, and its `seq` there.
    private var listed: [String: Listing] = [:]

    private struct Listing: Equatable {
        let host: String
        let seq: UInt64
    }

    /// An entry as `host` lists it: a new row, or a listed row's newer state.
    mutating func take(_ entry: ActivityEntry, from host: String) {
        if let index = entries.firstIndex(where: { $0.row == entry.row }) {
            let later = listed[entry.row].map { $0.host == host && entry.seq > $0.seq } ?? false
            guard entry.replaces(entries[index], itsHostsLater: later) else { return }
            var entry = entry
            // A host may name no agent for a task none took.
            if entry.sessions.isEmpty { entry.sessions = entries[index].sessions }
            entries[index] = entry
        } else {
            entries.append(entry)
            entries.sort { $0.createdAt != $1.createdAt ? $0.createdAt > $1.createdAt : $0.row < $1.row }
        }
        listed[entry.row] = Listing(host: host, seq: entry.seq)
    }

    /// `host` counts its `seq` from the start again, so what it lists next is later than what it listed before.
    mutating func restart(_ host: String) {
        for (row, listing) in listed where listing.host == host { listed[row] = Listing(host: host, seq: 0) }
    }
}

/// The Activity list of one group, or of every one: what the hosts list, and the owner's decisions on their way.
@MainActor
final class ActivityModel: ObservableObject {
    static let unread = "Couldn’t read this group’s messages and tasks."

    /// nil for the items of every group, and of none.
    let group: String?
    /// The hosts to read.
    var hosts: [String]
    private let reading: ActivityReading
    private let connect: ActivityConnect
    /// `open()` is still connecting, so nothing read so far doesn't mean that nothing can be.
    private var connecting = false
    @Published private(set) var list = ActivityList()
    /// The texts of the tasks sent from this Mac in this run, by task ID. No entry has one, and they aren't saved.
    private(set) var words: [String: String] = [:]
    /// A host has answered, or the group has none to ask.
    @Published private(set) var read = false
    /// No host could be read.
    @Published private(set) var unread = false
    /// Rows with a decision on its way.
    @Published private(set) var acting: Set<String> = []
    /// A decision that didn't go through: its title, and why.
    @Published var failure: (title: String, text: String)?
    /// The `seq` each host has been read up to.
    private var cursors: [String: UInt64] = [:]
    /// Hosts whose paged read reached its last page. Only their pushed entries move the cursor.
    private var caughtUp: Set<String> = []
    /// The read in flight. A later `load()` waits for it and then reads on, so reads never overlap and one that
    /// was cancelled doesn't keep the next from running.
    private var loading: Task<Void, Never>?

    init(group: String?, hosts: [String], reading: ActivityReading, connect: @escaping ActivityConnect = { _, _ in }) {
        self.group = group
        self.hosts = hosts
        self.reading = reading
        self.connect = connect
    }

    /// The owner opened the list, or asked for it again: what the connected hosts have at once, then the others',
    /// with one confirmation for them all. No further host is asked for once the owner declines.
    func open() async {
        connecting = true
        unread = false
        await load()
        let owner = OwnerConfirmation()
        for host in hosts {
            guard !Task.isCancelled else { return }
            do { try await connect(host, owner) }
            catch is CancellationError { break }
            catch {}
        }
        guard !Task.isCancelled else { return }
        connecting = false
        await load()
    }

    /// Reads each host on from its cursor: everything at first, and what changed since when this Mac attaches
    /// to a host again.
    func load() async {
        let earlier = loading
        let task = Task {
            await earlier?.value
            await readHosts()
        }
        loading = task
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    /// Another account's: nothing read so far is this one's.
    func clear() {
        loading?.cancel()
        (hosts, cursors, caughtUp) = ([], [:], [])
        (list, words, read, unread) = (ActivityList(), [:], false, false)
    }

    /// A cancelled read says nothing: the list stays as it is, for the next one.
    private func readHosts() async {
        if hosts.isEmpty { read = true }
        for host in hosts {
            do {
                try await read(host)
            } catch ActivityReadError.staleTarget {
                cursors[host] = 0
                list.restart(host)
                try? await read(host)
            } catch is CancellationError {
                return
            } catch {}
        }
        unread = !read && !connecting
    }

    /// Pages are in ascending `seq`, so the newest items are on the last one: the read goes on to the end.
    private func read(_ host: String) async throws {
        caughtUp.remove(host)
        while true {
            let after = cursors[host] ?? 0
            let answer = try await reading.list(host, after)
            read = true
            answer.entries.filter(admits).forEach { list.take($0, from: host) }
            cursors[host] = max(after, answer.next)
            guard answer.more else {
                caughtUp.insert(host)
                return
            }
            // A cursor that doesn't move would read the same page again.
            guard answer.next > after else { return }
        }
    }

    private func admits(_ entry: ActivityEntry) -> Bool { group == nil || entry.group == group }

    /// `activity_changed {entry}` from a host this Mac is attached to. It moves the cursor only once the paged
    /// read of that host has caught up: before, the entries between the last page and this one are still unread.
    /// An entry of another group, or from a host that isn't this group's, is not this list's.
    func take(_ entry: ActivityEntry, from host: String) {
        guard admits(entry), hosts.contains(host) else { return }
        list.take(entry, from: host)
        if caughtUp.contains(host) { cursors[host] = max(cursors[host] ?? 0, entry.seq) }
    }

    /// A task this Mac just gave an agent of `host`, until that host lists it.
    func sent(_ entry: ActivityEntry, words: String, to host: String) {
        guard hosts.contains(host) else { return }
        self.words[entry.id] = words
        take(entry, from: host)
    }

    func perform(_ action: MessageAction, on entry: ActivityEntry) async {
        guard entry.actions.contains(action), acting.insert(entry.row).inserted else { return }
        defer { acting.remove(entry.row) }
        do {
            try await reading.send(action.request(entry.id), entry)
        } catch is CancellationError {
        } catch {
            failure = ("Couldn’t \(action.title)", error.localizedDescription)
        }
    }
}
