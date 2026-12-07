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
        var storage: [String: AtemDeviceStorageKeys]?
    }

    struct Review {
        let commit: RemotePairingCommit
        let keys: RemotePairingKeys
        let reveal: RemotePairingReveal
        let head: LogHead
        let add: SignRequest?
        let publication: RemoteMembershipPublication?
    }

    private let identity: RemoteAppleDeviceIdentity
    private let account: String
    private let genesis: String
    private let now: () -> HostClock
    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let append: (String, AppendRequest) async throws -> RemoteRecoveryAppendReply
    private let refresh: (@escaping () -> Bool) async throws -> MembershipLog
    private let canSignOffState: (MembershipLog) throws -> Bool
    private var publishing = false

    init(identity: RemoteAppleDeviceIdentity, account: String, genesis: String,
        append: @escaping (String, AppendRequest) async throws -> RemoteRecoveryAppendReply,
        now: @escaping () -> HostClock, read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
        canSignOffState: @escaping (MembershipLog) throws -> Bool,
        refresh: @escaping (@escaping () -> Bool) async throws -> MembershipLog) {
        self.identity = identity
        self.account = account
        self.genesis = genesis
        self.append = append
        self.now = now
        self.read = read
        self.write = write
        self.refresh = refresh
        self.canSignOffState = canSignOffState
    }

    private func load() throws -> Saved {
        try read().map { try PropertyListDecoder().decode(Saved.self, from: $0) } ?? Saved()
    }

    private func update(_ change: (inout Saved) throws -> Void) throws {
        var next = try load()
        try change(&next)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try write(encoder.encode(next))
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

    func hasPin(host: String) throws -> Bool { try load().pins[host] != nil }

    func authenticate(host: String, id: String, proof: String, challenge: String) throws -> Session? {
        let time = now().wallMs
        guard var session = try load().sessions[host], session.host == host, session.id == id,
              Self.valid(session, at: time), proof.utf8.count == 64,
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
        session.lastUsed = time
        try update { $0.sessions[host] = session }
        return session
    }

    private static func valid(_ session: Session, at time: UInt64) -> Bool {
        time >= session.lastUsed && time - session.lastUsed < 7 * 24 * 60 * 60 * 1000
    }

    private func log(_ current: @escaping () -> Bool) async throws -> MembershipLog {
        let log = try await refresh(current)
        let device = identity.publicIdentity
        guard current(), !Task.isCancelled, log.accountId() == account, log.genesisHash() == genesis,
              log.frozen() == nil, let member = log.member(deviceId: device.deviceID),
              member.kind == "native", member.status == .active, member.roles.contains("manage"),
              member.authKey == device.authKey, member.encKey == device.encryptionKey else {
            throw RemoteChannelError.staleLink
        }
        return log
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
            return Review(commit: commit, keys: keys, reveal: reveal, head: log.head(), add: nil, publication: nil)
        }
        let publication = pending ?? RemoteMembershipPublication(log: log, persist: persist)
        let body: String
        if let entry = try publication.outstanding() {
            body = try signedObjectInfo(json: entry.entryJson).bodyJcs
        } else {
            body = try publication.prepareHost(commit: commit, hostChannelKey: PublicKeyData(alg: .ed25519,
                raw: reveal.hostChannelPublicKey), signer: id, signedAt: now().wallMs)
        }
        let add = try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: id)
        _ = try RemotePairingMembershipReview(addHost: add, commit: commit, keys: keys, reveal: reveal)
        return Review(commit: commit, keys: keys, reveal: reveal, head: log.head(), add: add, publication: publication)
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
        guard latest.head() == review.head else { throw RemoteRecoveryError.requiresReview }
        guard try canSignOffState(latest) else { throw RemotePhonePairingError.encryptionStateRequired }
        if let add = review.add, let publisher = review.publication {
            let entry: AppendRequest
            if let outstanding = try publisher.outstanding() {
                guard try signedObjectInfo(json: outstanding.entryJson).bodyJcs == add.bodyJson else {
                    throw RemoteRecoveryError.requiresReview
                }
                entry = outstanding
            } else {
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
        guard try canSignOffState(committed) else { throw RemotePhonePairingError.encryptionStateRequired }
        let state = try load()
        guard state.epoch < UInt64.max - 1 else { throw RemoteRecoveryError.invalidCheckpoint }
        let wire = try identity.pairingCertificate(commit: review.commit, keys: review.keys, reveal: review.reveal,
            entries: entries, epoch: state.epoch + 1)
        try check()
        try update {
            $0.epoch = state.epoch + 2
            $0.pins[review.commit.context.hostID] = Pin(generation: review.commit.hostTrustGeneration,
                deviceKey: review.reveal.devicePublicKey, signingKey: review.reveal.deviceSigningPublicKey,
                unlockKey: review.reveal.unlockAuthPublicKey, channelKey: review.reveal.hostChannelPublicKey)
            if review.publication != nil { $0.publication = nil }
        }
        return wire
    }

    private func storagePin(host: String, current: @escaping () -> Bool) async throws -> Pin {
        let membership = try await log(current)
        guard let pin = try load().pins[host], let registered = membership.host(hostId: host),
              registered.hostTrustGen == pin.generation,
              registered.hostKey == PublicKeyData(alg: .ed25519, raw: pin.channelKey) else {
            throw AtemStorageKeyError.unverifiedDevice
        }
        return pin
    }

    func rotate(_ wire: AtemStorageRotateWire, host: String, current: @escaping () -> Bool) async throws -> AtemSignedWire {
        let pin = try await storagePin(host: host, current: current)
        let binding = try AtemDeviceStorageKeys.binding(deviceId: host, devicePub: pin.deviceKey)
        var keys = try load().storage?[binding] ?? AtemDeviceStorageKeys(account: account, deviceId: host, devicePub: pin.deviceKey)
        guard keys.account == account, keys.deviceId == host, keys.devicePub == pin.deviceKey else {
            throw AtemStorageKeyError.identityChanged
        }
        try keys.validate(signingPublicKey: identity.publicIdentity.authKey.raw)
        return try identity.receiveStorageKey(wire, signingKey: pin.signingKey, keys: &keys) { value in
            try self.update {
                if $0.storage == nil { $0.storage = [:] }
                $0.storage?[binding] = value
            }
        }
    }

    func settle(_ signed: AtemSignedWire, host: String, abandoning: Bool, current: @escaping () -> Bool) async throws -> Bool {
        let pin = try await storagePin(host: host, current: current)
        try AtemStatementReader.verify(signed, publicKey: pin.signingKey)
        let settlement = try AtemStorageSettlement(statement: signed.statement, abandoning: abandoning)
        guard settlement.account == account, settlement.deviceId == host else { throw AtemStorageKeyError.wrongDevice }
        let binding = try AtemDeviceStorageKeys.binding(deviceId: host, devicePub: pin.deviceKey)
        guard var keys = try load().storage?[binding], keys.pending?.held.kid == settlement.kid else { return false }
        try keys.validate(signingPublicKey: identity.publicIdentity.authKey.raw)
        if abandoning { keys.pending = nil } else { keys.promotePending() }
        try update { $0.storage?[binding] = keys }
        return true
    }

    func unlock(_ wire: AtemUnlockRequestWire, host: String, current: @escaping () -> Bool,
        confirm: (RemotePhoneUnlockRequest) async -> Bool) async throws -> AtemUnlockGrantWire {
        let pin = try await storagePin(host: host, current: current)
        try AtemStatementReader.verify(wire.signed, publicKey: pin.unlockKey)
        let request = try AtemUnlockRequest(statement: wire.request)
        guard request.account == account, request.deviceId == host else { throw AtemStorageKeyError.wrongDevice }
        let ephemeral = try Curve25519.KeyAgreement.PublicKey(rawRepresentation: request.ephemeralPublicKey)
        _ = try Curve25519.KeyAgreement.PrivateKey().sharedSecretFromKeyAgreement(with: ephemeral)
        let binding = try AtemDeviceStorageKeys.binding(deviceId: host, devicePub: pin.deviceKey)
        func keys() throws -> AtemDeviceStorageKeys {
            guard let keys = try load().storage?[binding], keys.account == account, keys.deviceId == host,
                  keys.devicePub == pin.deviceKey, keys.held(kid: request.storageKid) != nil else { throw AtemStorageKeyError.unavailableKey }
            try keys.validate(signingPublicKey: identity.publicIdentity.authKey.raw)
            return keys
        }
        let started = now()
        func checkTime(_ clock: HostClock) throws {
            let seconds = clock.wallMs / 1000
            guard max(seconds, request.time) - min(seconds, request.time) <= 300, clock.bootId == started.bootId,
                  clock.monoMs >= started.monoMs, clock.monoMs - started.monoMs < 180_000 else {
                throw AtemStorageKeyError.staleRequest
            }
        }
        try checkTime(started)
        let review = try RemotePhoneUnlockRequest(host: host, bootID: request.bootId, previousUnlock: keys().lastUnlock)
        guard await confirm(review), current(), !Task.isCancelled else { throw RemoteOwnerAuthenticationError.denied }
        guard try await storagePin(host: host, current: current) == pin else { throw AtemStorageKeyError.identityChanged }
        let clock = now()
        try checkTime(clock)
        var latest = try keys()
        return try identity.grantStorageUnlock(wire, request: request, at: clock.wallMs / 1000, keys: &latest) { value in
            try self.update { $0.storage?[binding] = value }
        }
    }
}
