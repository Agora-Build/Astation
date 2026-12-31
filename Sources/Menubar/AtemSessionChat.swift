import Foundation

/// One ordered read subscription per target/attachment, shared by native
/// approval activity and the local API. Reading never acquires control.
final class AtemSessionChat {
    struct Snapshot: Encodable {
        let binding: AtemSessionBinding
        let chat_id: String
        var sequence: UInt64?
        var loaded = false
        var truncated = false
        var locally_truncated = false
        var oldest_retained: String?
        var holes: [AtemChatHole] = []
        var holes_more = false
        var page: AtemChatPage?
        var status: AgentChatStatus?
        /// The messages that wait on the host, in their order.
        var waiting: [AgentChatKept] = []
        var unavailable: [String] = []
        var error: String?
        var closed = false
        var reopens = 0
        var messages: [AgentChatWire] = []
    }
    struct HistoryReply: Encodable {
        let page_id: String
        var before: String?
        var pending = true
        var error: String?
        var page: AtemChatPage?
        var sequence: UInt64?
        var messages: [AgentChatWire] = []
    }
    private struct View {
        var snapshot: Snapshot
        var order: [String] = []
        var messages: [String: AgentChatWire] = [:]
        var sizes: [String: Int] = [:]
        var versions: [String: UInt64] = [:]
        var recoveredAfter: [String: String] = [:]
        var replies: [String: HistoryReply] = [:]
        var pageIDs: [String] = []
        var pageTimes: [String: TimeInterval] = [:]
        var pageBytes: [String: Int] = [:]
        var pageContent: [String: Int] = [:]
        var initial: [String] = []
        var initialBytes = 0
        var initialContent = 0
        var historyTimes: [TimeInterval] = []
        var openedAt: TimeInterval = 0
        var retryOpenAt: TimeInterval?
    }
    /// More than a host keeps for an agent.
    private static let mostWaiting = 64
    private var views: [String: View] = [:]
    private var requested: [String: TimeInterval] = [:]
    /// Chats behind the opened one. A host sends a page message by message, so together they would hold it up.
    private var waiting: [AtemSessionBinding] = []
    private var waitingSince: TimeInterval?
    private let send: (AgentChatWire) -> Bool
    private let now: () -> TimeInterval
    private let makeID: () -> String
    private let features: () -> Set<String>

    init(now: @escaping () -> TimeInterval, makeID: @escaping () -> String = { UUID().uuidString.lowercased() },
         features: @escaping () -> Set<String> = { AtemSessionWire.features },
         send: @escaping (AgentChatWire) -> Bool) {
        self.now = now; self.makeID = makeID; self.send = send; self.features = features
    }

    var activities: [AtemApprovalActivity] {
        views.values.flatMap { view in
            view.messages.values.compactMap { event -> AtemApprovalActivity? in
                guard event.role == "assistant", let id = event.messageId, let date = event.createdAt?.date,
                      let part = event.parts?.first(where: { $0.kind == "approval" && $0.state == "auto_allowed" }) else { return nil }
                return AtemApprovalActivity(target: view.snapshot.binding.target, messageID: id, createdAt: date, part: part)
            }
        }.sorted { $0.createdAt > $1.createdAt }.prefix(64).map { $0 }
    }

    func reset(sendClose: Bool = true) {
        if sendClose { for view in views.values { close(view.snapshot) } }
        views = [:]
        waiting = []; waitingSince = nil
    }

    func sync(_ bindings: [AtemSessionBinding]) {
        let ids = Set(bindings.map { $0.target.session_id })
        requested = requested.filter { ids.contains($0.key) }
        let bindings = Array(bindings.sorted {
            let lhs = requested[$0.target.session_id] ?? -1, rhs = requested[$1.target.session_id] ?? -1
            return lhs == rhs ? $0.target.session_id < $1.target.session_id : lhs > rhs
        }.prefix(8))
        for (id, view) in views where !bindings.contains(view.snapshot.binding) {
            close(view.snapshot); views.removeValue(forKey: id)
        }
        waiting = bindings; waitingSince = waitingSince ?? now()
        if let first = bindings.first, bindings.count == 1 || requested[first.target.session_id] != nil { open(first) }
    }

