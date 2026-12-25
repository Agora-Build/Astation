import AtemClient
import CryptoKit
import Foundation
import Security

/// The phone's protected journal for host verification. A signed append is saved before it leaves the phone.
@MainActor
final class RemotePhoneHostAuthority {
    struct Session: Codable {
        let host: String
        let id: String
        let token: String
        var lastUsed: UInt64
    }

    private struct Pin: Codable, Equatable {
        let generation: UInt64
        let deviceKey: Data
        let signingKey: Data
        let unlockKey: Data
        let channelKey: Data
    }

    private struct Saved: Codable {
        var epoch: UInt64 = 0
        var sessions: [String: Session] = [:]
        var pins: [String: Pin] = [:]
        var publication: Data?
    }

    struct Review {
        let commit: RemotePairingCommit
        let keys: RemotePairingKeys
        let reveal: RemotePairingReveal
        let head: LogHead
        let add: SignRequest?
        let publication: RemoteMembershipPublication?
        /// The newest `k_backup`'s kids when the owner reviewed the pairing.
        let listed: [String]
    }

    private let identity: RemoteAppleDeviceIdentity
    private let account: String
    private let genesis: String
    private let now: () -> HostClock
    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let append: (String, AppendRequest) async throws -> RemoteRecoveryAppendReply
    private let localMembership: () throws -> MembershipLog
    private let refresh: (@escaping () -> Bool) async throws -> MembershipLog
    /// K rotation v2's items for a new host at the committed list after its `add_host`.
    private let keyItems: (MembershipLog, KeyHost) throws -> (state: KeySignedState?, grants: [KeyGrantWire])
    private let canSignMembership: (MembershipLog) throws -> Void
    /// A host verified: its certificate and ceremony values, for the credentials Station, and the owner's confirmation.
    private let verified: (_ host: String, RemoteCredentialCertificate, _ confirmed: HostClock) -> Void
    private var publishing = false

    init(identity: RemoteAppleDeviceIdentity, account: String, genesis: String,
        append: @escaping (String, AppendRequest) async throws -> RemoteRecoveryAppendReply,
        now: @escaping () -> HostClock, read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
        keyItems: @escaping (MembershipLog, KeyHost) throws -> (state: KeySignedState?, grants: [KeyGrantWire]) = { _, _ in (nil, []) },
        canSignMembership: @escaping (MembershipLog) throws -> Void = { _ in },
        localMembership: @escaping () throws -> MembershipLog,
        refresh: @escaping (@escaping () -> Bool) async throws -> MembershipLog,
        verified: @escaping (String, RemoteCredentialCertificate, HostClock) -> Void = { _, _, _ in }) {
        self.identity = identity
        self.account = account
        self.genesis = genesis
        self.localMembership = localMembership
        self.append = append
        self.now = now
        self.read = read
        self.write = write
        self.refresh = refresh
        self.keyItems = keyItems
        self.canSignMembership = canSignMembership
        self.verified = verified
    }

    private func load() throws -> Saved {
        guard let bytes = try read() else { return Saved() }
        return try PropertyListDecoder().decode(Saved.self, from: bytes)
    }

    private static func encode(_ saved: Saved) throws -> Data {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(saved)
    }

    func hasOutstanding(in log: MembershipLog) throws -> Bool {
        guard let bytes = try load().publication else { return false }
        let publication = try RemoteMembershipPublication(checkpoint: bytes, accountID: account,
            genesisHash: genesis, now: now(), persist: { _ in })
        guard log.entries().starts(with: publication.entries) else { throw RemoteRecoveryError.requiresReview }
        return try !publication.requiresRefresh && publication.outstanding()?.expected == log.head()
    }

    /// Sends the entry of a pairing the owner confirmed earlier that never arrived, if it is still `log`'s next one:
    /// nothing else can be signed before it. Returns its hash. One the list went past, or can't take any more, is dropped.
    func sendSaved(in log: MembershipLog) async throws -> String? {
        guard !publishing else { throw RemoteRecoveryError.busy }
        guard let bytes = try load().publication else { return nil }
        var sent: String?
        let publication = try RemoteMembershipPublication(checkpoint: bytes, accountID: account,
            genesisHash: genesis, now: now(), persist: { bytes in try self.update { $0.publication = bytes } })
        if !publication.requiresRefresh, let entry = try publication.outstanding(), entry.expected == log.head(),
           try log.snapshot().extend(entries: [entry.entryJson], now: now()).appended == 1 {
            publishing = true
            defer { publishing = false }
            _ = try await append(genesis, entry)
            sent = entry.entryHash
        }
        try update { $0.publication = nil }
        return sent
    }

    private func update(_ change: (inout Saved) throws -> Void) throws {
        var next = try load()
        try change(&next)
        try write(Self.encode(next))
    }

