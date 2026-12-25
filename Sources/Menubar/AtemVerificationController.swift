import Foundation
import AtemClient
import AstationRemote

struct AtemVerificationRoute: Hashable, Codable {
    let clientId: String
    let connectionId: String
    let deviceId: String
    let deviceName: String

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.clientId == rhs.clientId && lhs.connectionId == rhs.connectionId && lhs.deviceId == rhs.deviceId
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(clientId)
        hasher.combine(connectionId)
        hasher.combine(deviceId)
    }
}

struct AtemVerificationApproval {
    let deviceName: String
    let safetyCode: String
    var membership: AtemPairingMembershipApproval?
    /// The account's projects, which the host can be added to.
    var projects: [ProjectInfo] = []
    /// Given the project the owner chose, if any, just before they approve.
    var chose: (ProjectInfo) -> Void = { _ in }
}

struct AtemPairingMembershipApproval {
    let review: RemotePairingMembershipReview
    let includesEncryptionKey: Bool
}

struct AtemPreparedHostMembership {
    // The exact body is already protected before the safety-code prompt appears.
    let publish: (UInt64, @escaping () -> Bool, @escaping (Result<[String], Error>) -> Void) -> Void
    var cancel: () -> Void = {}
    var membership: AtemPairingMembershipApproval?
    var projects: [ProjectInfo] = []
}

final class AtemVerificationController {
    private struct Attempt {
        let id = UUID()
        let route: AtemVerificationRoute
        let commit: RemotePairingCommit
        let expires: Date
        var keys: AtemVerifyKeys?
        var approving = false
        var cancelPreparation: (() -> Void)?
    }

    let identity: AtemE2EIdentity
    private let account: () -> String
    /// K rotation v2's items for a new host, at the committed list after its `add_host`.
    private let pairingKeys: (_ account: String, MembershipLog) throws -> AtemPairingKeys?
    private let isCurrent: (AtemVerificationRoute) -> Bool
    private let send: (AstationMessage, AtemVerificationRoute) -> Void
    private let approve: (AtemVerificationApproval, @escaping (Bool) -> Void) -> (() -> Void)
    private let prepareKeys: (String, Data, @escaping (Result<AtemVerifyKeys, Error>) -> Void) -> Void
    private let prepareHost: (RemotePairingCommit, RemotePairingReveal, AtemVerifyKeys,
        @escaping (Result<AtemPreparedHostMembership, Error>) -> Void) -> Void
    private let now: () -> Date
    /// A host verified: its certificate and ceremony values, for the credentials Station, with when the owner
    /// confirmed the pairing.
    private let verified: (_ account: String, _ genesis: String, _ host: String, RemoteCredentialCertificate,
        _ confirmedAt: UInt64) -> Void
    /// A host paired whose owner chose a project for it, with when they confirmed the pairing.
    private let addToProject: (AtemVerificationRoute, ProjectInfo, _ confirmedAt: UInt64) -> Void
    private var attempts: [AtemVerificationRoute: Attempt] = [:]
    private var approvalInFlight: UUID?
    private var promptId: UUID?
    private var cancelPrompt: (() -> Void)?
    private let timeout: TimeInterval = 180

    init(identity: AtemE2EIdentity, account: @escaping () -> String,
        pairingKeys: @escaping (String, MembershipLog) throws -> AtemPairingKeys?,
        isCurrent: @escaping (AtemVerificationRoute) -> Bool,
        send: @escaping (AstationMessage, AtemVerificationRoute) -> Void,
        approve: @escaping (AtemVerificationApproval, @escaping (Bool) -> Void) -> (() -> Void),
        prepareKeys: @escaping (String, Data, @escaping (Result<AtemVerifyKeys, Error>) -> Void) -> Void,
        prepareHost: @escaping (RemotePairingCommit, RemotePairingReveal, AtemVerifyKeys,
            @escaping (Result<AtemPreparedHostMembership, Error>) -> Void) -> Void,
        now: @escaping () -> Date = Date.init,
        verified: @escaping (String, String, String, RemoteCredentialCertificate, UInt64) -> Void = { _, _, _, _, _ in },
        addToProject: @escaping (AtemVerificationRoute, ProjectInfo, UInt64) -> Void = { _, _, _ in }) {
        self.identity = identity
        self.account = account
        self.pairingKeys = pairingKeys
        self.isCurrent = isCurrent
        self.send = send
        self.approve = approve
        self.prepareKeys = prepareKeys
        self.prepareHost = prepareHost
        self.now = now
        self.verified = verified
        self.addToProject = addToProject
    }