    /// One at a time, once the opened chat has its page, or after 10 seconds with none opened.
    private func openWaiting() {
        guard let next = waiting.first(where: { views[$0.target.session_id] == nil }),
              !views.values.contains(where: { !$0.snapshot.loaded && !$0.snapshot.closed }),
              !requested.isEmpty || now() - (waitingSince ?? now()) >= 10 else { return }
        open(next)
    }

    func requestView(_ binding: AtemSessionBinding, retryFailed: Bool = false) {
        requested[binding.target.session_id] = now()
        if let current = views[binding.target.session_id]?.snapshot, current.binding == binding {
            guard retryFailed && (current.closed || current.error != nil) else { return }
            close(current)
            views.removeValue(forKey: binding.target.session_id)
        }
        if views[binding.target.session_id] == nil, views.count >= 8,
           let oldest = views.keys.min(by: { (requested[$0] ?? -1) < (requested[$1] ?? -1) }),
           let old = views.removeValue(forKey: oldest) { close(old.snapshot) }
        open(binding)
    }

    @discardableResult
    func open(_ binding: AtemSessionBinding, conversationID: String? = nil) -> String {
        let id = binding.target.session_id
        if let view = views[id], view.snapshot.binding == binding, !view.snapshot.closed { return view.snapshot.chat_id }
        let snapshot = Snapshot(binding: binding, chat_id: conversationID ?? makeID())
        views[id] = View(snapshot: snapshot, openedAt: now())
        if !send(AgentChatWire(op: "open", conversationId: snapshot.chat_id, agentId: id, binding: binding)) {
            views[id]?.snapshot.closed = true
            views[id]?.snapshot.error = "delivery_uncertain"
        }
        return snapshot.chat_id
    }

    func snapshot(_ target: AtemSessionTarget, maximumMessages: Int = 50, maximumBytes: Int = 900_000) -> Snapshot? {
        guard let view = views[target.session_id], view.snapshot.binding.target == target else { return nil }
        var snapshot = view.snapshot
        // The API snapshot is bounded separately from the retained timeline.
        var bytes = 0
        for id in view.order.reversed().prefix(maximumMessages) {
            guard let message = view.messages[id] else { continue }
            let size = view.sizes[id] ?? 0
            if bytes + size > maximumBytes { snapshot.locally_truncated = true; break }
            bytes += size; snapshot.messages.insert(message, at: 0)
        }
        if snapshot.messages.count < view.order.count { snapshot.locally_truncated = true }
        return snapshot
    }

    func history(_ target: AtemSessionTarget, before: String? = nil, next: String? = nil,
                 turn: String? = nil, request: String? = nil, replacing: String? = nil, features: Set<String>) -> String? {
        guard features.contains("chat.history"), [before, next, turn, request].compactMap({ $0 }).count == 1,
              (turn == nil && request == nil) || features.contains("chat.lookup"),
              before.map(AtemSessionWire.opaque) != false, turn.map(AtemSessionWire.opaque) != false,
              request.map(AtemSessionWire.uuid) != false, next.map(AtemChatPage.validToken) != false,
              var view = views[target.session_id], view.snapshot.binding.target == target,
              view.snapshot.loaded, !view.snapshot.closed else { return nil }
        view.historyTimes.removeAll { now() - $0 >= 1 }
        guard view.historyTimes.count < 8, view.replies.values.filter(\.pending).count < 4 else { return nil }
        let pageID = makeID()
        view.historyTimes.append(now())
        let predecessor = view.pageIDs.reversed().compactMap { view.replies[$0] }.first { $0.page?.next == next && next != nil }
        view.replies[pageID] = HistoryReply(page_id: pageID,
            before: before ?? predecessor?.messages.first?.messageId ?? predecessor?.before)
        view.pageTimes[pageID] = now()
        view.pageIDs.append(pageID)
        if let replacing, view.replies[replacing]?.error != nil {
            removePage(replacing, from: &view)
        }
        if view.pageIDs.count > 4, let oldest = view.pageIDs.first(where: { view.replies[$0]?.pending != true }) {
            removePage(oldest, from: &view)
        }
        views[target.session_id] = view
        var event = AgentChatWire(op: "history", conversationId: view.snapshot.chat_id, agentId: target.session_id,
            generation: target.process_gen, before: before, binding: view.snapshot.binding)
        event.page_id = pageID; event.next = next; event.turn_id = turn; event.request_id = request
        if !send(event) {
            views[target.session_id]?.replies[pageID]?.pending = false
            views[target.session_id]?.replies[pageID]?.error = "delivery_uncertain"
        }
        return pageID
    }

