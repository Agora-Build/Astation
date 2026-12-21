import AtemClient
import CryptoKit
import Foundation

/// A current manager seals the account keys, its signed account state and its custody copies (the bridge) to
/// another manager's enrolled X25519 key. Station checks the signer against the list and keeps only the latest
/// copy per target; the target verifies everything again before use.
public struct RemoteManagerHandoff: Codable, Equatable, Sendable {
    struct Context: Codable, Equatable, Sendable {
        let version: Int
        let account: String
        let genesis: String
        let signer: String
        let target: String
        let seq: UInt64
        let head: String
    }
    /// A signed `atem-account-state-v1` as handoffs and the Station carry it: both fields unpadded base64url.
    struct State: Codable, Equatable, Sendable {
        let statement: String
        let signature: String

        init(_ wire: AtemSignedWire) {
            statement = RemoteEnrollmentCoding.text(wire.statement)
            signature = RemoteEnrollmentCoding.text(wire.signature)
        }

        /// Exactly the two fields, an 8 KiB statement at most and a 64-byte signature.
        static func parse(_ text: String) throws -> AtemSignedWire {
            let value = try RemoteEnrollmentCoding.parse(Self.self, text)
            return AtemSignedWire(statement: try RemoteEnrollmentCoding.bytes(value.statement, maximum: 8192),
                signature: try RemoteEnrollmentCoding.bytes(value.signature, count: 64))
        }
    }
    struct Payload: Codable {
        let keys: [RemoteDeviceEnrollmentHandoff.Key]
        let state: State?
        let custody: [RemoteCustodyBridge]
    }

    let context: Context
    let enc: String
    let ciphertext: String
    let sig: String

    static let version = 2
    static let label = "astation-manager-handoff-v2"
    /// The list's limit on current hosts: one bridge each.
    static let maximumHosts = 64
    /// 32 keys with 128-byte kids, an 8 KiB state and 64 bridges at their largest come to about 148 KB.
    public static let maximumPayloadBytes = 163_840
    /// The wire object: the ciphertext's base64url and the context.
    static let maximumBytes = 229_376
    public var target: String { context.target }
    public var signer: String { context.signer }
    public var seq: UInt64 { context.seq }

    public func json() throws -> String { try RemoteEnrollmentCoding.json(self) }

    public init(json: String) throws {
        self = try RemoteEnrollmentCoding.parse(Self.self, json, maximum: Self.maximumBytes)
        try validateShape()
    }

    private init(context: Context, enc: String, ciphertext: String, sig: String) {
        self.context = context; self.enc = enc; self.ciphertext = ciphertext; self.sig = sig
    }

    /// `state` is the signer's current `atem-account-state-v1`; nil when it holds none to share. `custody` is
    /// the bridge for `target` (`RemoteCustodyHandover.bridges`), already checked with the core and `fit`.
    @MainActor
    public static func seal(log: MembershipLog, signer: String, target: String, keys: [AccountKey],
        state: AtemSignedWire?, custody: [RemoteCustodyBridge], sign: (Data) throws -> Data) throws -> Self {
        let head = log.head()
        guard signer != target, isManager(signer, in: log), isManager(target, in: log),
              let recipient = log.member(deviceId: target)?.encKey, recipient.alg == .x25519 else {
            throw RemoteRecoveryError.requiresReview
        }
        try checkKeys(keys)
        try checkCustody(custody)
        let context = Context(version: version, account: log.accountId(), genesis: log.genesisHash(), signer: signer,
            target: target, seq: head.seq, head: head.hash)
        let plaintext = try payloadBytes(keys: keys, state: state, custody: custody)
        guard plaintext.count <= maximumPayloadBytes else { throw RemoteDeviceEnrollmentError.invalidMessage }
        var sender = try HPKE.Sender(recipientKey: Curve25519.KeyAgreement.PublicKey(rawRepresentation: recipient.raw),
            ciphersuite: .Curve25519_SHA256_ChachaPoly, info: info(context))
        let enc = RemoteEnrollmentCoding.text(sender.encapsulatedKey)
        let ciphertext = RemoteEnrollmentCoding.text(try sender.seal(plaintext, authenticating: aad(context)))
        let signature = try RemoteP256Signature.normalize(sign(signingInput(context, enc, ciphertext)))
        let sealed = Self(context: context, enc: enc, ciphertext: ciphertext, sig: RemoteEnrollmentCoding.text(signature))
        try sealed.verify(in: log)
        return sealed
    }

