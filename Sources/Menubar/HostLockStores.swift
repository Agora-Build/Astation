import AstationRemote
import AtemClient
import Foundation

// The host pages' lock, kept by this Mac's custodian: the Mac's models over the statements the Mac and the iPhone share.

extension HostLockState {
    init(_ cred: CredState, session: (String) -> HostLockSession) {
        let state: State, cause: Cause
        switch cred.state {
        case .locked: state = .locked
        case .unlocked: state = .unlocked
        case .session: state = .session
        }
        switch cred.cause {
        case .start: cause = .start
        case .command: cause = .command
        case .manager: cause = .manager
        case .sessionEnd: cause = .sessionEnd
        case .removed: cause = .removed
        case .grant: cause = .grant
        }
        self.init(state: state, since: Date(timeIntervalSince1970: TimeInterval(cred.since) / 1000), cause: cause, by: cred.by,
            sessions: cred.sessions.map(session), counter: cred.lock)
    }
}

extension HostLockStatement {
    /// nil for a host that has none.
    init?(_ statement: RemoteHostLocks.Statement) {
        guard statement.counter > 0 else { return nil }
        self.init(counter: statement.counter, locked: statement.locked, auto: statement.auto,
            time: Date(timeIntervalSince1970: TimeInterval(statement.time) / 1000))
    }
}

struct HostLockError: LocalizedError, Equatable {
    static let ended = HostLockError(reason: "This request has ended.")
    /// No channel to the host is open.
    static let unreachable = HostLockError(reason: "This host didn’t connect. Check that it’s on, then try again.")
    static let noAnswer = HostLockError(reason: "This host didn’t answer. Try again.")

    let reason: String
    var errorDescription: String? { reason }
}

/// The unlocks that wait for the owner here, in arrival order.
@MainActor
final class HostUnlockRequests {
    private struct Entry {
        let prompt: RemoteUnlockCustodian.Prompt
        let decide: @MainActor (RemoteUnlockCustodian.Decision) -> Void
        var shown = false
    }

    private var open: [Entry] = []
    var changed: (_ host: String) -> Void = { _ in }

    /// The flow's prompt: the returned closure ends it undecided.
    func present(_ prompt: RemoteUnlockCustodian.Prompt,
                 _ decide: @escaping @MainActor (RemoteUnlockCustodian.Decision) -> Void) -> () -> Void {
        open.append(Entry(prompt: prompt, decide: decide))
        changed(prompt.hostID)
        return { [weak self] in _ = self?.remove(prompt.unlockID) }
    }

    func first(_ host: String) -> RemoteUnlockCustodian.Prompt? { open.first { $0.prompt.hostID == host }?.prompt }

    /// What `session` asks for, or with none the first request for the whole host.
    func asking(_ host: String, for session: String?) -> RemoteUnlockCustodian.Prompt? {
        open.first { entry in
            guard entry.prompt.hostID == host else { return false }
            if case .session(let asking) = entry.prompt.ask.by { return asking == session }
            return session == nil
        }?.prompt
    }

    func deny(_ unlockID: String) { remove(unlockID)?.decide(.deny) }

    /// The next host whose request the owner hasn't been shown, once its page has read it.
    func next(_ isRead: (_ host: String) -> Bool) -> String? {
        guard let index = open.firstIndex(where: { !$0.shown && isRead($0.prompt.hostID) }) else { return nil }
        open[index].shown = true
        return open[index].prompt.hostID
    }

    @discardableResult
    private func remove(_ unlockID: String) -> Entry? {
        guard let index = open.firstIndex(where: { $0.prompt.unlockID == unlockID }) else { return nil }
        let entry = open.remove(at: index)
        changed(entry.prompt.hostID)
        return entry
    }
}

extension HostUnlockRequest {
    init(_ prompt: RemoteUnlockCustodian.Prompt, session: (String) -> HostLockSession) {
        let by: By
        switch prompt.ask.by {
        case .auto: by = .auto(prompt.change.flatMap { Change(rawValue: $0.rawValue) } ?? .unchecked)
        case .person: by = .person
        case .session(let id): by = .session(session(id))
        }
        self.init(id: prompt.unlockID, by: by)
    }
}