    func start(_ commit: AtemVerifyCommit, route: AtemVerificationRoute, account capturedAccount: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard isCurrent(route), capturedAccount == account() else { return }
        prune()
        do {
            guard commit.deviceId == route.deviceId, commit.deviceId.utf8.count <= 256 else {
                throw AtemIdentityError.invalidState
            }
            let captured = try RemotePairingCommit(context: RemotePairingContext(accountID: capturedAccount,
                hostID: route.deviceId, linkGeneration: UUID()), hostTrustGeneration: commit.hostTrustGeneration, commitment: commit.commitment)
            guard attempts[route] == nil, attempts.count < 32 else { throw RemoteRecoveryError.busy }
            let attempt = Attempt(route: route, commit: captured, expires: now().addingTimeInterval(timeout))
            attempts[route] = attempt
            prepareKeys(capturedAccount, try AtemSecureEnclaveCryptography.random32()) { [weak self] result in
                guard let self, self.current(attempt) else { return }
                do {
                    let keys = try result.get()
                    guard try keys.remote().accountID == captured.context.accountID else {
                        throw AtemIdentityError.identityChanged
                    }
                    self.attempts[route]?.keys = keys
                    self.send(.verifyKeys(keys), route)
                } catch { self.abort(route, reason: error.localizedDescription) }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
                guard let self, self.attempts[route]?.id == attempt.id else { return }
                self.abort(route, reason: "Verification expired; start again")
            }
        } catch { abort(route, reason: error.localizedDescription) }
    }

