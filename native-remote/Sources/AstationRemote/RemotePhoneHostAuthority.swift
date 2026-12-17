import AtemClient
import CryptoKit
import Foundation
import Security

public enum RemoteHostStorageStatus: String {
    case unpairedHere, awaitingKey, awaitingConfirmation, confirmed, replacementPending
}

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
        var verifiedAt: UInt64?
    }

    private struct Saved: Codable {
        var epoch: UInt64 = 0
        var sessions: [String: Session] = [:]
        var pins: [String: Pin] = [:]
        var publication: Data?
        var storage: [String: AtemDeviceStorageKeys]?
        var encryption: RemotePhoneEncryptionRecord?
        var completion: AcceptedCompletion?
    }

    private struct AcceptedCompletion: Codable, Equatable {
        let signed: AtemSignedWire
        let host: String
        let pin: Pin
    }

    struct Review {
        let commit: RemotePairingCommit
        let keys: RemotePairingKeys
        let reveal: RemotePairingReveal
        let head: LogHead
        let add: SignRequest?
        let publication: RemoteMembershipPublication?
        let encryption: RemotePhoneEncryptionRecord?
        let inherited: RemoteAccountEncryptionMode?
        let backupKid: String?
    }

    private let identity: RemoteAppleDeviceIdentity
    private let account: String
    private let genesis: String
    private let now: () -> HostClock
    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let append: (String, AppendRequest) async throws -> RemoteRecoveryAppendReply
    private let recordDirectFence: (MembershipLog, String, UInt64) throws -> Bool
    private let routePolicy: (MembershipLog, String) throws -> Bool
    private let localMembership: () throws -> MembershipLog
    private let refresh: (@escaping () -> Bool) async throws -> MembershipLog
    private let accountKey: (MembershipLog) throws -> AccountKey?
    private let inheritedEncryption: (MembershipLog) throws -> RemoteAccountEncryptionMode?
    private let canSignMembership: (MembershipLog) throws -> Void
    private var publishing = false

    init(identity: RemoteAppleDeviceIdentity, account: String, genesis: String,
        append: @escaping (String, AppendRequest) async throws -> RemoteRecoveryAppendReply,
        now: @escaping () -> HostClock, read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
        accountKey: @escaping (MembershipLog) throws -> AccountKey?,
        inheritedEncryption: @escaping (MembershipLog) throws -> RemoteAccountEncryptionMode? = { _ in nil },
        canSignMembership: @escaping (MembershipLog) throws -> Void = { _ in },
        routePolicy: @escaping (MembershipLog, String) throws -> Bool = { _, _ in false },
        recordDirectFence: @escaping (MembershipLog, String, UInt64) throws -> Bool = { _, _, _ in false },
        localMembership: @escaping () throws -> MembershipLog,
        refresh: @escaping (@escaping () -> Bool) async throws -> MembershipLog) {
        self.identity = identity
        self.account = account
        self.genesis = genesis
        self.recordDirectFence = recordDirectFence
        self.routePolicy = routePolicy
        self.localMembership = localMembership
        self.append = append
        self.now = now
        self.read = read
        self.write = write
        self.refresh = refresh
        self.accountKey = accountKey
        self.inheritedEncryption = inheritedEncryption
        self.canSignMembership = canSignMembership
    }

    private func load() throws -> Saved {
        try read().map { try PropertyListDecoder().decode(Saved.self, from: $0) } ?? Saved()
    }

    func hasOutstanding(in log: MembershipLog) throws -> Bool {
        guard let bytes = try load().publication else { return false }
        let publication = try RemoteMembershipPublication(checkpoint: bytes, accountID: account,
            genesisHash: genesis, now: now(), persist: { _ in })
        guard log.entries().starts(with: publication.entries) else { throw RemoteRecoveryError.requiresReview }
        return try !publication.requiresRefresh && publication.outstanding()?.expected == log.head()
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
    var hasEncryptionOperation: Bool { (try? load().encryption) != nil }

    func session(host: String, id: String) throws -> Session? {
        guard let session = try load().sessions[host], session.host == host, session.id == id,
              Self.valid(session, at: now().wallMs) else { return nil }
        return session
    }

    func hasVerifiedPolicyPin(host: String, in log: MembershipLog) throws -> Bool {
        do { _ = try verifiedPin(in: log, host: host); return true }
        catch AtemStorageKeyError.unverifiedDevice { return false }
    }

    func storageStatus(host: String, trust: UInt64, in log: MembershipLog) throws -> RemoteHostStorageStatus {
        try requireManager(in: log)
        guard let registered = log.host(hostId: host), registered.hostTrustGen == trust else {
            throw RemoteRecoveryError.requiresReview
        }
        let saved = try load()
        let pin: Pin
        do { pin = try verifiedPin(in: log, host: host, saved: saved) }
        catch AtemStorageKeyError.unverifiedDevice { return .unpairedHere }
        let binding = try AtemDeviceStorageKeys.binding(deviceId: host, devicePub: pin.deviceKey)
        guard let keys = saved.storage?[binding] else { return .awaitingKey }
        guard keys.account == account, keys.deviceId == host, keys.devicePub == pin.deviceKey else {
            throw RemoteRecoveryError.invalidCheckpoint
        }
        try keys.validate(signingPublicKey: identity.publicIdentity.authKey.raw)
        switch (keys.current, keys.pending) {
        case (nil, nil): return .awaitingKey
        case (nil, _?): return .awaitingConfirmation
        case (_?, nil): return .confirmed
        case (_?, _?): return .replacementPending
        }
    }

    func acceptedRoute(_ route: RemoteStationRoute.Context, _ receipt: RemoteStationRoute.Acceptance) throws -> Bool {
        guard !route.relayOnly, !receipt.relayOnly, receipt.directBlocked else { return false }
        let log = try localMembership()
        try requireManager(in: log)
        let pin = try verifiedPin(in: log, host: route.atem)
        guard route.anchor == .init(account: account, genesis: genesis, host: route.atem, trust: pin.generation) else { return false }
        return try recordDirectFence(log, route.atem, receipt.policyRevision)
    }

    func stationRouteSelection(host: String) throws -> (anchor: RemoteStationRoute.Anchor, relayOnly: Bool) {
        let membership = try localMembership()
        try requireManager(in: membership)
        let pin = try verifiedPin(in: membership, host: host)
        return (.init(account: account, genesis: genesis, host: host, trust: pin.generation), try routePolicy(membership, host))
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
        let encryption = try checkedEncryption(in: load(), log: log)
        let inherited = encryption == nil ? try inheritedEncryption(log) : nil
        let backupKid = try accountKey(log)?.kid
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
                encryption: encryption, inherited: inherited, backupKid: backupKid)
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
        return Review(commit: commit, keys: keys, reveal: reveal, head: log.head(), add: add, publication: publication,
            encryption: encryption, inherited: inherited, backupKid: backupKid)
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
        guard try checkedEncryption(in: load(), log: latest) == review.encryption,
              try review.encryption != nil || inheritedEncryption(latest) == review.inherited,
              try accountKey(latest)?.kid == review.backupKid else { throw RemoteRecoveryError.requiresReview }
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
        let state = try load()
        let record = try checkedEncryption(in: state, log: committed)
        guard record == review.encryption, try record != nil || inheritedEncryption(committed) == review.inherited,
              try accountKey(committed)?.kid == review.backupKid else {
            throw RemoteRecoveryError.requiresReview
        }
        guard state.epoch < UInt64.max - 1 else { throw RemoteRecoveryError.invalidCheckpoint }
        let epoch = state.epoch + 2
        // A promoted manager starts from the state another manager handed off, under its own epoch.
        let mode = record?.mode ?? review.inherited ?? .off
        let grantKid = record?.grantKid ?? (mode == .off ? nil : review.backupKid)
        let signed = try identity.accountState(account: account, mode: mode, kid: grantKid, epoch: epoch)
        var grants: [AtemGrantWire] = []
        if let kid = grantKid {
            guard let key = try accountKey(committed), key.kid == kid else { throw RemotePhonePairingError.encryptionStateRequired }
            grants.append(try identity.accountGrant(account: account, host: review.commit.context.hostID,
                publicKey: review.reveal.devicePublicKey, kid: kid, key: key.k))
        }
        let wire = try identity.pairingCertificate(commit: review.commit, keys: review.keys, reveal: review.reveal,
            entries: entries, epoch: state.epoch + 1, state: signed, grants: grants)
        try check()
        try update {
            $0.epoch = epoch
            if let kid = review.backupKid {
                // The owner's safety-code approval commits the initial signed Off state with the host pin.
                $0.encryption = RemotePhoneEncryptionRecord(mode: mode, operationKid: kid,
                    started: record?.started ?? epoch, epoch: epoch, signed: signed, completion: record?.completion)
            }
            $0.pins[review.commit.context.hostID] = Pin(generation: review.commit.hostTrustGeneration,
                deviceKey: review.reveal.devicePublicKey, signingKey: review.reveal.deviceSigningPublicKey,
                unlockKey: review.reveal.unlockAuthPublicKey, channelKey: review.reveal.hostChannelPublicKey, verifiedAt: state.epoch + 1)
            if $0.completion?.host == review.commit.context.hostID { $0.completion = nil }
            if review.publication != nil { $0.publication = nil }
        }
        return wire
    }

    private func storagePin(host: String, current: @escaping () -> Bool) async throws -> Pin {
        let membership = try await log(current)
        return try verifiedPin(in: membership, host: host)
    }

    private func verifiedPin(in membership: MembershipLog, host: String, saved: Saved? = nil) throws -> Pin {
        guard let pin = try (saved ?? load()).pins[host], let registered = membership.host(hostId: host),
              registered.hostTrustGen == pin.generation,
              registered.hostKey == PublicKeyData(alg: .ed25519, raw: pin.channelKey) else {
            throw AtemStorageKeyError.unverifiedDevice
        }
        return pin
    }

    private func checkedEncryption(in saved: Saved, log: MembershipLog) throws -> RemotePhoneEncryptionRecord? {
        let key = try accountKey(log)
        guard let record = saved.encryption else { return nil }
        try record.validate(account: account, signingKey: identity.publicIdentity.authKey.raw, through: saved.epoch)
        guard key?.kid == record.operationKid else { throw RemotePhonePairingError.encryptionStateRequired }
        return record
    }

    func encryptionMode(in log: MembershipLog) throws -> RemoteAccountEncryptionMode? {
        try checkedEncryption(in: load(), log: log)?.mode ?? inheritedEncryption(log)
    }

    func encryptionRecoveryKey(from mode: RemoteAccountEncryptionMode, current: @escaping () -> Bool,
        confirm: () async -> Bool) async throws -> String {
        let reviewed = try await log(current)
        let head = reviewed.head()
        guard mode != .off, let record = try checkedEncryption(in: load(), log: reviewed), record.mode == mode,
              let kid = record.grantKid else { throw RemoteRecoveryError.requiresReview }
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let latest = try await log(current)
        guard latest.head() == head, try checkedEncryption(in: load(), log: latest) == record,
              let key = try accountKey(latest), key.kid == kid else { throw RemoteRecoveryError.requiresReview }
        return try AtemE2ECrypto.encryptionRecoveryKey(key.k, kid: kid)
    }

    func setEncryption(from expected: RemoteAccountEncryptionMode, current: @escaping () -> Bool,
        confirm: () async -> Bool) async throws {
        let reviewed = try await log(current)
        let head = reviewed.head()
        let previous = try checkedEncryption(in: load(), log: reviewed)
        // An account never leaves On (Atem #130), so only Off can change, toward Enabling.
        guard expected == previous?.mode, expected == .off,
              let key = try accountKey(reviewed) else { throw RemoteRecoveryError.requiresReview }
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let latest = try await log(current)
        guard head == latest.head(), try accountKey(latest) == key, current(), !Task.isCancelled else {
            throw RemoteRecoveryError.requiresReview
        }
        try update { state in
            guard try checkedEncryption(in: state, log: latest) == previous, state.epoch < UInt64.max else {
                throw RemoteRecoveryError.requiresReview
            }
            let mode = RemoteAccountEncryptionMode.enabling
            let next = state.epoch + 1
            let signed = try identity.accountState(account: account, mode: mode, kid: key.kid, epoch: next)
            // The current high-water mark bounds every host verified before pin epochs were recorded.
            for host in state.pins.keys where state.pins[host]?.verifiedAt == nil {
                state.pins[host]?.verifiedAt = state.epoch
            }
            state.encryption = RemotePhoneEncryptionRecord(mode: mode, operationKid: key.kid, started: next, epoch: next, signed: signed)
            state.epoch = next
        }
    }

    func hostState(host: String, current: @escaping () -> Bool) async throws -> AtemSignedWire? {
        let log = try await log(current)
        _ = try verifiedPin(in: log, host: host)
        return try checkedEncryption(in: load(), log: log)?.signed
    }

    func keyGrant(host: String, publicKey: Data, current: @escaping () -> Bool) async throws -> AtemGrantWire {
        let log = try await log(current)
        let pin = try verifiedPin(in: log, host: host)
        guard pin.deviceKey == publicKey, let record = try checkedEncryption(in: load(), log: log),
              let key = try accountKey(log), key.kid == record.grantKid else { throw RemotePhonePairingError.encryptionStateRequired }
        return try identity.accountGrant(account: account, host: host, publicKey: pin.deviceKey, kid: key.kid, key: key.k)
    }

    // Save the report before any membership fetch. A host may close its connection as soon as it sends this frame.
    func acceptEncryption(_ signed: AtemSignedWire, host: String, mode: String, kid: String) throws {
        let state = try load()
        guard let pin = state.pins[host], let policy = state.encryption else { throw AtemMigrationError.revokedDevice }
        try policy.validate(account: account, signingKey: identity.publicIdentity.authKey.raw, through: state.epoch)
        try AtemStatementReader.verify(signed, publicKey: pin.signingKey)
        let report = try AtemMigrationCompletion(signed)
        guard report.account == account, report.deviceId == host, report.target == mode, report.kid == kid,
              policy.operationKid == kid, report.stateEpoch >= policy.started,
              let verified = pin.verifiedAt, report.stateEpoch >= verified,
              report.stateEpoch <= policy.epoch else { throw AtemMigrationError.staleMigration }
        if policy.mode.rawValue == mode { return }
        guard policy.mode == (mode == "on" ? .enabling : .disabling) else { throw AtemMigrationError.staleMigration }
        let accepted = AcceptedCompletion(signed: signed, host: host, pin: pin)
        if state.completion != accepted { try update { $0.completion = accepted } }
    }

    /// Resume independently of the reporting socket, rechecking the host against the current signed membership.
    func finishAcceptedEncryption(current: @escaping () -> Bool) async throws -> Bool {
        guard let accepted = try load().completion else { return false }
        let log = try await log(current)
        let state = try load()
        guard current(), state.completion == accepted else { return false }
        guard state.pins[accepted.host] == accepted.pin, let host = log.host(hostId: accepted.host),
              host.hostTrustGen == accepted.pin.generation,
              host.hostKey == PublicKeyData(alg: .ed25519, raw: accepted.pin.channelKey) else {
            try update { $0.completion = nil }
            return false
        }
        let report = try AtemMigrationCompletion(accepted.signed)
        guard let previous = try checkedEncryption(in: state, log: log), let key = try accountKey(log),
              let final = RemoteAccountEncryptionMode(rawValue: report.target),
              previous.mode == (final == .on ? .enabling : .disabling), previous.operationKid == report.kid,
              report.stateEpoch >= previous.started, report.stateEpoch <= previous.epoch,
              state.epoch < UInt64.max else { throw AtemMigrationError.staleMigration }
        do { try report.verifyKey(id: key.kid, bytes: key.k) }
        catch AtemMigrationError.invalidCompletion {
            try update { $0.completion = nil }
            return false
        }
        let epoch = state.epoch + 1
        let result = try identity.accountState(account: account, mode: final, kid: final == .off ? nil : key.kid, epoch: epoch)
        try update {
            $0.encryption = RemotePhoneEncryptionRecord(mode: final, operationKid: key.kid, started: previous.started,
                epoch: epoch, signed: result, completion: accepted.signed)
            $0.epoch = epoch
            $0.completion = nil
        }
        return true
    }

    func isReplicaState(_ frame: RawFields) -> Bool {
        guard frame.string("data_account") == account, let mode = frame.string("mode"),
              RemoteAccountEncryptionMode(rawValue: mode) != nil else { return false }
        if mode == "off" { return frame.values["kid"] == Data("null".utf8) }
        return frame.string("kid").map(AtemStatementReader.validKid) == true
    }

    /// The Station's replica can request publication. Only the locally approved record supplies the mode and key ID.
    func stationUpdate(_ frame: RawFields, current: @escaping () -> Bool) async throws -> String? {
        guard isReplicaState(frame), let reported = frame.string("mode") else { return nil }
        let log = try await log(current)
        guard let record = try checkedEncryption(in: load(), log: log),
              reported != record.mode.rawValue || frame.string("kid") != record.grantKid else { return nil }
        // Initial Off authorizes a plaintext pairing. Only a completed decryption can replay that transition to Station.
        if record.mode == .off && record.completion == nil { return nil }
        var mode = record.mode
        if mode == .on && (reported == "off" || reported == "on") { mode = .enabling }
        if mode == .off && reported == "on" { mode = .disabling }
        return try RemoteEnrollmentCoding.json(["type": "relayEncryptionSet", "mode": mode.rawValue, "kid": record.operationKid])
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
