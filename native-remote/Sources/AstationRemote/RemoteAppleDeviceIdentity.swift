import AtemClient
import CryptoKit
import Foundation
import LocalAuthentication
import Security

public enum RemoteDeviceIdentityError: Error, Equatable {
    case invalidIdentity
    case secureHardwareUnavailable
    case storageUncertain
}

public struct RemoteDevicePublicIdentity: Equatable, Sendable {
    public let deviceID: String
    public let authKey: PublicKeyData
    public let encryptionKey: PublicKeyData
}

struct RemoteAppleIdentityMaterial: Codable {
    let signingHandle: Data
    let wrappingHandle: Data
    let wrappingPublicKey: Data
    let sealedEncryptionKey: Data
    let encryptionPublicKey: Data
}

protocol RemoteAppleIdentityCryptography {
    func create() throws -> RemoteAppleIdentityMaterial
    func validate(_ material: RemoteAppleIdentityMaterial) throws -> (auth: Data, encryption: Data)
    func validateWithoutInteraction(_ material: RemoteAppleIdentityMaterial) throws -> (auth: Data, encryption: Data)
    func sign(_ input: Data, material: RemoteAppleIdentityMaterial) throws -> Data
    func signWithoutInteraction(_ input: Data, material: RemoteAppleIdentityMaterial) throws -> Data
    func sharedSecret(_ peer: Data, material: RemoteAppleIdentityMaterial) throws -> Data
    func open(enc: Data, ct: Data, info: Data, aad: Data, material: RemoteAppleIdentityMaterial) throws -> Data
    func openCustody(enc: Data, ct: Data, info: Data, aad: Data, material: RemoteAppleIdentityMaterial) throws -> Data
}

extension RemoteAppleIdentityCryptography {
    /// A seal the AEAD refuses is `OpenFailed` (the core judges the object); anything else is the key store's.
    func openCustody(enc: Data, ct: Data, info: Data, aad: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        do { return try open(enc: enc, ct: ct, info: info, aad: aad, material: material) }
        catch is CryptoKitError { throw ProviderError.OpenFailed }
        catch is HPKE.Errors { throw ProviderError.OpenFailed }
    }
}

private struct EnclaveDeviceCryptography: RemoteAppleIdentityCryptography {
    let scope: String

    func create() throws -> RemoteAppleIdentityMaterial {
        guard SecureEnclave.isAvailable else { throw RemoteDeviceIdentityError.secureHardwareUnavailable }
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, nil) else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        let signing = try SecureEnclave.P256.Signing.PrivateKey(accessControl: access)
        let wrapping = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let encryption = Curve25519.KeyAgreement.PrivateKey()
        let key = wrappingKey(try ephemeral.sharedSecretFromKeyAgreement(with: wrapping.publicKey))
        let sealed = try AES.GCM.seal(encryption.rawRepresentation, using: key)
        guard let combined = sealed.combined else { throw RemoteDeviceIdentityError.invalidIdentity }
        return RemoteAppleIdentityMaterial(signingHandle: signing.dataRepresentation, wrappingHandle: wrapping.dataRepresentation,
            wrappingPublicKey: ephemeral.publicKey.x963Representation, sealedEncryptionKey: combined,
            encryptionPublicKey: encryption.publicKey.rawRepresentation)
    }

    func validate(_ material: RemoteAppleIdentityMaterial) throws -> (auth: Data, encryption: Data) {
        let auth = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: material.signingHandle).publicKey.x963Representation
        return (auth, try encryptionKey(material).publicKey.rawRepresentation)
    }

    func sign(_ input: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: material.signingHandle).signature(for: input).rawRepresentation
    }

    func validateWithoutInteraction(_ material: RemoteAppleIdentityMaterial) throws -> (auth: Data, encryption: Data) {
        let context = LAContext()
        context.interactionNotAllowed = true
        let auth = try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: material.signingHandle,
            authenticationContext: context).publicKey.x963Representation
        return (auth, try encryptionKey(material, context: context).publicKey.rawRepresentation)
    }

    func signWithoutInteraction(_ input: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        let context = LAContext()
        context.interactionNotAllowed = true
        return try SecureEnclave.P256.Signing.PrivateKey(dataRepresentation: material.signingHandle,
            authenticationContext: context).signature(for: input).rawRepresentation
    }

    func sharedSecret(_ peer: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        let key = try encryptionKey(material)
        let secret = try key.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peer))
        return secret.withUnsafeBytes { Data($0) }
    }

    func open(enc: Data, ct: Data, info: Data, aad: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        var recipient = try HPKE.Recipient(privateKey: encryptionKey(material), ciphersuite: .Curve25519_SHA256_ChachaPoly,
            info: info, encapsulatedKey: enc)
        return try recipient.open(ct, authenticating: aad)
    }

    func openCustody(enc: Data, ct: Data, info: Data, aad: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        let key = try encryptionKey(material)
        do {
            var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                info: info, encapsulatedKey: enc)
            return try recipient.open(ct, authenticating: aad)
        } catch { throw ProviderError.OpenFailed }
    }

    private func encryptionKey(_ material: RemoteAppleIdentityMaterial, context: LAContext? = nil) throws -> Curve25519.KeyAgreement.PrivateKey {
        let wrapping = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: material.wrappingHandle,
            authenticationContext: context)
        let peer = try P256.KeyAgreement.PublicKey(x963Representation: material.wrappingPublicKey)
        let key = wrappingKey(try wrapping.sharedSecretFromKeyAgreement(with: peer))
        let raw = try AES.GCM.open(AES.GCM.SealedBox(combined: material.sealedEncryptionKey), using: key)
        let encryption = try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: raw)
        guard encryption.publicKey.rawRepresentation == material.encryptionPublicKey else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        return encryption
    }

    private func wrappingKey(_ shared: SharedSecret) -> SymmetricKey {
        shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(),
            sharedInfo: encodeFields(fields: [Data("astation-native-device-key-v1".utf8), Data(scope.utf8)]), outputByteCount: 32)
    }
}