extension HostLockStore {
    /// `state` is the host's own report, and `session` names one of its sessions. `connect` opens a channel to a host that
    /// has none, under `owner`'s one answer. `confirm` is the owner's Touch ID, and `releaseOldKey` the separate confirmation
    /// of a key copy older than 7 days; both throw `CancellationError` when the owner doesn't give it.
    @MainActor
    init(custody: AtemCustodyController, requests: HostUnlockRequests, state: @escaping @MainActor (String) -> CredState?,
         session: @escaping @MainActor (_ id: String, _ host: String) -> HostLockSession,
         connect: @escaping @MainActor (_ host: String, _ reason: String, _ owner: OwnerConfirmation) async throws -> Void,
         confirm: @escaping @MainActor (_ reason: String, _ owner: OwnerConfirmation) async throws -> Void = Self.confirm,
         releaseOldKey: @escaping @MainActor (_ host: String, UnlockStaleKey) async throws -> Void) {
        @MainActor func locks() throws -> RemoteHostLocks {
            guard let locks = custody.locks() else { throw HostLockError(reason: HostRevoke.listUnavailable) }
            return locks
        }
        self.init(read: { @MainActor host in
            // A Station that can't be read still leaves the host's own report and the unlock that waits.
            let locks = custody.locks(), read = try? await locks?.read(host)
            let copied = locks?.isCopied(host) == true
            return HostLock(state: state(host).map { HostLockState($0) { session($0, host) } },
                statement: (read ?? locks?.statement(host)).flatMap(HostLockStatement.init),
                request: requests.first(host).map { HostUnlockRequest($0) { session($0, host) } }, copied: copied)
        }, lock: { @MainActor host in
            try await locks().lock(host)
        }, unlock: { @MainActor host, session, reason in
            let owner = OwnerConfirmation()
            let confirmed: @MainActor (RemoteUnlockCustodian.Prompt) async throws -> [UnlockConfirmation] = { prompt in
                try await confirm(reason, owner)
                if let stale = prompt.staleKey { try await releaseOldKey(host, stale) }
                return prompt.confirmations
            }
            do {
                if let prompt = requests.asking(host, for: session) {
                    if custody.answersOverChannel(prompt.unlockID) { try await connect(host, reason, owner) }
                    try await custody.approve(prompt.unlockID) { try await confirmed(prompt) }
                } else if session == nil {
                    // Unlock Host, and Until Locked on a session's request.
                    try await connect(host, reason, owner)
                    try await custody.unlock(host, confirm: confirmed)
                } else { throw HostLockError.ended }
            } catch RemoteChannelError.notReady {
                throw HostLockError.unreachable
            } catch RemoteChannelError.deadlineExceeded {
                throw HostLockError.noAnswer
            } catch let error as AtemError {
                guard case .Custody(let code, _, _) = error else { throw error }
                throw code == "cancelled" ? CancellationError() : HostLockError(reason: AstationR9Connection.connectionFailureMessage(error))
            }
        }, deny: { @MainActor host, request in
            if custody.answersOverChannel(request.id) { try await connect(host, "connect to this host", OwnerConfirmation()) }
            requests.deny(request.id)
        }, endSessions: { @MainActor host in
            try await locks().lock(host)
        }, setAutomatic: { @MainActor host, on, reason in
            try await locks().setAutomatic(host, on) { try await confirm(reason, OwnerConfirmation()) }
        })
    }

    @MainActor static func confirm(_ reason: String, _ owner: OwnerConfirmation) async throws {
        guard await owner.answer(reason: reason) != nil else { throw CancellationError() }
    }

    @MainActor static func releaseOldKey(_ name: String, _ stale: UnlockStaleKey) async throws {
        guard await withCheckedContinuation({ reply in
            if AtemVerificationUI.custodyChoice(title: "Unlock \(name)?", text: stale.text, buttons: ["Release Old Key", "Cancel"],
                choose: { reply.resume(returning: $0 == 0) }) == nil { reply.resume(returning: false) }
        }) else { throw CancellationError() }
    }
}