    func reveal(_ reveal: AtemVerifyReveal, route: AtemVerificationRoute) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard let attempt = attempts[route], current(attempt), let keys = attempt.keys, !attempt.approving else {
            abort(route, reason: "No active verification commitment")
            return
        }
        do {
            let capturedReveal = try reveal.remote()
            try capturedReveal.verifyHostKey(commit: attempt.commit, keys: keys.remote())
            guard approvalInFlight == nil else { throw RemoteRecoveryError.busy }
            attempts[route]?.approving = true
            approvalInFlight = attempt.id
            prepareHost(attempt.commit, capturedReveal, keys) { [weak self] result in
                guard let self, self.current(attempt), self.approvalInFlight == attempt.id else {
                    if case .success(let prepared) = result { prepared.cancel() }
                    return
                }
                do {
                    let prepared = try result.get()
                    self.attempts[route]?.cancelPreparation = prepared.cancel
                    var project: ProjectInfo?
                    let approval = try AtemVerificationApproval(deviceName: route.deviceName,
                        safetyCode: capturedReveal.safetyCode(keys: keys.remote()), membership: prepared.membership,
                        projects: prepared.projects, chose: { project = $0 })
                    self.presentPrompt({ self.approve(approval, $0) }) { [weak self] accepted in
                        guard let self else { return }
                        guard self.current(attempt) else { self.finishApproval(attempt); return }
                        guard accepted else { self.abort(route, reason: "Device verification was denied"); return }
                        let confirmedAt = DispatchTime.now().uptimeNanoseconds / 1_000_000
                        self.finishApproval(attempt)
                        prepared.publish(confirmedAt, { [weak self] in self?.current(attempt) == true }) { [weak self] published in
                            guard let self, self.current(attempt) else { return }
                            do {
                                let entries = try published.get()
                                let log = try MembershipLog.verify(accountId: attempt.commit.context.accountID,
                                    genesisHash: keys.remote().genesisHash, entries: entries, now: HostClock(
                                        wallMs: UInt64(max(0, self.now().timeIntervalSince1970 * 1000)),
                                        monoMs: DispatchTime.now().uptimeNanoseconds / 1_000_000, bootId: "astation-verification"))
                                _ = try keys.remote().membershipEntries(log: log, managerID: AstationIdentity.shared.id,
                                    commit: attempt.commit, reveal: capturedReveal)
                                var certificate = try self.identity.completeVerification(account: attempt.commit.context.accountID,
                                    deviceId: route.deviceId, reveal: reveal, transcript: capturedReveal.transcript(keys: keys.remote()),
                                    expectedSigningKey: keys.signPub,
                                    keys: self.pairingKeys(attempt.commit.context.accountID, log), listed: log.host(hostId: route.deviceId))
                                certificate.membership = try AtemVerifiedMembership(entries: entries)
                                self.attempts.removeValue(forKey: route)
                                self.send(.deviceVerified(certificate), route)
                                if let genesis = try? keys.remote().genesisHash {
                                    self.verified(attempt.commit.context.accountID, genesis, route.deviceId, RemoteCredentialCertificate(hostTrustGen: attempt.commit.hostTrustGeneration,
                                        certificate: RemoteCredentialSigned(statement: certificate.deviceVerified.statement,
                                            signature: certificate.deviceVerified.signature),
                                        hostChannelPub: capturedReveal.hostChannelPublicKey, nonceA: capturedReveal.nonce, nonceS: keys.nonce),
                                        confirmedAt)
                                }
                                if let project { self.addToProject(route, project, confirmedAt) }
                            } catch { self.abort(route, reason: error.localizedDescription) }
                        }
                    }
                } catch { self.abort(route, reason: error.localizedDescription) }
            }
        } catch { abort(route, reason: "Verification keys or commitment are invalid; upgrade Atem and retry") }
    }

    func cancel(route: AtemVerificationRoute) {
        dispatchPrecondition(condition: .onQueue(.main))
        if let attempt = attempts.removeValue(forKey: route) {
            finishApproval(attempt)
            attempt.cancelPreparation?()
        }
    }

    func rejectReveal(route: AtemVerificationRoute) {
        dispatchPrecondition(condition: .onQueue(.main))
        abort(route, reason: "Invalid host verification keys; upgrade Atem and retry")
    }

    func disconnect(clientId: String) {
        dispatchPrecondition(condition: .onQueue(.main))
        for route in Array(attempts.keys) where route.clientId == clientId { cancel(route: route) }
    }

    private func current(_ attempt: Attempt) -> Bool {
        attempts[attempt.route]?.id == attempt.id && attempt.expires > now() &&
            attempt.commit.context.accountID == account() && isCurrent(attempt.route)
    }

    private func finishApproval(_ attempt: Attempt) {
        guard approvalInFlight == attempt.id else { return }
        approvalInFlight = nil
        promptId = nil
        let cancel = cancelPrompt
        cancelPrompt = nil
        cancel?()
    }

    private func presentPrompt(_ present: (@escaping (Bool) -> Void) -> (() -> Void), completion: @escaping (Bool) -> Void) {
        let id = UUID()
        promptId = id
        let cancel = present { [weak self] accepted in
            guard let self, self.promptId == id else { return }
            self.promptId = nil
            self.cancelPrompt = nil
            completion(accepted)
        }
        if promptId == id { cancelPrompt = cancel } else { cancel() }
    }

    private func abort(_ route: AtemVerificationRoute, reason: String) {
        cancel(route: route)
        if isCurrent(route) { send(.verifyAbort(reason: reason), route) }
    }

    private func prune() {
        for attempt in Array(attempts.values) where !current(attempt) { abort(attempt.route, reason: "Verification expired; start again") }
    }
}