/// Native-only immutable device identity. Creation grants no membership or account access.
/// There is no software signing fallback when Secure Enclave is unavailable.
@MainActor
public final class RemoteAppleDeviceIdentity {
    private struct Stored: Codable {
        let version: Int
        let issuer: String
        let accountID: String
        let deviceID: String
        let authPublicKey: Data
        let material: RemoteAppleIdentityMaterial
    }

    public let publicIdentity: RemoteDevicePublicIdentity
    private let issuer: String
    private let accountID: String
    private let material: RemoteAppleIdentityMaterial
    private let crypto: RemoteAppleIdentityCryptography
    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let saved: Data
    public private(set) var storageUncertain = false

    public convenience init(issuer: String, accountID: String) throws {
        let scope = try Self.scope(issuer: issuer, accountID: accountID)
        let store = try RemoteRecoveryStore(accountID: scope, operation: "device-identity")
        try self.init(issuer: issuer, accountID: accountID, crypto: EnclaveDeviceCryptography(scope: scope),
            read: { try store.read() }, write: { try store.write($0) })
    }

    /// Reporting must not create an identity or present Keychain/biometric UI.
    public static func loadExisting(issuer: String, accountID: String) throws -> RemoteAppleDeviceIdentity {
        let scope = try Self.scope(issuer: issuer, accountID: accountID)
        let store = try RemoteRecoveryStore(accountID: scope, operation: "device-identity")
        return try RemoteAppleDeviceIdentity(issuer: issuer, accountID: accountID,
            crypto: EnclaveDeviceCryptography(scope: scope), read: { try store.read() },
            write: { _ in throw RemoteDeviceIdentityError.invalidIdentity }, existingOnly: true)
    }

    init(issuer: String, accountID: String, crypto: RemoteAppleIdentityCryptography,
        read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void, existingOnly: Bool = false) throws {
        _ = try Self.scope(issuer: issuer, accountID: accountID)
        let record: Stored
        let bytes: Data
        if let previous = try read() {
            guard previous.count <= 65_536 else { throw RemoteDeviceIdentityError.invalidIdentity }
            record = try PropertyListDecoder().decode(Stored.self, from: previous)
            bytes = previous
        } else {
            guard !existingOnly else { throw RemoteDeviceIdentityError.invalidIdentity }
            let generated = try crypto.create()
            let publicKeys = try crypto.validate(generated)
            record = Stored(version: 1, issuer: issuer, accountID: accountID, deviceID: "astation-" + UUID().uuidString,
                authPublicKey: publicKeys.auth, material: generated)
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            bytes = try encoder.encode(record)
            try write(bytes)
            guard try read() == bytes else { throw RemoteDeviceIdentityError.storageUncertain }
        }
        guard record.version == 1, record.issuer == issuer, record.accountID == accountID,
              RemoteRecoveryKit.validID(record.deviceID), record.deviceID != "recovery" else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        let keys = try existingOnly ? crypto.validateWithoutInteraction(record.material) : crypto.validate(record.material)
        guard keys.auth == record.authPublicKey else { throw RemoteDeviceIdentityError.invalidIdentity }
        let auth = PublicKeyData(alg: .p256, raw: keys.auth)
        let encryption = PublicKeyData(alg: .x25519, raw: keys.encryption)
        try checkPublicKey(key: auth)
        try checkPublicKey(key: encryption)
        publicIdentity = RemoteDevicePublicIdentity(deviceID: record.deviceID, authKey: auth, encryptionKey: encryption)
        self.issuer = issuer
        self.accountID = accountID
        material = record.material
        self.crypto = crypto
        self.read = read
        self.write = write
        saved = bytes
    }