    private func removePage(_ id: String, from view: inout View) {
        view.pageIDs.removeAll { $0 == id }
        view.replies.removeValue(forKey: id); view.pageTimes.removeValue(forKey: id)
        view.pageBytes.removeValue(forKey: id); view.pageContent.removeValue(forKey: id)
    }

    private func refusePage(_ id: String, code: String?, in view: inout View) {
        guard let reply = view.replies[id], reply.pending || reply.error == "history_unconfirmed" else { return }
        view.replies[id]?.pending = false
        view.replies[id]?.error = code ?? "history_unavailable"
        view.replies[id]?.messages = []
    }

    func reply(_ target: AtemSessionTarget, pageID: String) -> HistoryReply? {
        guard views[target.session_id]?.snapshot.binding.target == target else { return nil }
        return views[target.session_id]?.replies[pageID]
    }

    @discardableResult
    func tick() -> Bool {
        var changed = false
        for (id, var view) in views {
            if !view.snapshot.loaded, !view.snapshot.closed, now() - view.openedAt >= 10 {
                view.snapshot.closed = true; view.snapshot.error = "history_unconfirmed"
                changed = true
            } else if !view.snapshot.closed, let retry = view.retryOpenAt, now() >= retry {
                // Atem can publish a new session before its provider is ready to stream chat.
                views.removeValue(forKey: id)
                open(view.snapshot.binding)
                views[id]?.openedAt = view.openedAt
                views[id]?.snapshot.reopens = view.snapshot.reopens
                changed = true
                continue
            }
            for (pageID, time) in view.pageTimes where now() - time >= 10 && view.replies[pageID]?.pending == true {
                view.replies[pageID]?.pending = false; view.replies[pageID]?.error = "history_unconfirmed"
                changed = true
            }
            views[id] = view
        }
        openWaiting()
        return changed
    }

    /// Whether a message only fills a page that hasn't ended yet. A page shows as a whole.
    func fillsPage(_ event: AgentChatWire) -> Bool {
        guard event.op == "message", let view = views[event.agentId], !view.snapshot.closed,
              view.snapshot.chat_id == event.conversationId else { return false }
        if let page = event.page_id { return view.replies[page]?.pending == true }
        return event.history == true && !view.snapshot.loaded
    }