    static func nonce() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        return Data(bytes)
    }

    func grant(host: String) throws -> Session {
        guard RemoteRecoveryKit.validID(host) else { throw RemoteChannelError.invalidInput }
        let time = now().wallMs
        let session = try Session(host: host, id: UUID().uuidString,
            token: Self.nonce().map { String(format: "%02x", $0) }.joined(), lastUsed: time)
        try update {
            $0.sessions = $0.sessions.filter { Self.valid($0.value, at: time) }
            $0.sessions[host] = session
        }
        return session
    }

    /// A `relayBind` naming the session's host in this device list, which the
    /// Station's credentials routes require (Atem #236).
    func relayBind(_ session: Session) throws -> String {
        try Self.relayBindMessage(sessionID: session.id, host: session.host, genesis: genesis)
    }

    static func relayBindMessage(sessionID: String, host: String, genesis: String) throws -> String {
        guard RemoteRecoveryKit.validID(host), RemoteRecoveryKit.validHash(genesis) else {
            throw RemoteChannelError.invalidInput
        }
        return try RemoteEnrollmentCoding.json(["type": "relayBind", "session_id": sessionID, "host": host, "genesis": genesis])
    }

    /// Sessions still valid, bound again on each new Station connection.
    func liveSessions() throws -> [Session] {
        let time = now().wallMs
        return try load().sessions.values.filter { Self.valid($0, at: time) }.sorted { $0.host < $1.host }
    }

    func hasPin(host: String) throws -> Bool { try load().pins[host] != nil }

    func session(host: String, id: String) throws -> Session? {
        guard let session = try load().sessions[host], session.host == host, session.id == id,
              Self.valid(session, at: now().wallMs) else { return nil }
        return session
    }

    func stationRouteAnchor(host: String) throws -> RemoteStationRoute.Anchor {
        let membership = try localMembership()
        try requireManager(in: membership)
        let pin = try verifiedPin(in: membership, host: host)
        return .init(account: account, genesis: genesis, host: host, trust: pin.generation)
    }

    func authenticate(host: String, id: String, proof: String, challenge: String) throws -> Session? {
        guard var session = try session(host: host, id: id), proof.utf8.count == 64,
              RemoteRecoveryKit.validHash(challenge) else { return nil }
        let message = ["astation-auth-v2", challenge, identity.publicIdentity.deviceID, host, id].joined(separator: "\n")
        let octets = Array(proof.utf8)
        var value = Data()
        for offset in stride(from: 0, to: octets.count, by: 2) {
            let pair = octets[offset..<offset + 2]
            guard pair.allSatisfy({ (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }),
                  let byte = UInt8(String(decoding: pair, as: UTF8.self), radix: 16) else { return nil }
            value.append(byte)
        }
        guard HMAC<SHA256>.isValidAuthenticationCode(value, authenticating: Data(message.utf8),
            using: SymmetricKey(data: Data(session.token.utf8))) else { return nil }
        session.lastUsed = now().wallMs
        try update { $0.sessions[host] = session }
        return session
    }

    private static func valid(_ session: Session, at time: UInt64) -> Bool {
        time >= session.lastUsed && time - session.lastUsed < 7 * 24 * 60 * 60 * 1000
    }

    private func log(_ current: @escaping () -> Bool) async throws -> MembershipLog {
        let log = try await refresh(current)
        guard current(), !Task.isCancelled else { throw RemoteChannelError.staleLink }
        try requireManager(in: log)
        return log
    }

    private func requireManager(in log: MembershipLog) throws {
        let device = identity.publicIdentity
        guard log.accountId() == account, log.genesisHash() == genesis,
              log.frozen() == nil, let member = log.member(deviceId: device.deviceID),
              member.kind == "native", member.status == .active, member.roles.contains("manage"),
              member.authKey == device.authKey, member.encKey == device.encryptionKey else {
            throw RemoteChannelError.staleLink
        }
    }

    func keys(for commit: RemotePairingCommit, current: @escaping () -> Bool) async throws -> RemotePairingKeys {
        let log = try await log(current)
        guard commit.context.accountID == account else { throw RemoteChannelError.staleLink }
        let device = identity.publicIdentity
        return try RemotePairingKeys(signingPublicKey: device.authKey.raw, encryptionPublicKey: device.encryptionKey.raw,
            recoverySigningPublicKey: log.recoveryKey().raw, genesisHash: genesis, nonce: Self.nonce(), accountID: account)
    }

    func prepare(commit: RemotePairingCommit, keys: RemotePairingKeys, reveal: RemotePairingReveal,
        current: @escaping () -> Bool) async throws -> Review {
        guard !publishing else { throw RemoteRecoveryError.busy }
        try reveal.verifyHostKey(commit: commit, keys: keys)
        let log = try await log(current)
        let listed = keyListedKids(log: log)
        guard !publishing else { throw RemoteRecoveryError.busy }
        let id = identity.publicIdentity.deviceID
        let persist: (Data) throws -> Void = { bytes in try self.update { $0.publication = bytes } }
        var pending: RemoteMembershipPublication?
        if let checkpoint = try load().publication {
            let previous = try RemoteMembershipPublication(checkpoint: checkpoint, accountID: account,
                genesisHash: genesis, now: now(), persist: persist)
            guard log.entries().starts(with: previous.entries) else { throw RemoteRecoveryError.requiresReview }
            if !previous.requiresRefresh, let outstanding = try previous.outstanding(), log.head() == outstanding.expected {
                pending = previous
            } else {
                // The verified successor decides a signed race. An unsigned draft can be reviewed afresh.
                try update { $0.publication = nil }
            }
        }
        if let host = log.host(hostId: commit.context.hostID), host.hostTrustGen >= commit.hostTrustGeneration {
            _ = try keys.membershipEntries(log: log, managerID: id, commit: commit, reveal: reveal)
            return Review(commit: commit, keys: keys, reveal: reveal, head: log.head(), add: nil, publication: nil,
                listed: listed)
        }
        let publication = pending ?? RemoteMembershipPublication(log: log, persist: persist)
        let body: String
        if let entry = try publication.outstanding() {
            body = try signedObjectInfo(json: entry.entryJson).bodyJcs
        } else {
            body = try publication.prepareHost(commit: commit, hostChannelKey: PublicKeyData(alg: .ed25519,
                raw: reveal.hostChannelPublicKey), machine: reveal.machine, signer: id, signedAt: now().wallMs)
        }
        let add = try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: id)
        _ = try RemotePairingMembershipReview(addHost: add, commit: commit, keys: keys, reveal: reveal)
        return Review(commit: commit, keys: keys, reveal: reveal, head: log.head(), add: add, publication: publication,
            listed: listed)
    }

    /// Called after a fresh safety-code comparison and system owner authentication.
    func complete(_ review: Review, confirmedAt: UInt64, current: @escaping () -> Bool) async throws -> Data {
        guard !publishing else { throw RemoteRecoveryError.busy }
        publishing = true
        defer { publishing = false }
        func check() throws {
            let time = now().monoMs
            guard current(), !Task.isCancelled, time >= confirmedAt, time - confirmedAt < 30_000 else {
                throw RemoteRecoveryError.confirmationRequired
            }
        }
        try check()
        let latest = try await log(current)
        try check()
        guard latest.head() == review.head, keyListedKids(log: latest) == review.listed else {
            throw RemoteRecoveryError.requiresReview
        }
        if let add = review.add, let publisher = review.publication {
            let entry: AppendRequest
            if let outstanding = try publisher.outstanding() {
                guard try signedObjectInfo(json: outstanding.entryJson).bodyJcs == add.bodyJson else {
                    throw RemoteRecoveryError.requiresReview
                }
                entry = outstanding
            } else {
                try canSignMembership(latest)
                let signer = try identity.pairingSigner(add: add, commit: review.commit, keys: review.keys, reveal: review.reveal)
                entry = try publisher.sign(provider: signer, keyID: identity.publicIdentity.deviceID)
            }
            try check()
            switch try await append(genesis, entry) {
            case .stored:
                guard case .committed = try publisher.relayStored(now: now()) else { throw RemoteRecoveryError.requiresReview }
            case .conflict(let page):
                _ = try publisher.relayConflict(head: page.head, entries: page.entries, more: page.more, now: now())
                throw RemoteRecoveryError.requiresReview
            }
        }
        let committed = try await log(current)
        try check()
        let entries = try review.keys.membershipEntries(log: committed, managerID: identity.publicIdentity.deviceID,
            commit: review.commit, reveal: review.reveal)
        guard keyListedKids(log: committed) == review.listed else { throw RemoteRecoveryError.requiresReview }
        let state = try load()
        guard state.epoch < UInt64.max else { throw RemoteRecoveryError.invalidCheckpoint }
        let epoch = state.epoch + 1
        let items = try keyItems(committed, KeyHost(deviceId: review.commit.context.hostID, devicePub: review.reveal.devicePublicKey))
        let paired = try identity.pairingCertificate(commit: review.commit, keys: review.keys, reveal: review.reveal,
            entries: entries, epoch: epoch, state: items.state, grants: items.grants)
        try check()
        try update {
            $0.epoch = epoch
            $0.pins[review.commit.context.hostID] = Pin(generation: review.commit.hostTrustGeneration,
                deviceKey: review.reveal.devicePublicKey, signingKey: review.reveal.deviceSigningPublicKey,
                unlockKey: review.reveal.unlockAuthPublicKey, channelKey: review.reveal.hostChannelPublicKey)
            if review.publication != nil { $0.publication = nil }
        }
        let time = now()
        verified(review.commit.context.hostID, paired.certificate,
            HostClock(wallMs: time.wallMs, monoMs: confirmedAt, bootId: time.bootId))
        return paired.wire
    }

    private func verifiedPin(in membership: MembershipLog, host: String) throws -> Pin {
        guard let pin = try load().pins[host], let registered = membership.host(hostId: host),
              registered.hostTrustGen == pin.generation,
              registered.hostKey == PublicKeyData(alg: .ed25519, raw: pin.channelKey) else {
            throw AtemStatementError.unverifiedDevice
        }
        return pin
    }
}