    /// Stores a new identity, with a new device id, in place of `removed`'s; the next load uses it. Only for a
    /// device the verified list removed: ids are never reused. Done already when the stored one is another device.
    /// A record that won't decode is replaced too: it holds no identity to keep, unlike on a plain load.
    func replaceStoredIdentity(removed: String) throws {
        if let stored = try read(), stored.count <= 65_536,
           let record = try? PropertyListDecoder().decode(Stored.self, from: stored), record.deviceID != removed {
            return
        }
        let generated = try crypto.create()
        let keys = try crypto.validate(generated)
        let record = Stored(version: 1, issuer: issuer, accountID: accountID, deviceID: "astation-" + UUID().uuidString,
            authPublicKey: keys.auth, material: generated)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let bytes = try encoder.encode(record)
        try write(bytes)
        guard try read() == bytes else { throw RemoteDeviceIdentityError.storageUncertain }
    }

    /// Uses the shared owner gate, `RemoteRoutineConfirmation`.
    /// Every network signature still binds the SDK's exact channel transcript.
    public func channelSigner(now: @escaping () -> UInt64, active: @escaping () -> Bool,
        waitForForeground: @escaping (RemoteOwnerAuthenticationStage) async throws -> Void = { _ in },
        confirmation: RemoteRoutineConfirmation = RemoteRoutineConfirmation(),
        confirm: @escaping () async -> Bool) -> RemoteRoutineChannelSigner {
        RemoteRoutineChannelSigner(keyID: publicIdentity.deviceID, now: now, active: active,
            waitForForeground: waitForForeground, confirmation: confirmation, confirm: confirm, sign: { [self] request in
                try checkStorage()
                return try RemoteP256Signature.normalize(crypto.sign(request.input, material: material))
            })
    }

    /// K rotation v2's signer: routine, never prompts (owner decision), its own statements only.
    public func keySigner() -> RemoteKeySigner {
        let device = publicIdentity.deviceID
        return RemoteKeySigner(deviceID: device) { [self] request in
            try RemoteKeySigner.validate(request, keyID: device, signer: device)
            try checkStorage()
            return try RemoteP256Signature.normalize(crypto.signWithoutInteraction(request.input, material: material))
        }
    }

    /// A typed, read-only report built by the loaded SDK. No routine channel
    /// confirmation, owner prompt, key creation or caller-supplied signing bytes.
    public func verifierReport(log: MembershipLog, anchor: RemoteVerifierReportAnchor, challengeJSON: String, slot: String, origin: String,
                               wallMs: UInt64, current: () -> Bool) throws -> String {
        func check() throws {
            try anchor.require(log)
            guard current(),
                  let member = log.member(deviceId: publicIdentity.deviceID), member.kind == "native",
                  member.status == .active, member.authKey == publicIdentity.authKey,
                  member.encKey == publicIdentity.encryptionKey else { throw RemoteVerifierGateError.staleMembership }
            try checkStorage()
        }
        try check()
        let request = try VerifierReportRequest(log: log, challengeJson: challengeJSON,
            signer: "member:" + publicIdentity.deviceID, slot: slot, origin: origin,
            keyId: publicIdentity.deviceID, nowMs: wallMs)
        let signing = request.signRequest()
        let signature = try crypto.signWithoutInteraction(signing.input, material: material)
        try check()
        return try request.finish(signature: RemoteP256Signature.normalize(signature))
    }

