import AtemClient
import CryptoKit
import Foundation

/// A current manager seals the account keys, its custody copies (the bridge) and its credential keys to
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
    struct Payload: Codable {
        let keys: [RemoteDeviceEnrollmentHandoff.Key]
        let custody: [RemoteCustodyBridge]
        /// Left out when the signer holds no credential keys.
        let credentials: RemoteCredentialKeySet?
    }

    let context: Context
    let enc: String
    let ciphertext: String
    let sig: String

    static let version = 2
    static let label = "astation-manager-handoff-v2"
    /// The list's limit on current hosts: one bridge each.
    static let maximumHosts = 64
    /// 32 keys with 128-byte kids and 64 bridges at their largest come to about 140 KB; 1,024 credential scope
    /// keys with 256-byte ids to about 360 KB more.
    public static let maximumPayloadBytes = 524_288
    /// The wire object: the ciphertext's base64url and the context.
    static let maximumBytes = 720_896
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

    /// `custody` is the bridge for `target` (`RemoteCustodyHandover.bridges`), already checked with the core and
    /// `fit`. `credentials` is the signer's credential key set (`RemoteCredentialCustodian.handing`). Account states
    /// aren't handed: the target reads them from the Station.
    @MainActor
    public static func seal(log: MembershipLog, signer: String, target: String, keys: [AccountKey],
        custody: [RemoteCustodyBridge], credentials: RemoteCredentialKeySet? = nil,
        sign: (Data) throws -> Data) throws -> Self {
        let head = log.head()
        guard signer != target, isManager(signer, in: log), isManager(target, in: log),
              let recipient = log.member(deviceId: target)?.encKey, recipient.alg == .x25519 else {
            throw RemoteRecoveryError.requiresReview
        }
        try checkKeys(keys)
        try checkCustody(custody)
        try checkCredentials(credentials)
        let context = Context(version: version, account: log.accountId(), genesis: log.genesisHash(), signer: signer,
            target: target, seq: head.seq, head: head.hash)
        let plaintext = try payloadBytes(keys: keys, custody: custody, credentials: credentials)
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

    /// What of `custody` a handoff with `keys` and `credentials` can carry, in order: a bridge `checkCustody`
    /// would refuse, or one that would take the sealed part past `maximum`, is left out with its code.
    public static func fit(_ custody: [RemoteCustodyBridge], keys: [AccountKey], credentials: RemoteCredentialKeySet? = nil,
        maximum: Int = maximumPayloadBytes) throws -> RemoteCustodyBridging {
        var size = try payloadBytes(keys: keys, custody: [], credentials: credentials).count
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

    private static func payloadBytes(keys: [AccountKey], custody: [RemoteCustodyBridge],
        credentials: RemoteCredentialKeySet?) throws -> Data {
        let payload = Payload(keys: keys.map { .init(kid: $0.kid, k: RemoteEnrollmentCoding.text($0.k)) }, custody: custody,
            credentials: credentials)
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
        try Self.checkCredentials(payload.credentials)
        return RemoteManagerAuthority(handoff: self, keys: payload.keys, custody: payload.custody,
            credentials: payload.credentials)
    }

    /// The credential keys of a handoff sealed to `device`, for a manager that keeps no handoff (the Mac): `open`'s
    /// checks against the device's own verified list and keys, and nothing else of the sealed part.
    @MainActor
    public func credentials(log: MembershipLog, device: String, authKey: PublicKeyData, encryptionKey: PublicKeyData,
        decrypt: (Data, Data, Data, Data) throws -> Data) throws -> RemoteCredentialKeySet? {
        try open(log: log, identity: RemoteDevicePublicIdentity(deviceID: device, authKey: authKey,
            encryptionKey: encryptionKey), decrypt: decrypt).credentials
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

    /// A credential key set of the shape its custodian exports: at most 1,024 scopes, each once.
    static func checkCredentials(_ credentials: RemoteCredentialKeySet?) throws {
        guard credentials.map({ $0.records() != nil }) ?? true else { throw RemoteDeviceEnrollmentError.invalidMessage }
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

/// What a promoted or restored manager may do at the current list head: only the keys it holds decide.
public enum RemoteManagerReadiness: Equatable {
    /// Every key the newest `k_backup` lists, current first; none for an account without a `k_backup`.
    case ready(keys: [AccountKey])
    /// A newer `k_backup` kid this device doesn't hold, or it no longer manages under its own keys: a new handoff
    /// is required.
    case stale
}

public enum RemoteManagerActivation: Equatable {
    /// The signed list does not grant this device `manage` yet.
    case notManager
    /// `manage` is granted, but no current manager has handed off the account keys yet.
    case waitingForHandoff
    /// The account keys rotated. Another manager must hand off again.
    case staleHandoff
    case ready

    init(_ readiness: RemoteManagerReadiness) {
        switch readiness {
        case .ready: self = .ready
        case .stale: self = .staleHandoff
        }
    }
}

/// Kept only in the promoted device's protected storage.
struct RemoteManagerAuthority: Codable, Equatable {
    let handoff: RemoteManagerHandoff
    let keys: [RemoteDeviceEnrollmentHandoff.Key]
    /// The signer's bridge: the copies this device holds as a custodian until hosts seal it its own.
    let custody: [RemoteCustodyBridge]
    /// The signer's credential keys, for this device's credential custodian to take.
    let credentials: RemoteCredentialKeySet?

    /// The handoff was verified when opened, so it doesn't depend on its signer staying a manager: this device must
    /// still manage under its own keys and hold every key the newest `k_backup` lists, from the handoff or `held`.
    @MainActor
    func readiness(in log: MembershipLog, identity: RemoteDevicePublicIdentity, held: [AccountKey] = []) -> RemoteManagerReadiness {
        guard (try? handoff.verifyAnchor(in: log)) != nil, handoff.target == identity.deviceID,
              RemoteManagerHandoff.isManager(identity.deviceID, in: log),
              let member = log.member(deviceId: identity.deviceID), member.authKey == identity.authKey,
              member.encKey == identity.encryptionKey else { return .stale }
        return Self.readiness(in: log, keys: Self.accountKeys(keys) + held)
    }

    /// Ready when `keys` hold every kid of the newest `k_backup`.
    static func readiness(in log: MembershipLog, keys: [AccountKey]) -> RemoteManagerReadiness {
        guard let backup = log.kBackup() else { return .ready(keys: []) }
        return currentKeys(kids: backup.kids, in: keys).map { .ready(keys: $0) } ?? .stale
    }

    /// The key for each of `kids`, in order, when every one is in `keys` and matches its key (the first 4 bytes of its
    /// SHA-256).
    static func currentKeys(kids: [String], in keys: [AccountKey]) -> [AccountKey]? {
        var found: [AccountKey] = []
        for kid in kids {
            guard let key = keys.first(where: { $0.kid == kid && $0.k.count == 32 && Self.kid(of: $0.k) == kid }) else { return nil }
            found.append(key)
        }
        return found
    }

    static func kid(of key: Data) -> String { SHA256.hash(data: key).prefix(4).map { String(format: "%02x", $0) }.joined() }

    static func accountKeys(_ saved: [RemoteDeviceEnrollmentHandoff.Key]) -> [AccountKey] {
        saved.compactMap { key in (try? RemoteEnrollmentCoding.bytes(key.k, count: 32)).map { AccountKey(kid: key.kid, k: $0) } }
    }
}

extension RemoteManagerReadiness {
    /// A promoted or restored device's readiness from everything it holds: ready from any, else stale. Nil when it
    /// holds nothing.
    static func best(_ candidates: [RemoteManagerReadiness?]) -> RemoteManagerReadiness? {
        let held = candidates.compactMap { $0 }
        return held.first { if case .ready = $0 { return true } else { return false } } ?? held.first
    }
}

/// Kept only in the protected storage of a device restored from the Recovery Kit, which may be the account's only
/// manager: the current account keys its Kit opened.
struct RemoteKitManagerAuthority: Codable, Equatable {
    let keys: [RemoteDeviceEnrollmentHandoff.Key]

    init(keys: [AccountKey]) {
        self.keys = keys.map { .init(kid: $0.kid, k: RemoteEnrollmentCoding.text($0.k)) }
    }

    /// This device must manage under its own keys and hold every key of the newest `k_backup`, from its Kit or `held`.
    @MainActor
    func readiness(in log: MembershipLog, identity: RemoteDevicePublicIdentity, held: [AccountKey] = []) -> RemoteManagerReadiness {
        guard log.frozen() == nil, RemoteManagerHandoff.isManager(identity.deviceID, in: log),
              let member = log.member(deviceId: identity.deviceID), member.authKey == identity.authKey,
              member.encKey == identity.encryptionKey else { return .stale }
        return RemoteManagerAuthority.readiness(in: log, keys: RemoteManagerAuthority.accountKeys(keys) + held)
    }
}
