import AstationRemote
import AtemClient
import Foundation

// The host pages' lock, kept by this Mac's custodian: the Mac's models over the statements the Mac and the iPhone share.

extension HostLockState {
    /// nil for a state this Mac has no words for.
    init?(_ cred: RemoteHostCred, session: (String) -> HostLockSession) {
        guard let state = State(rawValue: cred.state.rawValue), let cause = Cause(rawValue: cred.cause.rawValue) else { return nil }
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

enum HostLockError: LocalizedError, Equatable {
    /// Atem's core can't do it yet.
    case unsupported
    case refused(String)

    var errorDescription: String? {
        switch self {
        case .unsupported: return "Atem doesn’t support this yet."
        case .refused(let reason): return reason
        }
    }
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
    /// Atem doesn't say yet who asks. `copied`: Station says another machine claims to be the host.
    init(_ prompt: RemoteUnlockCustodian.Prompt, copied: Bool) {
        self.init(id: prompt.unlockID, by: .host(copied ? .copy : nil))
    }
}

extension HostLockStore {
    /// `state` is the host's own report. `confirm` is the owner's Touch ID, and `releaseOldKey` the separate confirmation of
    /// a key copy older than 7 days; both throw `CancellationError` when the owner doesn't give it.
    @MainActor
    init(custody: AtemCustodyController, requests: HostUnlockRequests, state: @escaping @MainActor (String) -> HostLockState?,
         confirm: @escaping @MainActor (_ reason: String) async throws -> Void = Self.confirm,
         releaseOldKey: @escaping @MainActor (_ host: String, UnlockStaleKey) async throws -> Void) {
        @MainActor func locks() throws -> RemoteHostLocks {
            guard let locks = custody.locks() else { throw HostLockError.refused(HostRevoke.listUnavailable) }
            return locks
        }
        self.init(read: { @MainActor host in
            // A Station that can't be read still leaves the host's own report and the unlock that waits.
            let locks = custody.locks(), read = try? await locks?.read(host)
            let copied = locks?.isCopied(host) == true
            return HostLock(state: state(host), statement: (read ?? locks?.statement(host)).flatMap(HostLockStatement.init),
                request: requests.first(host).map { HostUnlockRequest($0, copied: copied) }, copied: copied)
        }, lock: { @MainActor host in
            try await locks().lock(host)
        }, unlock: { @MainActor host, session, reason in
            guard session == nil, let prompt = requests.first(host) else { throw HostLockError.unsupported }
            do {
                try await custody.approve(prompt.unlockID) {
                    try await confirm(reason)
                    if let stale = prompt.staleKey { try await releaseOldKey(host, stale) }
                    return prompt.confirmations
                }
            } catch let error as AtemError {
                guard case .Custody(let code, _, _) = error else { throw error }
                throw code == "cancelled" ? CancellationError() : HostLockError.refused(AstationR9Connection.connectionFailureMessage(error))
            }
        }, deny: { @MainActor _, request in
            requests.deny(request.id)
        }, endSessions: { @MainActor host in
            try await locks().lock(host)
        }, setAutomatic: { @MainActor host, on, reason in
            try await locks().setAutomatic(host, on) { try await confirm(reason) }
        })
    }

    @MainActor static func confirm(_ reason: String) async throws {
        guard await withCheckedContinuation({ reply in
            DeviceOwnerAuth.authenticate(reason: reason) { reply.resume(returning: $0) }
        }) else { throw CancellationError() }
    }

    @MainActor static func releaseOldKey(_ name: String, _ stale: UnlockStaleKey) async throws {
        guard await withCheckedContinuation({ reply in
            if AtemVerificationUI.custodyChoice(title: "Unlock \(name)?", text: stale.text, buttons: ["Release Old Key", "Cancel"],
                choose: { reply.resume(returning: $0 == 0) }) == nil { reply.resume(returning: false) }
        }) else { throw CancellationError() }
    }
}