    /// What of `custody` a handoff with `keys` and `state` can carry, in order: a bridge `checkCustody` would
    /// refuse, or one that would take the sealed part past `maximum`, is left out with its code.
    public static func fit(_ custody: [RemoteCustodyBridge], keys: [AccountKey], state: AtemSignedWire?,
        maximum: Int = maximumPayloadBytes) throws -> RemoteCustodyBridging {
        var size = try payloadBytes(keys: keys, state: state, custody: []).count
        var hosts = Set<String>()
        var kept: [RemoteCustodyBridge] = []
        var leftOut: [RemoteCustodyRefusal] = []
        for bridge in custody {
            let host = (try? bridge.host()) ?? ""
            if let problem = bridge.problem() {
                leftOut.append(.init(host: host, code: problem))
            } else if !hosts.insert(host).inserted {
                leftOut.append(.init(host: host, code: "duplicate"))
            } else if kept.count == maximumHosts {
                leftOut.append(.init(host: host, code: "too_many"))
            } else {
                // Each element after the first adds a comma.
                let added = try bridge.encodedBytes() + (kept.isEmpty ? 0 : 1)
                guard size + added <= maximum else {
                    leftOut.append(.init(host: host, code: "too_large"))
                    continue
                }
                size += added
                kept.append(bridge)
            }
        }
        return .init(bridges: kept, leftOut: leftOut)
    }

    private static func payloadBytes(keys: [AccountKey], state: AtemSignedWire?, custody: [RemoteCustodyBridge]) throws -> Data {
        let payload = Payload(keys: keys.map { .init(kid: $0.kid, k: RemoteEnrollmentCoding.text($0.k)) },
            state: state.map(State.init), custody: custody)
        return Data(try RemoteEnrollmentCoding.json(payload).utf8)
    }

    /// Verifies the signer and the anchoring head against the target's own verified list,
    /// then opens the payload with the target's X25519 key.
    @MainActor
    func open(log: MembershipLog, identity: RemoteDevicePublicIdentity,
        decrypt: (Data, Data, Data, Data) throws -> Data) throws -> RemoteManagerAuthority {
        try verify(in: log)
        guard context.target == identity.deviceID, let member = log.member(deviceId: identity.deviceID),
              member.authKey == identity.authKey, member.encKey == identity.encryptionKey else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let plaintext = try decrypt(RemoteEnrollmentCoding.bytes(enc, count: 32), ciphertextBytes(),
            Self.info(context), Self.aad(context))
        guard let text = String(data: plaintext, encoding: .utf8) else { throw RemoteDeviceEnrollmentError.invalidMessage }
        let payload = try RemoteEnrollmentCoding.parse(Payload.self, text, maximum: Self.maximumPayloadBytes)
        let keys = try payload.keys.map { AccountKey(kid: $0.kid, k: try RemoteEnrollmentCoding.bytes($0.k, count: 32)) }
        try Self.checkKeys(keys)
        try Self.checkCustody(payload.custody)
        let state = try payload.state.map {
            AtemSignedWire(statement: try RemoteEnrollmentCoding.bytes($0.statement, maximum: 8192),
                signature: try RemoteEnrollmentCoding.bytes($0.signature, count: 64))
        }
        return RemoteManagerAuthority(handoff: self, keys: payload.keys, state: state, custody: payload.custody,
            opened: RemoteManagerAuthority.handedMode(state, signer: context.signer, in: log))
    }

    @MainActor
    func verify(in log: MembershipLog) throws {
        try verifyAnchor(in: log)
        guard Self.isManager(context.signer, in: log), Self.isManager(context.target, in: log),
              let signer = log.member(deviceId: context.signer) else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        try RemoteManagerAccessRequest.verify(key: signer.authKey, sig: sig,
            input: Self.signingInput(context, enc, ciphertext))
    }

    /// The account, genesis and anchoring head: what still holds once the signer stops managing.
    @MainActor
    func verifyAnchor(in log: MembershipLog) throws {
        try validateShape()
        guard context.account == log.accountId(), context.genesis == log.genesisHash(), log.frozen() == nil,
              context.seq <= log.head().seq,
              try signedObjectInfo(json: log.entries()[Int(context.seq) - 1]).entryHash == context.head else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
    }