    /// A fresh, separate confirmation proves these exact applicant keys. Routine
    /// channel consent cannot authorize this application-level enrollment proof.
    public func enrollmentRequest(invitation: RemoteDeviceEnrollmentInvitation, station: String, deviceName: String,
        now: () -> HostClock, current: () -> Bool, confirm: () async -> Bool,
        persist: (RemoteDeviceEnrollmentRequest) throws -> Void) async throws -> RemoteDeviceEnrollmentRequest {
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw RemoteChannelError.staleLink }
            try invitation.validate(issuer: issuer, owner: accountID, station: station, now: now())
            try checkStorage()
        }
        try check()
        guard await confirm() else { throw RemoteOwnerAuthenticationError.denied }
        try check()
        let request = try RemoteDeviceEnrollmentRequest.make(invitation: invitation, identity: publicIdentity,
            name: deviceName, now: now(), sign: { try crypto.sign($0, material: material) })
        try persist(request)
        try check()
        return request
    }

    func signManagerAccessRequest(_ body: RemoteManagerAccessRequest.Body) throws -> String {
        guard body.target == publicIdentity.deviceID else { throw RemoteDeviceIdentityError.invalidIdentity }
        try checkStorage()
        let input = try RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.requestLabel, body)
        return try RemoteEnrollmentCoding.text(RemoteP256Signature.normalize(crypto.sign(input, material: material)))
    }

    /// A manager request decision the owner confirmed in the reviewer, by this device as a current manager of `log`.
    func signManagerDecision(_ decision: RemoteManagerAccessReview.Decision, log: MembershipLog) throws -> Data {
        let device = publicIdentity
        guard decision.manager == device.deviceID, log.frozen() == nil, let member = log.member(deviceId: device.deviceID),
              member.kind == "native", member.status == .active, member.roles.contains("manage"),
              member.authKey == device.authKey, member.encKey == device.encryptionKey else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        try checkStorage()
        return try RemoteP256Signature.normalize(crypto.sign(decision.signingInput, material: material))
    }

    /// An offer of manager access this device makes as a current manager of `log`, after the owner confirmed it.
    func signManagerOffer(_ body: RemoteManagerOffer.Body, log: MembershipLog) throws -> Data {
        guard body.manager == publicIdentity.deviceID else { throw RemoteDeviceIdentityError.invalidIdentity }
        try requireManager(log)
        return try RemoteP256Signature.normalize(crypto.sign(RemoteManagerOffer.signingInput(body), material: material))
    }

    /// This manager's withdrawal of an offer; nothing else is signed here.
    func signManagerOfferWithdrawal(_ body: RemoteManagerOffer.Decision.Body, log: MembershipLog) throws -> Data {
        guard body.signer == publicIdentity.deviceID, body.answer.action == "cancel" else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        try requireManager(log)
        return try RemoteP256Signature.normalize(crypto.sign(RemoteManagerOffer.decisionInput(body), material: material))
    }

    private func requireManager(_ log: MembershipLog) throws {
        let device = publicIdentity
        guard log.frozen() == nil, let member = log.member(deviceId: device.deviceID), member.kind == "native",
              member.status == .active, member.roles.contains("manage"), member.authKey == device.authKey,
              member.encKey == device.encryptionKey else { throw RemoteDeviceIdentityError.invalidIdentity }
        try checkStorage()
    }

    static let managerHandoffPrefix = encodeFields(fields: [Data(RemoteManagerHandoff.label.utf8)])

    /// A manager handoff this device seals (`astation-manager-handoff-v2` inputs only), as a current manager of `log`.
    /// It follows an approval the owner confirmed and carries only what the target may hold as a manager.
    func signManagerHandoff(_ input: Data, log: MembershipLog) throws -> Data {
        let device = publicIdentity
        guard input.starts(with: Self.managerHandoffPrefix), log.frozen() == nil,
              let member = log.member(deviceId: device.deviceID), member.kind == "native", member.status == .active,
              member.roles.contains("manage"), member.authKey == device.authKey, member.encKey == device.encryptionKey else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        try checkStorage()
        return try RemoteP256Signature.normalize(crypto.sign(input, material: material))
    }

    static let credentialLabels: Set<String> = ["atem-cred-row-v1", "atem-cred-manifest-v1", "atem-scope-directory-v1",
        "atem-cred-grant-v1"]

    /// A statement of a write to Atem's credentials the shared core built, by this device as a current manager of
    /// `log`. `credentials`: the caller has just confirmed the write with the owner. `credentialsRoutine`: a commit
    /// the core says needs no confirmation, never a grant; it never prompts.
    func signCredentialStatement(_ request: SignRequest, log: MembershipLog) throws -> Data {
        let fresh = request.purpose == .credentials && request.freshConfirmation
        let routine = request.purpose == .credentialsRoutine && !request.freshConfirmation && request.label != "atem-cred-grant-v1"
        guard fresh || routine, request.keyId == publicIdentity.deviceID, Self.credentialLabels.contains(request.label),
              request.bodyJson == nil else { throw RemoteDeviceIdentityError.invalidIdentity }
        try requireManager(log)
        return try RemoteP256Signature.normalize(fresh ? crypto.sign(request.input, material: material)
            : crypto.signWithoutInteraction(request.input, material: material))
    }

    /// The routine signature of a manager presence or seen report (`RemoteManagerReport` inputs only). Never prompts.
    func signManagerReport(_ input: Data) throws -> Data {
        guard RemoteManagerReport.isReportInput(input) else { throw RemoteChannelError.invalidInput }
        try checkStorage()
        return try RemoteP256Signature.normalize(crypto.signWithoutInteraction(input, material: material))
    }

    /// This device's own answer to a manager offer naming it; nothing else is signed here.
    func signManagerOfferAnswer(_ body: RemoteManagerOffer.Decision.Body) throws -> String {
        guard body.signer == publicIdentity.deviceID, ["accept", "decline"].contains(body.answer.action) else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        try checkStorage()
        let input = try RemoteManagerOffer.decisionInput(body)
        return RemoteEnrollmentCoding.text(try RemoteP256Signature.normalize(crypto.sign(input, material: material)))
    }

    func cancelManagerAccess(_ pending: RemoteManagerAccessRequest) throws -> RemoteManagerAccessRequest.Decision {
        guard pending.request.body.target == publicIdentity.deviceID else { throw RemoteDeviceIdentityError.invalidIdentity }
        try checkStorage()
        let body = try RemoteManagerAccessRequest.Decision.Body(request: pending.digest, signer: publicIdentity.deviceID,
            answer: .init(action: "cancel", opening: nil))
        let input = try RemoteManagerAccessRequest.input(RemoteManagerAccessRequest.decisionLabel, body)
        return try .init(body: body, sig: RemoteEnrollmentCoding.text(RemoteP256Signature.normalize(crypto.sign(input, material: material))))
    }

    /// The Station room challenge uses DER rather than the SDK's raw membership signature.
    func stationRoomProof(challenge: String) throws -> String {
        guard RemoteRecoveryKit.validHash(challenge) else { throw RemoteChannelError.invalidInput }
        try checkStorage()
        let input = Data("station-relay-auth-v1\n\(challenge)\n\(publicIdentity.deviceID)".utf8)
        let raw = try crypto.signWithoutInteraction(input, material: material)
        let der = try P256.Signing.ECDSASignature(rawRepresentation: raw).derRepresentation
        try checkStorage()
        return der.map { String(format: "%02x", $0) }.joined()
    }

    func confirmGenesis(_ bootstrap: RemoteRecoveryBootstrap, dataAccount: String, now: () -> HostClock,
        current: () -> Bool, confirm: () async -> Bool) async throws -> AppendRequest {
        let manager = publicIdentity
        let review = try bootstrap.signingRequest()
        guard review.purpose == .genesis, review.keyId == manager.deviceID,
              bootstrap.accountID == dataAccount, let body = review.bodyJson,
              let fields = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              fields["account_id"] as? String == dataAccount, fields["signer"] as? String == manager.deviceID,
              let member = fields["member"] as? [String: Any], member["device_id"] as? String == manager.deviceID,
              member["roles"] as? [String] == ["control", "manage", "view"],
              member["auth_key"] as? [String: String] == ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(manager.authKey.raw)],
              member["enc_key"] as? [String: String] == ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(manager.encryptionKey.raw)]
        else { throw RemoteDeviceIdentityError.invalidIdentity }
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
            try checkStorage()
        }
        try check()
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        try check()
        return try bootstrap.sign(now: now(), publicKey: { key in
            guard key == manager.deviceID else { throw RemoteDeviceIdentityError.invalidIdentity }
            return manager.authKey
        }, signature: { request in
            guard request == review else { throw RemoteRecoveryError.requiresReview }
            return try RemoteP256Signature.normalize(crypto.sign(request.input, material: material))
        })
    }

    public func sharedSecret(peer: Data) throws -> Data {
        try checkStorage()
        guard peer.count == 32 else { throw RemoteChannelError.invalidInput }
        return try crypto.sharedSecret(peer, material: material)
    }

    func pairingSigner(add: SignRequest, commit: RemotePairingCommit, keys: RemotePairingKeys,
        reveal: RemotePairingReveal) throws -> AppKeyProvider {
        try checkStorage()
        let review = try RemotePairingMembershipReview(addHost: add, commit: commit, keys: keys, reveal: reveal)
        guard review.addHost.keyId == publicIdentity.deviceID, keys.signingPublicKey == publicIdentity.authKey.raw,
              keys.encryptionPublicKey == publicIdentity.encryptionKey.raw else { throw RemoteDeviceIdentityError.invalidIdentity }
        let signature = try RemoteP256Signature.normalize(crypto.sign(add.input, material: material))
        return ReviewedMembershipSignature(request: add, key: publicIdentity.authKey, signature: signature)
    }

    func signInitialBackup(_ request: SignRequest, log: MembershipLog, keyID: String, kit: RemoteRecoveryKit,
        check: () throws -> Void, confirm: () async -> Bool) async throws -> AppKeyProvider {
        try check()
        try checkStorage()
        guard request.purpose == .keyBackup, request.keyId == publicIdentity.deviceID,
              let body = request.bodyJson, request == (try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: publicIdentity.deviceID)),
              log.accountId() == kit.accountID, log.genesisHash() == kit.genesisHash, log.recoveryKey() == kit.recoveryKey,
              log.kBackup() == nil, log.frozen() == nil, let member = log.member(deviceId: publicIdentity.deviceID),
              member.status == .active, member.roles.contains("manage"), member.authKey == publicIdentity.authKey,
              member.encKey == publicIdentity.encryptionKey,
              let fields = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              fields["account_id"] as? String == kit.accountID, fields["genesis_hash"] as? String == kit.genesisHash,
              fields["signer"] as? String == publicIdentity.deviceID,
              let backup = fields["k_backup"] as? [String: Any], backup["kids"] as? [String] == [keyID],
              backup["recovery_key"] as? [String: String] == ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(kit.recoveryKey.raw)]
        else { throw RemoteRecoveryError.requiresReview }
        guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        try check()
        try checkStorage()
        let signature = try RemoteP256Signature.normalize(crypto.sign(request.input, material: material))
        return ReviewedMembershipSignature(request: request, key: publicIdentity.authKey, signature: signature)
    }

    /// A rotation's `k_backup`: routine, by rule or under the removal's own approval (owner decision), and only for
    /// exactly `kids` sealed to the list's recovery key, signed by this manager.
    func signRotationBackup(_ request: SignRequest, log: MembershipLog, kids: [String], check: () throws -> Void) throws -> AppKeyProvider {
        try check()
        try checkStorage()
        guard request.purpose == .keyBackup, request.keyId == publicIdentity.deviceID, !kids.isEmpty,
              let body = request.bodyJson, request == (try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: publicIdentity.deviceID)),
              log.kBackup() != nil, log.frozen() == nil, let member = log.member(deviceId: publicIdentity.deviceID),
              member.status == .active, member.roles.contains("manage"), member.authKey == publicIdentity.authKey,
              member.encKey == publicIdentity.encryptionKey,
              let fields = try JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any],
              fields["account_id"] as? String == log.accountId(), fields["genesis_hash"] as? String == log.genesisHash(),
              fields["signer"] as? String == publicIdentity.deviceID,
              let backup = fields["k_backup"] as? [String: Any], backup["kids"] as? [String] == kids,
              backup["recovery_key"] as? [String: String] == ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(log.recoveryKey().raw)]
        else { throw RemoteRecoveryError.requiresReview }
        let signature = try RemoteP256Signature.normalize(crypto.sign(request.input, material: material))
        return ReviewedMembershipSignature(request: request, key: publicIdentity.authKey, signature: signature)
    }

    func signDeviceEnrollment(_ review: RemoteNativeEnrollment, request: RemoteDeviceEnrollmentRequest,
        invitation: RemoteDeviceEnrollmentInvitation, log: MembershipLog, now: HostClock) throws -> AppKeyProvider {
        try checkStorage()
        try request.validate(invitation: invitation, now: now)
        try invitation.checkManager(log: log, now: now)
        let manager = publicIdentity
        guard invitation.manager == manager.deviceID, let member = log.member(deviceId: manager.deviceID),
              member.authKey == manager.authKey, member.encKey == manager.encryptionKey,
              let fields = try JSONSerialization.jsonObject(with: Data(review.bodyJSON.utf8)) as? [String: Any],
              let stamp = fields["signed_at"] as? UInt64 else { throw RemoteRecoveryError.requiresReview }
        var draftedAt = now
        draftedAt.wallMs = stamp
        let expected = try RemoteNativeEnrollment(requestID: invitation.id, stationOrigin: invitation.station, deviceID: request.deviceID,
            authKey: request.authKey, encryptionKey: request.encryptionKey, roles: request.roles,
            expiresAt: invitation.expires, log: log, managerID: manager.deviceID, now: draftedAt)
        guard expected == review else { throw RemoteRecoveryError.requiresReview }
        try review.validate(log: log, managerID: manager.deviceID, now: now)
        let signing = try RemoteConfirmedSigner.membershipRequest(bodyJSON: review.bodyJSON, keyID: manager.deviceID)
        let signature = try RemoteP256Signature.normalize(crypto.sign(signing.input, material: material))
        try checkStorage()
        return ReviewedMembershipSignature(request: signing, key: manager.authKey, signature: signature)
    }

    func signStationBinding(_ approval: RemoteStationBindingApproval.ApprovedKeyRequest,
        expectedKey: PublicKeyData) throws -> Data {
        let request = try approval.consume()
        try checkStorage()
        guard expectedKey == publicIdentity.authKey, request.keyId == publicIdentity.deviceID,
              request.purpose == .stationBinding, request.freshConfirmation, request.label == "atem-station-binding-v1"
        else { throw RemoteDeviceIdentityError.invalidIdentity }
        let signature = try RemoteP256Signature.normalize(crypto.sign(request.input, material: material))
        try checkStorage()
        return signature
    }

    @MainActor
    func signMemberDecision(_ decision: RemotePhoneMemberDecision, signedAt: UInt64, confirmed: HostClock,
        now: () -> HostClock, log: MembershipLog, expected: String,
        authorize: ((MembershipLog) throws -> Void)?, check: () throws -> Void) throws -> AppKeyProvider {
        try checkStorage()
        let manager = publicIdentity
        let body = try decision.body(in: log, manager: manager.deviceID, signedAt: signedAt, now: now())
        guard expected == body, let member = log.member(deviceId: manager.deviceID),
              member.authKey == manager.authKey, member.encKey == manager.encryptionKey else { throw RemoteRecoveryError.requiresReview }
        let request = try RemoteConfirmedSigner.membershipRequest(bodyJSON: body, keyID: manager.deviceID)
        if try membershipRequiredVersion(bodyJson: body) != nil {
            guard let authorize else { throw RemoteVerifierGateError.unconfirmedVerifiers }
            try authorize(log)
        }
        try check()
        let time = now()
        guard time.bootId == confirmed.bootId, time.monoMs >= confirmed.monoMs,
              time.monoMs - confirmed.monoMs < 30_000 else { throw RemoteRecoveryError.confirmationRequired }
        let signature = try RemoteP256Signature.normalize(crypto.sign(request.input, material: material))
        return ReviewedMembershipSignature(request: request, key: manager.authKey, signature: signature)
    }

    private func signedStatement(_ bytes: Data) throws -> AtemSignedWire {
        let signature = try RemoteP256Signature.normalize(crypto.sign(bytes, material: material))
        return AtemSignedWire(statement: bytes, signature: signature)
    }

    /// The `deviceVerified` message for the host, and its certificate with the ceremony's values as the
    /// credentials Station takes them.
    func pairingCertificate(commit: RemotePairingCommit, keys: RemotePairingKeys, reveal: RemotePairingReveal,
        entries: [String], epoch: UInt64, state: KeySignedState?, grants: [KeyGrantWire]) throws
        -> (wire: Data, certificate: RemoteCredentialCertificate) {
        try checkStorage()
        try reveal.verifyHostKey(commit: commit, keys: keys)
        guard epoch < UInt64.max, keys.signingPublicKey == publicIdentity.authKey.raw,
              keys.encryptionPublicKey == publicIdentity.encryptionKey.raw else { throw RemoteDeviceIdentityError.invalidIdentity }
        let certificate = try RemotePairingStatements.deviceVerified(account: keys.accountID, device: commit.context.hostID,
            deviceKey: reveal.devicePublicKey, signingKey: reveal.deviceSigningPublicKey, unlockKey: reveal.unlockAuthPublicKey,
            transcript: reveal.transcript(keys: keys), epoch: epoch)
        let signed = try signedStatement(certificate)
        // Embed the SDK-verified entries verbatim. Foundation object keys can normalize Unicode.
        let encoder = JSONEncoder()
        let cert = try String(decoding: encoder.encode(signed), as: UTF8.self)
        // K rotation v2's items as the core writes them; `account_state` only when there is one (R-19).
        let signedState = try state.map { #","account_state":"# + (try keyStateToJson(state: $0)) } ?? ""
        let keyGrants = try grants.map { try keyGrantToJson(grant: $0) }.joined(separator: ",")
        let result = Data((#"{"type":"deviceVerified","data":{"device_verified":"# + cert + signedState +
            #","grants":["# + keyGrants + #"],"membership":{"entries":["# + entries.joined(separator: ",") + "]}}}").utf8)
        try checkStorage()
        return (result, RemoteCredentialCertificate(hostTrustGen: commit.hostTrustGeneration,
            certificate: RemoteCredentialSigned(statement: signed.statement, signature: signed.signature),
            hostChannelPub: reveal.hostChannelPublicKey, nonceA: reveal.nonce, nonceS: keys.nonce))
    }

    func validateEnrollmentContext(_ invitation: RemoteDeviceEnrollmentInvitation, now: HostClock) throws {
        try checkStorage()
        try invitation.validate(issuer: issuer, owner: accountID, station: invitation.station, now: now)
    }

    public func open(enc: Data, ciphertext: Data, info: Data, aad: Data) throws -> Data {
        try checkStorage()
        // The largest thing sealed to this device: a manager handoff's sealed part.
        guard enc.count == 32, (16...RemoteManagerHandoff.maximumPayloadBytes + 16).contains(ciphertext.count),
              info.count <= 65_536, aad.count <= 65_536 else {
            throw RemoteChannelError.invalidInput
        }
        return try crypto.open(enc: enc, ct: ciphertext, info: info, aad: aad, material: material)
    }

    /// Opens a custody object sealed to this phone's `enc_key`. Reading a copy is routine: no owner prompt.
    func openCustody(enc: Data, ct: Data, info: Data, aad: Data) throws -> Data {
        try checkStorage()
        guard enc.count == 32, ct.count <= 262_144, info.count <= 65_536, aad.count <= 65_536 else { throw ProviderError.OpenFailed }
        return try crypto.openCustody(enc: enc, ct: ct, info: info, aad: aad, material: material)
    }

    static let custodyCallPrefixes: [Data] = [custodyReadLabel(), hostUnlockedLabel()].map {
        let label = Data($0.utf8)
        return withUnsafeBytes(of: UInt32(label.count).bigEndian) { Data($0) } + label
    }

    /// The routine signature of a custody read or of an unlock's report (`astation-custody-read-v1` and
    /// `astation-host-unlocked-v1` inputs only).
    func signCustodyRead(_ input: Data) throws -> Data {
        guard input.count <= 4096, Self.custodyCallPrefixes.contains(where: input.starts(with:)) else { throw RemoteChannelError.invalidInput }
        try checkStorage()
        return try crypto.sign(input, material: material)
    }

    /// A host lock statement the shared core built. `hostLock`, which gives access back, only when the caller has just
    /// confirmed this change with the owner; `hostLockRoutine` asks nobody.
    func signHostLock(_ request: SignRequest, keyID: String, confirmed: Bool) throws -> Data {
        let fresh = request.purpose == .hostLock && request.freshConfirmation && confirmed
        let routine = request.purpose == .hostLockRoutine && !request.freshConfirmation
        guard fresh || routine, request.keyId == keyID, request.label == "atem-host-lock-v1", request.bodyJson == nil else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        try checkStorage()
        return try RemoteP256Signature.normalize(fresh ? crypto.sign(request.input, material: material)
            : crypto.signWithoutInteraction(request.input, material: material))
    }

    /// A command statement the shared core built, only when the caller has just confirmed it with the owner.
    public func signCommand(_ request: SignRequest, keyID: String, confirmed: Bool) throws -> Data {
        guard request.purpose == .command, request.freshConfirmation, confirmed, request.keyId == keyID,
              request.label == "atem-command-v1", request.bodyJson == nil else { throw RemoteDeviceIdentityError.invalidIdentity }
        try checkStorage()
        return try RemoteP256Signature.normalize(crypto.sign(request.input, material: material))
    }

    /// The routine signature of a memory, skill or vault call (`astation-rows-request-v1` inputs only).
    func signRowsRequest(_ input: Data) throws -> Data {
        guard RemoteRowsRequest.isInput(input) else { throw RemoteChannelError.invalidInput }
        try checkStorage()
        return try crypto.sign(input, material: material)
    }

    /// An unlock grant the owner approved in its prompt: the approval names this exact request and is spent here. The
    /// routine grant of an automatic unlock asks nobody.
    func signUnlockGrant(_ request: SignRequest, approval: RemoteUnlockGrantApproval) throws -> Data {
        try approval.consume(request)
        try checkStorage()
        return try request.freshConfirmation ? crypto.sign(request.input, material: material)
            : crypto.signWithoutInteraction(request.input, material: material)
    }

    func recoveryMember() throws -> String {
        try checkStorage()
        let device = publicIdentity
        let member: [String: Any] = ["device_id": device.deviceID, "kind": "native",
            "roles": ["control", "manage", "view"],
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(device.authKey.raw)],
            "enc_key": ["alg": "x25519", "pub": RemoteRecoveryKit.base64URL(device.encryptionKey.raw)]]
        return try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: member), as: UTF8.self))
    }

    private func checkStorage() throws {
        guard !storageUncertain else { throw RemoteDeviceIdentityError.storageUncertain }
        do {
            guard try read() == saved else { throw RemoteDeviceIdentityError.storageUncertain }
        } catch {
            storageUncertain = true
            throw error
        }
    }

    private static func scope(issuer: String, accountID: String) throws -> String {
        guard PortalIntegrationRecord.validOrigin(issuer), RemoteRecoveryKit.validID(accountID) else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        return hashFields(fields: ["astation-native-device-identity-v1", issuer, accountID].map { Data($0.utf8) })
    }
}

/// The UniFFI callback can retrieve only the signature for the exact reviewed entry.
private final class ReviewedMembershipSignature: AppKeyProvider, @unchecked Sendable {
    private let request: SignRequest
    private let key: PublicKeyData
    private let signature: Data

    init(request: SignRequest, key: PublicKeyData, signature: Data) {
        self.request = request
        self.key = key
        self.signature = signature
    }

    func publicKey(keyId: String) throws -> PublicKeyData {
        guard keyId == request.keyId else { throw RemoteDeviceIdentityError.invalidIdentity }
        return key
    }
    func sign(request: SignRequest) throws -> Data {
        guard request == self.request else { throw RemoteRecoveryError.requiresReview }
        return signature
    }
    func x25519(keyId: String, peer: Data) throws -> Data { throw RemoteChannelError.invalidInput }
    func hpkeOpen(keyId: String, enc: Data, ct: Data, info: Data, aad: Data) throws -> Data { throw RemoteChannelError.invalidInput }
}