    @discardableResult
    func receive(_ input: AgentChatWire) -> Bool {
        var event = input
        if !features().contains("approval.card_reason") {
            event.parts = event.parts?.map { part in var part = part; part.reason = nil; return part }
        }
        guard event.v == 1, var view = views[event.agentId], !view.snapshot.closed,
              event.conversationId == view.snapshot.chat_id,
              let encoded = try? JSONEncoder().encode(AgentChatPacket(data: event)),
              max(encoded.count, event.wireBytes) <= 1_048_576 else { return false }
        let wireBytes = max(encoded.count, event.wireBytes)
        if event.op == "close" {
            if ["switched", "withdrawn", "restarted", "evicted", "fenced", "reset"].contains(event.reason ?? "") {
                resync(view)
            } else { view.snapshot.closed = true; view.snapshot.error = "chat_closed"; views[event.agentId] = view }
            return true
        }
        guard event.generation == view.snapshot.binding.target.process_gen,
              let sequence = event.sequence, sequence <= AtemSessionWire.maximumCounter else {
            guard event.op == "error", event.sequence == nil,
                  event.generation == nil || event.generation == view.snapshot.binding.target.process_gen else { return false }
            if let page = event.page_id {
                refusePage(page, code: event.code, in: &view)
            } else if event.requestId != nil {
                // The answer to a cancel, which the chat goes on after.
            } else if event.code == "busy", view.snapshot.sequence == nil {
                view.retryOpenAt = view.retryOpenAt ?? now() + 1
            } else {
                view.snapshot.closed = true
                view.snapshot.error = event.code ?? "chat_unavailable"
            }
            views[event.agentId] = view
            return true
        }
        if event.op == "opened" {
            guard view.snapshot.sequence == nil, sequence == 0, event.status?.isValid == true,
                  (event.unavailable?.count ?? 0) <= 32,
                  event.unavailable?.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 128 }) != false else { return false }
            view.snapshot.status = event.status
            if case .requests(let waiting) = event.waiting {
                guard waiting.count <= Self.mostWaiting, waiting.allSatisfy(AtemSessionWire.uuid) else { return false }
                view.snapshot.waiting = waiting.map { AgentChatKept(requestId: $0) }
            }
            view.snapshot.unavailable = event.unavailable ?? []
            view.retryOpenAt = nil
        } else {
            guard let previous = view.snapshot.sequence, sequence > previous else { return false }
            guard sequence == previous + 1 else { resync(view); return true }
        }
        var valid = true
        switch event.op {
        case "opened": break
        case "message":
            guard let id = event.messageId, AtemSessionWire.opaque(id),
                  ["user", "assistant"].contains(event.role ?? ""), event.createdAt?.date != nil,
                  event.turnId.map(AtemSessionWire.opaque) == true, let parts = event.parts, parts.count <= 2048,
                  parts.allSatisfy(\.isValid), Set(parts.map(\.id)).count == parts.count,
                  parts.reduce(0, { $0 + $1.contentBytes }) <= 131_072,
                  event.files.map({ $0.count <= 10 && $0.allSatisfy(\.isValid) }) != false else { valid = false; break }
            let contentBytes = id.utf8.count + (event.turnId?.utf8.count ?? 0) + (event.requestId?.utf8.count ?? 0)
                + parts.reduce(0) { $0 + $1.historyBytes }
            if let pageID = event.page_id {
                guard let reply = view.replies[pageID], reply.pending || reply.error == "history_unconfirmed" else { break }
                event.wireBytes = wireBytes
                view.replies[pageID]?.messages.append(event)
                view.pageBytes[pageID, default: 0] += wireBytes
                view.pageContent[pageID, default: 0] += contentBytes
                if let reply = view.replies[pageID], reply.messages.count > 50
                    || view.pageBytes[pageID, default: 0] > 1_048_576
                    || view.pageContent[pageID, default: 0] > 262_144 { valid = false }
                break
            } else if event.history == true, !event.recovered, !view.snapshot.loaded {
                view.initial.append(id); view.initialBytes += wireBytes
                view.initialContent += contentBytes
                if view.initial.count > 50 || view.initialBytes > 1_048_576 || view.initialContent > 262_144 { valid = false; break }
            }
            // Stream positions order versions; a page can never regress a
            // newer whole message already applied by a native/API consumer.
            if sequence > (view.versions[id] ?? 0) {
                if view.messages[id] == nil {
                    if event.recovered {
                        if let after = event.after_message_id, let i = view.order.firstIndex(of: after) { view.order.insert(id, at: i + 1) }
                        else { view.order.insert(id, at: 0) }
                    } else if let anchor = view.pageIDs.compactMap({ view.replies[$0] }).first(where: {
                        ($0.pending || $0.error == "history_unconfirmed") && $0.messages.contains { $0.messageId == id }
                    })?.before, let index = view.order.firstIndex(of: anchor) {
                        view.order.insert(id, at: index)
                    } else { view.order.append(id) }
                }
                view.messages[id] = event; view.sizes[id] = wireBytes; view.versions[id] = sequence
                if event.recovered { view.recoveredAfter[id] = event.after_message_id }
                reconcileRecoveredMessages(in: &view)
            }
        case "history_end":
            guard let page = event.page, page.valid else { valid = false; break }
            if let pageID = event.page_id {
                guard var reply = view.replies[pageID], reply.pending || reply.error == "history_unconfirmed" else { break }
                guard reply.messages.count == page.count,
                      view.pageBytes[pageID, default: 0] + wireBytes <= 1_048_576 else { valid = false; break }
                reply.pending = false; reply.error = nil; reply.page = page; reply.sequence = sequence; view.replies[pageID] = reply
                mergeHistory(reply, into: &view)
            } else {
                guard !view.snapshot.loaded, page.selector == "newest", page.count == view.initial.count,
                      view.initialBytes + wireBytes <= 1_048_576 else { valid = false; break }
                view.snapshot.loaded = true; view.initial = []; view.initialBytes = 0; view.initialContent = 0
            }
            view.snapshot.page = page
            view.snapshot.truncated = view.snapshot.truncated || page.truncated
            view.snapshot.oldest_retained = page.oldest_retained
            for hole in page.holes where !view.snapshot.holes.contains(hole) { view.snapshot.holes.append(hole) }
            view.snapshot.holes_more = view.snapshot.holes_more || page.holes_more == true
        case "coverage":
            guard features().contains("chat.coverage") else { break }
            guard let holes = event.holes, holes.count <= 16, holes.allSatisfy(\.valid), event.truncated != nil,
                  event.oldest_retained.map(AtemSessionWire.opaque) != false else { valid = false; break }
            view.snapshot.truncated = view.snapshot.truncated || event.truncated == true
            view.snapshot.oldest_retained = event.oldest_retained
            view.snapshot.holes = holes; view.snapshot.holes_more = event.holes_more == true
        case "status":
            if let state = event.state, let since = event.since {
                var status = AgentChatStatus(state: state, since: since, detail: event.detail, menu: event.menu)
                if case .status(let waiting) = event.waiting { status.waiting = waiting }
                if status.isValid { view.snapshot.status = status } else { valid = false }
            } else { valid = false }
        case "error":
            if let pageID = event.page_id {
                refusePage(pageID, code: event.code, in: &view)
            } else if event.requestId == nil { view.snapshot.error = event.code ?? "chat_unavailable" }
        case "waiting":
            guard let id = event.requestId, AtemSessionWire.uuid(id), let text = event.text, text.utf8.count <= 131_072,
                  event.files.map({ $0.count <= 10 && $0.allSatisfy(\.isValid) }) != false else { valid = false; break }
            let kept = AgentChatKept(requestId: id, text: text, files: event.files ?? [])
            if let index = view.snapshot.waiting.firstIndex(where: { $0.requestId == id }) { view.snapshot.waiting[index] = kept }
            else if view.snapshot.waiting.count < Self.mostWaiting { view.snapshot.waiting.append(kept) }
            else { valid = false }
        case "waiting_gone": view.snapshot.waiting.removeAll { $0.requestId == event.requestId }
        case "cancel_result", "send_anyway_result": break
        case "rules": break
        case "complete": valid = ["done", "interrupted"].contains(event.outcome ?? "")
        case "heartbeat": break
        default: valid = false
        }
        view.snapshot.sequence = sequence
        if !valid { close(view.snapshot); view.snapshot.closed = true; view.snapshot.error = "invalid_chat_message" }
        while view.order.count > 500 || view.sizes.values.reduce(0, +) > 8_388_608 {
            let id = view.order.removeFirst()
            view.messages.removeValue(forKey: id); view.sizes.removeValue(forKey: id); view.versions.removeValue(forKey: id)
            view.recoveredAfter.removeValue(forKey: id)
            view.snapshot.locally_truncated = true
        }
        if view.snapshot.holes.count > 16 { view.snapshot.holes = Array(view.snapshot.holes.suffix(16)); view.snapshot.holes_more = true }
        views[event.agentId] = view
        return true
    }

    /// The messages that wait on the host, as this chat was told.
    func waiting(_ target: AtemSessionTarget) -> [AgentChatKept] {
        views[target.session_id].flatMap { $0.snapshot.binding.target == target && !$0.snapshot.closed ? $0.snapshot.waiting : nil } ?? []
    }

    /// The chat's ID while the host has it open.
    func openID(_ target: AtemSessionTarget) -> String? {
        views[target.session_id].flatMap { $0.snapshot.binding.target == target && $0.snapshot.sequence != nil && !$0.snapshot.closed ? $0.snapshot.chat_id : nil }
    }

    /// Asks for something about the messages that wait. False when the chat isn't open.
    func ask(_ op: String, _ target: AtemSessionTarget, request: String? = nil) -> Bool {
        guard let id = openID(target), let binding = views[target.session_id]?.snapshot.binding else { return false }
        var event = AgentChatWire(op: op, conversationId: id, agentId: target.session_id, binding: binding)
        event.requestId = request
        return send(event)
    }

    private func close(_ snapshot: Snapshot) {
        _ = send(AgentChatWire(op: "close", conversationId: snapshot.chat_id,
            agentId: snapshot.binding.target.session_id, binding: snapshot.binding))
    }

    private func mergeHistory(_ reply: HistoryReply, into view: inout View) {
        // Commit a page at its boundary. An interleaved live update can already
        // hold a newer version, including for an ID first seen in this page.
        for event in reply.messages {
            guard let id = event.messageId, let sequence = event.sequence, sequence > (view.versions[id] ?? 0) else { continue }
            view.messages[id] = event; view.sizes[id] = event.wireBytes; view.versions[id] = sequence
            if event.recovered { view.recoveredAfter[id] = event.after_message_id }
        }
        let ids = reply.messages.compactMap(\.messageId)
        let older = ["newest", "before"].contains(reply.page?.selector ?? "")
        var position = reply.before.flatMap { view.order.firstIndex(of: $0) } ?? (older ? 0 : view.order.count)
        for (offset, id) in ids.enumerated() {
            // Existing messages anchor a page; replaying an overlapping page
            // must not move them past live or recovered timeline entries.
            if let index = view.order.firstIndex(of: id) { position = index + 1; continue }
            let following = ids.dropFirst(offset + 1).compactMap { view.order.firstIndex(of: $0) }.first
            let index = following ?? position
            view.order.insert(id, at: index)
            position = index + 1
        }
        reconcileRecoveredMessages(in: &view)
    }

    private func reconcileRecoveredMessages(in view: inout View) {
        guard !view.recoveredAfter.isEmpty else { return }
        // Whole-message updates need not repeat a recovered predecessor. Keep
        // that relationship until older pages supply its missing anchor.
        let retained = Set(view.order)
        let links = view.recoveredAfter.filter { retained.contains($0.key) && retained.contains($0.value) }
        var acyclic: [String: Bool] = [:]
        for id in view.order where links[id] != nil && acyclic[id] == nil {
            var path = Set<String>(), current = id
            while let next = links[current], acyclic[current] == nil, path.insert(current).inserted { current = next }
            let valid = acyclic[current] ?? !path.contains(current)
            for member in path { acyclic[member] = valid }
        }
        var children: [String: [String]] = [:]
        for id in view.order where acyclic[id] == true {
            if let parent = links[id] { children[parent, default: []].append(id) }
        }
        var order: [String] = [], emitted = Set<String>()
        func append(_ id: String) {
            guard emitted.insert(id).inserted else { return }
            order.append(id)
            for child in children[id] ?? [] { append(child) }
        }
        for id in view.order where acyclic[id] != true { append(id) }
        view.order = order
    }

    private func resync(_ old: View) {
        close(old.snapshot)
        views.removeValue(forKey: old.snapshot.binding.target.session_id)
        if old.snapshot.reopens >= 2 {
            var failed = old
            failed.snapshot.closed = true; failed.snapshot.error = "refresh_required"
            views[old.snapshot.binding.target.session_id] = failed
            return
        }
        open(old.snapshot.binding)
        views[old.snapshot.binding.target.session_id]?.snapshot.reopens = old.snapshot.reopens + 1
    }
}