    private func validateShape() throws {
        guard context.version == Self.version, context.seq >= 1, context.seq <= 9_007_199_254_740_991,
              context.signer != context.target, RemoteRecoveryKit.validHash(context.genesis),
              RemoteRecoveryKit.validHash(context.head) else { throw RemoteDeviceEnrollmentError.invalidMessage }
        _ = try RemoteEnrollmentCoding.bytes(enc, count: 32)
        _ = try RemoteEnrollmentCoding.bytes(sig, count: 64)
        _ = try ciphertextBytes()
    }

    /// The mode and kid a signed account state from the manager `signer` vouches for on `log`, by the rule a phone
    /// restored from the Recovery Kit reads the Station's copy with. A manager compares it with its own state.
    @MainActor
    public static func vouchedState(_ state: AtemSignedWire, signer: String, in log: MembershipLog)
        -> (mode: RemoteAccountEncryptionMode, kid: String)? {
        RemoteManagerAuthority.stationMode(state, signer: signer, in: log).map { ($0.mode, $0.kid) }
    }

    @MainActor
    static func isManager(_ device: String, in log: MembershipLog) -> Bool {
        guard let member = log.member(deviceId: device) else { return false }
        return member.kind == "native" && member.status == .active && member.roles.contains("manage") && member.authKey.alg == .p256
    }

    private func ciphertextBytes() throws -> Data {
        let bytes = try RemoteEnrollmentCoding.bytes(ciphertext, maximum: Self.maximumPayloadBytes + 16)
        guard bytes.count >= 16 else { throw RemoteDeviceEnrollmentError.invalidMessage }
        return bytes
    }

    /// An account without a `k_backup` has no keys to hand off yet.
    static func checkKeys(_ keys: [AccountKey]) throws {
        guard keys.count <= 32, Set(keys.map(\.kid)).count == keys.count,
              keys.allSatisfy({ RemoteRecoveryKit.validID($0.kid) && $0.k.count == 32 }) else {
            throw RemoteDeviceEnrollmentError.invalidMessage
        }
    }

    /// At most one bridge per current host, each a host's copy of a size an honest host writes, with a 32-byte key.
    static func checkCustody(_ custody: [RemoteCustodyBridge]) throws {
        var hosts = Set<String>()
        guard custody.count <= maximumHosts, custody.allSatisfy({ bridge in
            bridge.problem() == nil && (try? bridge.host()).map { hosts.insert($0).inserted } == true
        }) else { throw RemoteDeviceEnrollmentError.invalidMessage }
    }

    private static func info(_ context: Context) -> Data {
        encodeFields(fields: ["astation-manager-handoff-hpke-v2", context.account, context.genesis, context.signer,
                              context.target].map { Data($0.utf8) })
    }
    private static func aad(_ context: Context) throws -> Data { Data(try RemoteEnrollmentCoding.json(context).utf8) }
    static func signingInput(_ context: Context, _ enc: String, _ ciphertext: String) throws -> Data {
        encodeFields(fields: [Data(label.utf8), try aad(context), Data(enc.utf8), Data(ciphertext.utf8)])
    }
}

/// What a promoted manager may do with its opened handoff at the current list head.
public enum RemoteManagerReadiness: Equatable {
    /// `key` is nil only for an account without a `k_backup`, whose mode is `off`.
    case ready(mode: RemoteAccountEncryptionMode, key: AccountKey?)
    /// The keys are current, but this device holds neither its own signed state nor a handed `enabling` or `on`
    /// state that verified when it opened the handoff.
    case waitingForEncryption
    /// A newer `k_backup` kid this device doesn't hold, or it no longer manages under its own keys: a new handoff
    /// is required.
    case stale
}

public enum RemoteManagerActivation: Equatable {
    /// The signed list does not grant this device `manage` yet.
    case notManager
    /// `manage` is granted, but no current manager has handed off the account keys yet.
    case waitingForHandoff
    /// The keys are current. A manager must turn on encryption or hand off its current state.
    case waitingForEncryption
    /// The account keys rotated. Another manager must hand off again.
    case staleHandoff
    case ready

    init(_ readiness: RemoteManagerReadiness) {
        switch readiness {
        case .ready: self = .ready
        case .waitingForEncryption: self = .waitingForEncryption
        case .stale: self = .staleHandoff
        }
    }
}

/// Kept only in the promoted device's protected storage.
struct RemoteManagerAuthority: Codable, Equatable {
    /// What the handed state vouched for when this device opened the handoff, its signer then a current manager.
    struct Opened: Codable, Equatable {
        let mode: RemoteAccountEncryptionMode
        let kid: String
    }

    let handoff: RemoteManagerHandoff
    let keys: [RemoteDeviceEnrollmentHandoff.Key]
    let state: AtemSignedWire?
    /// The signer's bridge: the copies this device holds as a custodian until hosts seal it its own.
    let custody: [RemoteCustodyBridge]
    /// Nil when `state` didn't verify at opening; such a state is never used.
    let opened: Opened?

    /// Atem's interim rule (Atem #120), once opened. The handoff was verified then, so it doesn't depend on its signer
    /// staying a manager: this device must still manage under its own keys, and hold a key for every kid of the
    /// newest `k_backup`, each the first 4 bytes of its key's SHA-256. With no `k_backup` the mode is `off`.
    /// Otherwise it is this device's `own` signed mode for the first kid, or else the handed one from opening,
    /// while the state still verifies or its signer no longer manages.
    @MainActor
    func readiness(in log: MembershipLog, identity: RemoteDevicePublicIdentity,
        own: RemoteAccountEncryptionMode? = nil) -> RemoteManagerReadiness {
        guard (try? handoff.verifyAnchor(in: log)) != nil, handoff.target == identity.deviceID,
              RemoteManagerHandoff.isManager(identity.deviceID, in: log),
              let member = log.member(deviceId: identity.deviceID), member.authKey == identity.authKey,
              member.encKey == identity.encryptionKey else { return .stale }
        guard let backup = log.kBackup() else { return .ready(mode: .off, key: nil) }
        guard let kid = backup.kids.first, let key = Self.currentKey(kids: backup.kids, in: keys) else { return .stale }
        if let own { return .ready(mode: own, key: key) }
        guard let opened, opened.kid == kid, !RemoteManagerHandoff.isManager(handoff.signer, in: log)
                || Self.handedMode(state, signer: handoff.signer, in: log) == opened else { return .waitingForEncryption }
        return .ready(mode: opened.mode, key: key)
    }

    /// The key for `kids`' first, when every one of them is in `keys` and matches its key.
    static func currentKey(kids: [String], in keys: [RemoteDeviceEnrollmentHandoff.Key]) -> AccountKey? {
        var first: AccountKey?
        for kid in kids {
            guard let saved = keys.first(where: { $0.kid == kid }),
                  let bytes = try? RemoteEnrollmentCoding.bytes(saved.k, count: 32),
                  SHA256.hash(data: bytes).prefix(4).map({ String(format: "%02x", $0) }).joined() == kid else { return nil }
            if first == nil { first = AccountKey(kid: kid, k: bytes) }
        }
        return first
    }

    /// What `state` vouches for under `signer`'s `auth_key` on `log`: this account and the newest `k_backup`'s first
    /// kid, in `enabling` or `on`.
    @MainActor
    static func handedMode(_ state: AtemSignedWire?, signer: String, in log: MembershipLog) -> Opened? {
        guard let state, let kid = log.kBackup()?.kids.first, let member = log.member(deviceId: signer),
              AtemE2ECrypto.verifyP256Signature(state.signature, message: state.statement, publicKey: member.authKey.raw),
              let fields = try? AtemStatementReader.fields(state.statement, label: "atem-account-state-v1", count: 6),
              (try? AtemStatementReader.text(fields[1])) == log.accountId(),
              (try? AtemStatementReader.number(fields[2])) == 1,
              let text = try? AtemStatementReader.text(fields[3]),
              let mode = RemoteAccountEncryptionMode(rawValue: text), mode == .enabling || mode == .on,
              (try? AtemStatementReader.text(fields[4])) == kid,
              (try? AtemStatementReader.number(fields[5])) != nil else { return nil }
        return Opened(mode: mode, kid: kid)
    }

    /// What a copy the Station keeps vouches for: `handedMode`, while `signer` is a current manager (Atem's interim
    /// rule). Station's word that it is current never counts.
    @MainActor
    static func stationMode(_ state: AtemSignedWire?, signer: String, in log: MembershipLog) -> Opened? {
        RemoteManagerHandoff.isManager(signer, in: log) ? handedMode(state, signer: signer, in: log) : nil
    }
}

extension RemoteManagerReadiness {
    /// A promoted or restored device's readiness from everything it holds: ready from any, else waiting for encryption
    /// with current keys, else stale. Nil when it holds nothing.
    static func best(_ candidates: [RemoteManagerReadiness?]) -> RemoteManagerReadiness? {
        let held = candidates.compactMap { $0 }
        if let ready = held.first(where: { if case .ready = $0 { return true } else { return false } }) { return ready }
        return held.contains(.waitingForEncryption) ? .waitingForEncryption : held.first
    }
}

/// Kept only in the protected storage of a device restored from the Recovery Kit, which may be the account's only
/// manager: the current account keys its Kit opened, and the signed state of another current manager the Station kept
/// when it last checked, with that manager's ID.
struct RemoteKitManagerAuthority: Codable, Equatable {
    let keys: [RemoteDeviceEnrollmentHandoff.Key]
    let signer: String?
    let state: AtemSignedWire?

    init(keys: [AccountKey], signer: String?, state: AtemSignedWire?) {
        self.keys = keys.map { .init(kid: $0.kid, k: RemoteEnrollmentCoding.text($0.k)) }
        self.signer = signer
        self.state = state
    }

    /// Atem's interim rule (Atem #120) for keys the Kit opened. This device must manage under its own keys and hold a
    /// key for every kid of the newest `k_backup`, each the first 4 bytes of its key's SHA-256. With no `k_backup` the
    /// mode is `off`. Otherwise it is this device's `own` signed mode for the first kid, or else the Station's copy
    /// while its signer is a current manager whose `auth_key` signed it. Nothing else counts.
    @MainActor
    func readiness(in log: MembershipLog, identity: RemoteDevicePublicIdentity,
        own: RemoteAccountEncryptionMode? = nil) -> RemoteManagerReadiness {
        guard log.frozen() == nil, RemoteManagerHandoff.isManager(identity.deviceID, in: log),
              let member = log.member(deviceId: identity.deviceID), member.authKey == identity.authKey,
              member.encKey == identity.encryptionKey else { return .stale }
        guard let backup = log.kBackup() else { return .ready(mode: .off, key: nil) }
        guard let key = RemoteManagerAuthority.currentKey(kids: backup.kids, in: keys) else { return .stale }
        if let own { return .ready(mode: own, key: key) }
        guard let signer, signer != identity.deviceID,
              let copy = RemoteManagerAuthority.stationMode(state, signer: signer, in: log) else { return .waitingForEncryption }
        return .ready(mode: copy.mode, key: key)
    }

    /// The copy among `copies` (by signer) this device would use on `log`: an On state before an Enabling one.
    @MainActor
    static func choose(_ copies: [String: AtemSignedWire], in log: MembershipLog,
        identity: RemoteDevicePublicIdentity) -> (signer: String, state: AtemSignedWire)? {
        let usable = copies.sorted { $0.key < $1.key }.compactMap { signer, state in
            signer == identity.deviceID ? nil : RemoteManagerAuthority.stationMode(state, signer: signer, in: log)
                .map { (signer: signer, state: state, mode: $0.mode) }
        }
        return (usable.first { $0.mode == .on } ?? usable.first).map { ($0.signer, $0.state) }
    }

    /// The copy `choose` picks among the other current managers' copies `copy` reads, none without a `k_backup`. A copy
    /// that can't be read doesn't keep another that verifies from counting. With none verified, the first failed read
    /// is thrown, so the phone can retry rather than wait for encryption.
    @MainActor
    static func read(in log: MembershipLog, identity: RemoteDevicePublicIdentity,
        copy: (String) async throws -> AtemSignedWire?) async throws -> (signer: String, state: AtemSignedWire)? {
        guard log.kBackup() != nil else { return nil }
        var copies: [String: AtemSignedWire] = [:]
        var failure: Error?
        for member in log.members() where member.deviceId != identity.deviceID
            && RemoteManagerHandoff.isManager(member.deviceId, in: log) {
            do { copies[member.deviceId] = try await copy(member.deviceId) }
            catch let cancelled as CancellationError { throw cancelled }
            catch { failure = failure ?? error }
        }
        if let chosen = choose(copies, in: log, identity: identity) { return chosen }
        if let failure { throw failure }
        return nil
    }
}
