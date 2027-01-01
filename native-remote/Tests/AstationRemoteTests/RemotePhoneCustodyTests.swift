import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The vectors' dev-phone keys inside the phone's identity, standing in for the Secure Enclave.
final class VectorPhoneCryptography: RemoteAppleIdentityCryptography {
    let signing: P256.Signing.PrivateKey
    let encryption: Curve25519.KeyAgreement.PrivateKey
    var signatures = 0
    var openFails = false

    init(_ keys: VectorKeyProvider) {
        signing = keys.auth
        encryption = keys.enc
    }

    func create() throws -> RemoteAppleIdentityMaterial {
        RemoteAppleIdentityMaterial(signingHandle: signing.rawRepresentation, wrappingHandle: Data(), wrappingPublicKey: Data(),
            sealedEncryptionKey: encryption.rawRepresentation, encryptionPublicKey: encryption.publicKey.rawRepresentation)
    }
    func validate(_ material: RemoteAppleIdentityMaterial) throws -> (auth: Data, encryption: Data) {
        (signing.publicKey.x963Representation, encryption.publicKey.rawRepresentation)
    }
    func validateWithoutInteraction(_ material: RemoteAppleIdentityMaterial) throws -> (auth: Data, encryption: Data) {
        try validate(material)
    }
    func sign(_ input: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        signatures += 1
        return try signing.signature(for: input).rawRepresentation
    }
    func signWithoutInteraction(_ input: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        try sign(input, material: material)
    }
    func sharedSecret(_ peer: Data, material: RemoteAppleIdentityMaterial) throws -> Data { throw RemoteChannelError.invalidInput }
    func open(enc: Data, ct: Data, info: Data, aad: Data, material: RemoteAppleIdentityMaterial) throws -> Data {
        if openFails { throw RemoteDeviceIdentityError.storageUncertain }
        var recipient = try HPKE.Recipient(privateKey: encryption, ciphersuite: .Curve25519_SHA256_ChachaPoly, info: info,
            encapsulatedKey: enc)
        return try recipient.open(ct, authenticating: aad)
    }
}

@MainActor
final class PhoneUnlockChannel: RemotePhoneUnlockChannel {
    var sent: [RemoteAgentOperation] = []
    /// Every other operation, by its id.
    var performed: [(id: String, operation: RemoteAgentOperation)] = []
    var locks: [RemoteCredentialSigned] {
        performed.compactMap { if case .hostLock(let lock) = $0.operation { return lock } else { return nil } }
    }
    var sessions: [SessionInfo] = []
    var closed = false
    /// Delivers `.closed` synchronously, as a relay does on disconnect.
    var onClose: (() -> Void)?
    func sendUnlock(_ operation: RemoteAgentOperation) -> String? {
        guard !closed else { return nil }
        sent.append(operation)
        return "op-\(sent.count)"
    }
    func perform(_ operation: RemoteAgentOperation) throws -> String {
        guard !closed else { throw RemoteChannelError.notReady }
        let id = UUID().uuidString.lowercased()
        performed.append((id, operation))
        return id
    }
    func close() {
        closed = true
        onClose?()
    }
}

final class PhoneCustodyStation: RemoteHostLockStation, @unchecked Sendable {
    let locks: HostLockMemoryStation
    init(log: MembershipLog) { locks = HostLockMemoryStation(log: log) }
    func hostLock(genesis: String, host: String) async throws -> RemoteCredentialSigned? {
        try await locks.hostLock(genesis: genesis, host: host)
    }
    func storeHostLock(_ lock: RemoteCredentialSigned, genesis: String, host: String) async throws -> RemoteHostLockStore {
        try await locks.storeHostLock(lock, genesis: genesis, host: host)
    }
    func hostLink(genesis: String, host: String) async throws -> RemoteHostLink {
        try await locks.hostLink(genesis: genesis, host: host)
    }
    func hostUnlocked(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws {
        try await locks.hostUnlocked(genesis: genesis, host: host, device: device, challenge: challenge, signature: signature)
    }
    var copies: [String: String] = [:]
    var hints: [String] = []
    var hintsError: Error?
    var hintCalls = 0
    var reads: [(host: String, challenge: String, signature: Data)] = []
    func challenge(genesis: String, device: String) async throws -> String { String(repeating: "CQ", count: 22) }
    func copy(genesis: String, host: String, device: String, challenge: String, signature: Data) async throws -> String? {
        reads.append((host, challenge, signature))
        return copies[host]
    }
    var taskHintTexts: [String] = []
    func taskHints(genesis: String, device: String) async throws -> [String] { taskHintTexts }
    var messageHintTexts: [String] = []
    var messageHintCalls = 0
    func messageHints(genesis: String, device: String) async throws -> [String] {
        messageHintCalls += 1
        return messageHintTexts
    }
    func keyHints(genesis: String, device: String) async throws -> [String] { [] }
    var requestHints: [String] = []
    func credRequestHints(genesis: String, device: String) async throws -> [String] { requestHints }
    func unlockHints(genesis: String, device: String) async throws -> [String] {
        hintCalls += 1
        if let hintsError { throw hintsError }
        return hints
    }
}

/// A store backend whose writes fail until `failing` is cleared.
private final class UnwritableCheckpoint: RecoveryCheckpointBackend {
    var data: Data?
    var failing = true
    var writes = 0
    func read() throws -> Data? { data }
    func write(_ data: Data, creating: Bool) throws {
        if failing { throw RemoteRecoveryStoreError.invalidFile }
        writes += 1
        self.data = data
    }
}

private final class Wall: @unchecked Sendable { var now: UInt64 = 1_793_264_160_000 }

/// The phone as custodian: its keys against the vectors, the hosts' unlocks and locks as their pages use them, hints
/// fetched on the phone's own channel, polling backoff, and a saved removal's Retry and Cancel.
@MainActor
final class RemotePhoneCustodyTests: XCTestCase {
    private var vectors: CustodyVectors!
    private var crypto: VectorPhoneCryptography!
    private var identity: RemoteAppleDeviceIdentity!
    private var keys: RemotePhoneCustodyKeyProvider!
    private var station: PhoneCustodyStation!
    private var record: Data?
    private var checkpoint: Data?
    private var head = 7
    private let wall = Wall()
    private var scoped = true
    private var linkSent: [(link: String, id: String, body: UnlockAnswerBody)] = []
    private var channels: [String: PhoneUnlockChannel] = [:]
    private var observers: [String: (RemoteAgentChannel.Event) -> Void] = [:]
    private var connects = 0
    /// Of those, the ones that ask the owner.
    private var asks = 0
    private var connectError: Error?
    private var authentications: [String] = []
    private var authenticates = true
    private var oldKeys: [(host: String, stale: UnlockStaleKey)] = []
    private var releasesOldKey = true
    private var inFront = true
    /// `host_lock`s for the agent channel.
    private var agentLocks: [String] = []
    private var revoked: [(String, UInt64)] = []
    private var revokeErrors: [Error] = []
    private var pending: (host: String, generation: UInt64)?
    private var cancelled: [String] = []
    private var names = ["host-a": "Studio"]
    private var bridged: (handing: String, bridges: [RemoteCustodyBridge])?
    private var bridgesTaken = 0
    private var storeFails = false
    private var resealed: [String] = []
    private var requests = RemoteAgentRequests.Environment.none

    private let first = "3f2a9c4e-8b1d-4e6f-9a7b-2c5d8e1f4a6b"
    private let second = "0b6d1c2e-4f5a-4b7c-8d9e-1a2b3c4d5e6f"
    private let third = "7c8d9e0f-1a2b-4c3d-9e4f-5a6b7c8d9e0f"

    override func setUp() async throws {
        vectors = try CustodyVectors()
        crypto = VectorPhoneCryptography(try vectors.provider("dev-phone"))
        identity = try RemoteAppleDeviceIdentity(issuer: "https://auth.dev.agora.build", accountID: "account-phone", crypto: crypto,
            read: { [unowned self] in record }, write: { [unowned self] in record = $0 })
        keys = RemotePhoneCustodyKeyProvider(identity: identity, keyID: "dev-phone")
        station = PhoneCustodyStation(log: try vectors.log(head: 7, now: wall.now))
        station.copies["host-a"] = try vectors.object("e2-dev-phone")
    }

    private func subject() -> RemotePhoneCustody {
        let scope = RemotePhoneCustody.Scope(account: vectors.account, genesis: vectors.genesis, device: "dev-phone",
            station: "https://station.invalid")
        let wall = self.wall
        return RemotePhoneCustody(environment: .init(
            scope: { [unowned self] in scoped ? scope : nil },
            log: { [unowned self] in try vectors.log(head: head, now: wall.now) },
            refreshLog: { [unowned self] in try vectors.log(head: head, now: wall.now) },
            station: { [unowned self] _ in station },
            keys: { [unowned self] _ in keys },
            store: { [unowned self] _ in ({ self.checkpoint }, {
                if self.storeFails { throw RemoteRecoveryError.storageUncertain }
                self.checkpoint = $0
            }) },
            sendLink: { [unowned self] link, id, body in
                linkSent.append((link, id, body))
                if case .grant = body { station.locks.note("grant") }
                return true
            },
            connect: { [unowned self] host, observe in
                asks += 1
                return try opened(host, observe)
            },
            connectForUnlock: { [unowned self] host, observe in try opened(host, observe) },
            reseal: { [unowned self] scope, log, kid, retired, count in
                XCTAssertEqual(scope.genesis, log.genesisHash())
                XCTAssertEqual([retired.count, count], [0, 0])
                resealed.append(kid)
                return 0
            },
            hostName: { [unowned self] in names[$0] },
            bridge: { [unowned self] _ in bridged },
            bridgeTaken: { [unowned self] _ in bridgesTaken += 1; bridged = nil },
            authenticate: { [unowned self] reason in authentications.append(reason); return authenticates },
            releaseOldKey: { [unowned self] host, stale in oldKeys.append((host, stale)); return releasesOldKey },
            inFront: { [unowned self] in inFront },
            sendLock: { [unowned self] host, _ in agentLocks.append(host) },
            requests: requests,
            revoke: { [unowned self] host, generation in
                revoked.append((host, generation))
                if !revokeErrors.isEmpty { throw revokeErrors.removeFirst() }
                return true
            },
            pendingRemoval: { [unowned self] in pending },
            cancelRemoval: { [unowned self] host in cancelled.append(host); pending = nil },
            after: { _, _ in },
            pause: { _ in try? await Task.sleep(nanoseconds: 2_000_000) },
            wall: { wall.now }))
    }

    private func opened(_ host: String, _ observe: @escaping (RemoteAgentChannel.Event) -> Void) throws -> PhoneUnlockChannel {
        connects += 1
        if let connectError { throw connectError }
        let channel = PhoneUnlockChannel()
        channels[host] = channel
        observers[host] = observe
        return channel
    }

    /// The account-key controller seals what no host did through this phone, before a new key's `on`.
    func testTheKeyControllerSealsWhatNoHostDidThroughThePhone() async throws {
        let custody = subject(), env = custody.keyEnvironment(), reseal = try XCTUnwrap(env.reseal)
        let scope = try XCTUnwrap(env.scope()), log = try env.log()
        _ = try await reseal(scope, log, "0a0b0c0d", [], 0)
        withExtendedLifetime(custody) {}
        XCTAssertEqual(resealed, ["0a0b0c0d"])
    }

    private func settle(until done: () -> Bool) async throws {
        for _ in 0..<200 where !done() { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertTrue(done(), "the custodian didn't settle")
    }

    private func request(_ name: String, id: String, ask: [String: Any] = ["by": "auto"]) throws -> RemoteCustodyLink.Request {
        let row = try vectors.request(name)
        return try XCTUnwrap(RemoteCustodyLink.request(JSONSerialization.data(withJSONObject: [
            "request": row.statement.base64EncodedString(), "signature": row.signature.base64EncodedString(), "unlock_id": id,
            "ask": ask])))
    }

    private func hints() throws -> [String] {
        try vectors.list("unlock_hints").map { try CustodyVectors.json(XCTUnwrap($0["object"])) }
    }

    private func cred(_ state: LockState = .locked, cause: CredCause = .start, since: UInt64 = 10, lock: UInt64 = 0,
        by: String? = nil) -> CredState {
        CredState(state: state, since: since, cause: cause, by: by, lock: lock, defaults: [], tools: nil)
    }

    private func assertThrows(_ expected: RemotePhoneCustody.LockRefused, _ work: () async throws -> Void) async {
        do { try await work(); XCTFail("\(expected)") }
        catch { XCTAssertEqual(error as? RemotePhoneCustody.LockRefused, expected) }
    }

    private func assertDeclined(_ work: () async throws -> Void) async {
        do { try await work(); XCTFail("went without the owner") }
        catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
    }

    private func revision(_ custody: RemotePhoneCustody) -> Int { custody.presentation()["lockRevision"] as? Int ?? -1 }

    private func welcome(_ features: [String] = ["host.unlock"], cred: CredState? = nil) -> WelcomeInfo {
        WelcomeInfo(principal: "member:dev-phone", clientKind: "native", permissions: ["control", "manage", "view"], revision: 9,
            features: features, accountId: vectors.account, atemDeviceId: "host-a", hostTrustGen: 1, attachmentGen: "attachment-a",
            controllerSession: "controller-a", runtimeGen: "runtime-a", authorizationMsLeft: 60_000, serverTime: 0,
            head: LogHead(seq: 7, hash: "head"), pendingRecovery: [], channelId: "channel-a", scopeJson: nil, verifier: nil,
            displayName: "Studio", cred: cred, json: "{}")
    }

    private func session(_ op: String, _ fields: [String: Any]) throws -> RemoteAgentChannel.Event {
        var data: [String: Any] = ["v": 1, "op": op, "id": "aaaaaaaa-0000-4000-8000-0000000000d4"]
        data.merge(fields) { $1 }
        let json = try CustodyVectors.json(["type": "session", "data": data])
        return .update(.family(family: "session", op: op, json: json))
    }

    private func denial(_ body: UnlockAnswerBody?) -> UnlockDenied? {
        if case .denied(let denied)? = body { return denied }
        return nil
    }

    private func linkJSON(_ index: Int) throws -> [String: Any] {
        let sent = linkSent[index]
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: RemoteCustodyLink.answer(sent.body, unlockID: sent.id))
            as? [String: Any])
        return try XCTUnwrap(frame["data"] as? [String: Any])
    }

    // MARK: The phone's keys

    func testEveryPhoneReadVectorThroughThePhonesKeys() throws {
        var checked = 0
        for row in try vectors.list("reads") where row["reader"] as? String == "dev-phone" && !(row["floor"] is [String: Any]) {
            let name = try XCTUnwrap(row["name"] as? String)
            let expect = try XCTUnwrap(row["expect"] as? [String: Any])
            let custodian = try RemoteCustodian(account: vectors.account, genesis: vectors.genesis, device: "dev-phone",
                encKeyID: RemotePhoneCustodyKeyProvider.encKeyID, provider: keys, persist: { _ in },
                wall: { [row] in row["custodian_now"] as? UInt64 ?? 0 })
            let outcome = try custodian.read(vectors.object(try XCTUnwrap(row["object"] as? String)),
                log: vectors.log(head: try XCTUnwrap(row["head"] as? Int)))
            let code = expect["outcome"] as? String
            switch outcome {
            case .held(let held, _):
                XCTAssertEqual(code, "accepted", name)
                XCTAssertEqual(held.storageKey, CustodyVectors.hex(try XCTUnwrap(expect["storage_key"] as? String)), name)
            case .fallback(_, let got, _): XCTAssertEqual(got, code, name)
            case .listBehind: XCTAssertEqual(code, "list_behind", name)
            case .refused(let got): XCTAssertEqual(got, code, name)
            }
            checked += 1
        }
        XCTAssertGreaterThanOrEqual(checked, 5)
    }

    func testReadsAreSignedRoutinelyAndAGrantOnlyWithTheOwnersApproval() throws {
        let input = try RemoteCustodyRead.input(challenge: String(repeating: "CQ", count: 22), device: "dev-phone",
            genesis: vectors.genesis, host: "host-a")
        let signature = try P256.Signing.ECDSASignature(rawRepresentation: keys.signRead(input))
        XCTAssertTrue(crypto.signing.publicKey.isValidSignature(signature, for: input))
        let report = try RemoteCustodyRead.input(label: hostUnlockedLabel(), challenge: String(repeating: "CQ", count: 22),
            device: "dev-phone", genesis: vectors.genesis, host: "host-a")
        XCTAssertTrue(crypto.signing.publicKey.isValidSignature(try .init(rawRepresentation: keys.signRead(report)), for: report))
        XCTAssertThrowsError(try keys.signRead(Data("not a custody read".utf8)))

        let grant = SignRequest(keyId: "dev-phone", purpose: .unlockGrant, freshConfirmation: true, label: "atem-unlock-grant-v2",
            input: Data(repeating: 7, count: 48), bodyJson: #"{"unlock":1}"#)
        XCTAssertThrowsError(try keys.sign(request: grant), "no prompt approved it")
        try keys.approval.approve(grant)
        let other = SignRequest(keyId: "dev-phone", purpose: .unlockGrant, freshConfirmation: true, label: "atem-unlock-grant-v2",
            input: Data(repeating: 8, count: 48), bodyJson: #"{"unlock":2}"#)
        XCTAssertThrowsError(try keys.sign(request: other), "the approval names one exact grant")
        try keys.approval.approve(grant)
        let signed = try keys.sign(request: grant)
        XCTAssertTrue(crypto.signing.publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: signed),
            for: grant.input))
        XCTAssertThrowsError(try keys.sign(request: grant), "spent by its signature")
        XCTAssertThrowsError(try keys.publicKey(keyId: "dev-mac"))
        XCTAssertEqual(try keys.publicKey(keyId: "enc").raw, crypto.encryption.publicKey.rawRepresentation)
    }

    /// The contract's statements under its manager's key, held by a phone.
    func testLockStatementsAreSignedOnlyAsTheCoreAsks() throws {
        let (log, _, _) = try CredVectors.list()
        crypto = VectorPhoneCryptography(VectorKeyProvider(device: "mgr-1", auth: CredVectors.managerSecret, enc: CredVectors.managerSecret))
        record = nil
        let phone = try RemoteAppleDeviceIdentity(issuer: "https://auth.dev.agora.build", accountID: "account-phone", crypto: crypto,
            read: { [unowned self] in record }, write: { [unowned self] in record = $0 })
        let keys = RemotePhoneCustodyKeyProvider(identity: phone, keyID: "mgr-1-key")
        let rows = try XCTUnwrap(CredVectors.json("credentials-host-lock-v1")["statements"] as? [[String: Any]])
        func statement(_ name: String) throws -> Data {
            CredVectors.hex(try XCTUnwrap(rows.first { $0["name"] as? String == name }?["statement"] as? String))
        }
        func request(_ time: UInt64, locked: Bool, auto: Bool, over previous: CredSigned?) throws -> HostLockRequest {
            try HostLockRequest(log: log, signer: "mgr-1", hostId: "dev-1", locked: locked, autoUnlock: auto, time: time,
                previous: previous, keyId: "mgr-1-key")
        }
        let lock = try request(1_800_000_050_000, locked: true, auto: true, over: nil)
        XCTAssertEqual(lock.statementBytes(), try statement("a_first_lock"))
        let signature = try lock.finish(signature: keys.signLock(lock.signRequest(), confirmed: false))
        XCTAssertEqual(try verifyHostLock(log: log, statement: lock.statementBytes(), signature: signature, heldCounter: 0).counter, 1)

        let clear = try request(1_800_000_050_002, locked: false, auto: true,
            over: CredSigned(statement: lock.statementBytes(), signature: signature)).signRequest()
        XCTAssertThrowsError(try keys.signLock(clear, confirmed: false), "it gives access back: the owner confirms it first")
        XCTAssertNoThrow(try keys.signLock(clear, confirmed: true))
        let signed = lock.signRequest()
        for (other, message) in [
            (SignRequest(keyId: "enc", purpose: signed.purpose, freshConfirmation: false, label: signed.label, input: signed.input,
                bodyJson: nil), "another key"),
            (SignRequest(keyId: signed.keyId, purpose: signed.purpose, freshConfirmation: false, label: "atem-cred-row-v1",
                input: signed.input, bodyJson: nil), "another statement"),
            (SignRequest(keyId: signed.keyId, purpose: .hostLock, freshConfirmation: false, label: signed.label, input: signed.input,
                bodyJson: nil), "a fresh one that says it isn't"),
            (SignRequest(keyId: signed.keyId, purpose: .channel, freshConfirmation: false, label: signed.label, input: signed.input,
                bodyJson: nil), "another purpose")
        ] { XCTAssertThrowsError(try keys.signLock(other, confirmed: true), message) }
    }

    // MARK: The home link

    func testEveryAnswerEchoesItsUnlockID() async throws {
        let custody = subject()
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: second))
        custody.linkRequest(host: "host-a", link: "link-1", try request("other-host", id: third))
        try await settle { custody.requests.count == 2 && linkSent.count == 1 }
        XCTAssertEqual(custody.requests.map(\.unlockID), [first, second])
        XCTAssertEqual(linkSent[0].id, third)
        XCTAssertEqual(denial(linkSent[0].body)?.code, .noCustody, "an automatic refusal doesn't wait its turn")

        await assertThrows(.requestEnded) { try await custody.unlockHost("host-a", session: "ses-1", reason: "Unlock Studio.") }
        XCTAssertTrue(authentications.isEmpty, "that session asks for nothing")
        authenticates = false
        await assertDeclined { try await custody.unlockHost("host-a", reason: "Unlock Studio.") }
        XCTAssertEqual(custody.requests.map(\.unlockID), [first, second])
        XCTAssertEqual(linkSent.count, 1, "a failed Face ID releases nothing")
        authenticates = true
        try await custody.unlockHost("host-a", reason: "Unlock Studio.")
        XCTAssertEqual(authentications, ["Unlock Studio.", "Unlock Studio."])
        XCTAssertTrue(oldKeys.isEmpty)
        XCTAssertEqual(linkSent.count, 2)
        XCTAssertEqual(linkSent[1].link, "link-1")
        guard case .grant(let wire) = linkSent[1].body else { return XCTFail("a grant") }
        let statement = try vectors.request("for-epoch-2").statement
        XCTAssertNoThrow(try unlockCheckGrant(log: vectors.log(head: 7, now: wall.now), grant: wire, request: statement,
            accountId: vectors.account, deviceId: "host-a"))
        XCTAssertEqual(Set(try linkJSON(1).keys), ["grant", "encapped_key", "ciphertext", "unlock_id"])
        XCTAssertEqual(try linkJSON(1)["unlock_id"] as? String, first)

        XCTAssertEqual(custody.requests.map(\.unlockID), [second])
        await assertThrows(.requestEnded) { try await custody.denyHostUnlock("host-a", first) }
        await assertThrows(.requestEnded) { try await custody.denyHostUnlock("host-b", second) }
        try await custody.denyHostUnlock("host-a", second)
        XCTAssertEqual(try linkJSON(2)["unlock_id"] as? String, second)
        XCTAssertEqual(try linkJSON(2)["code"] as? String, "owner_denied")
        XCTAssertNil(try linkJSON(2)["revoked"])
        XCTAssertTrue(custody.requests.isEmpty)
        XCTAssertTrue(revoked.isEmpty)
    }

    func testAnOldKeyAsksForReleaseOldKeyAfterFaceID() async throws {
        wall.now = 1_794_128_100_000
        let custody = subject()
        custody.linkRequest(host: "host-a", link: "link-1", try request("ten-days", id: first))
        try await settle { custody.requests.count == 1 }
        let page = try await custody.hostLock("host-a")
        XCTAssertEqual(page["request"] as? [String: String], ["id": first, "by": "auto", "change": "oldKey"])
        authenticates = false
        await assertDeclined { try await custody.unlockHost("host-a", reason: "Unlock Studio.") }
        XCTAssertTrue(oldKeys.isEmpty, "Release Old Key comes after the fresh confirmation")
        authenticates = true
        releasesOldKey = false
        await assertDeclined { try await custody.unlockHost("host-a", reason: "Unlock Studio.") }
        XCTAssertEqual(oldKeys.map(\.host), ["\u{2068}Studio\u{2069} (host-a)"])
        XCTAssertEqual(oldKeys.map(\.stale.days), [10])
        XCTAssertTrue(linkSent.isEmpty)
        XCTAssertEqual(custody.requests.count, 1, "it still waits")
        releasesOldKey = true
        try await custody.unlockHost("host-a", reason: "Unlock Studio.")
        guard case .grant? = linkSent.first?.body else { return XCTFail("a grant after both confirmations") }
        XCTAssertTrue(custody.requests.isEmpty)
    }

    func testALostLinkClosesItsPromptsUnanswered() async throws {
        let custody = subject()
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        custody.linkLost(host: "host-a", link: "link-1")
        XCTAssertTrue(custody.requests.isEmpty)
        await assertThrows(.requestEnded) { try await custody.denyHostUnlock("host-a", first) }
        XCTAssertTrue(linkSent.isEmpty)
    }

    // MARK: A host's lock

    /// The owner's one confirmation covers the statement that clears a lock and the grant after it.
    func testAnUnlockClearsALockFirstAndReleasesNothingWithoutThat() async throws {
        let custody = subject()
        try await custody.lockHost("host-a")
        XCTAssertTrue(authentications.isEmpty, "a lock asks nobody")
        XCTAssertEqual(station.locks.held("host-a").map { [$0.locked, $0.auto] }, [true, true])
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }

        station.locks.beforeStore = { throw RemoteCustodyStationError.unavailable }
        do { try await custody.unlockHost("host-a", reason: "Unlock Studio."); XCTFail("released a key over a lock") }
        catch { XCTAssertEqual(error as? RemoteCustodyStationError, .unavailable) }
        XCTAssertTrue(linkSent.isEmpty)
        XCTAssertEqual(custody.requests.count, 1, "it still waits")

        try await custody.unlockHost("host-a", reason: "Unlock Studio.")
        XCTAssertEqual(authentications.count, 2, "one for each try")
        XCTAssertEqual(station.locks.events, ["lock 1", "lock 2", "grant"])
        XCTAssertEqual(station.locks.held("host-a").map { [$0.locked, $0.auto] }, [false, true])
        XCTAssertTrue(custody.requests.isEmpty)

        // Over the home link only the host's own report says it took the grant: the Station is told once.
        for _ in 0..<2 {
            custody.credReported(cred(.unlocked, cause: .grant, lock: 2, by: "dev-phone"), host: "host-a")
        }
        try await settle { station.locks.reports.count == 1 }
        XCTAssertEqual(station.locks.reports.first?.device, "dev-phone")
    }

    /// The Mac keeps an `atem cred lock` at the Station while this phone's prompt for that host waits.
    func testALockAnotherManagerSetsWhileThePromptWaitsIsClearedByTheSameApproval() async throws {
        let custody = subject()
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        let lock = try HostLockRequest(log: vectors.log(head: 7, now: wall.now), signer: "dev-mac", hostId: "host-a", locked: true,
            autoUnlock: true, time: wall.now, previous: nil, keyId: "dev-mac")
        let signature = try lock.finish(signature: vectors.provider("dev-mac").auth.signature(for: lock.signRequest().input).rawRepresentation)
        _ = try await station.storeHostLock(RemoteCredentialSigned(statement: lock.statementBytes(), signature: signature),
            genesis: vectors.genesis, host: "host-a")

        try await custody.unlockHost("host-a", reason: "Unlock Studio.")
        XCTAssertEqual(authentications.count, 1)
        XCTAssertEqual(station.locks.events, ["lock 1", "lock 2", "grant"])
        XCTAssertEqual(station.locks.held("host-a").map { [$0.locked, $0.auto] }, [false, true])
        XCTAssertTrue(custody.requests.isEmpty)
    }

    func testUnlockAutomaticallyAsksTheOwnerOnlyToTurnItOn() async throws {
        let custody = subject()
        var asked = 0
        try await custody.setAutomaticUnlock("host-a", false) { asked += 1; return true }
        XCTAssertEqual(asked, 0)
        var page = try await custody.hostLock("host-a")
        XCTAssertEqual(page["automatic"] as? Bool, false)
        await assertDeclined { try await custody.setAutomaticUnlock("host-a", true) { asked += 1; return false } }
        XCTAssertEqual(station.locks.held("host-a")?.counter, 1)
        try await custody.setAutomaticUnlock("host-a", true) { asked += 1; return true }
        XCTAssertEqual(asked, 2)
        page = try await custody.hostLock("host-a")
        XCTAssertEqual(page["automatic"] as? Bool, true)
    }

    func testThePageReadsTheHostsOwnReportAndTheUnlockThatWaits() async throws {
        let custody = subject()
        let none = try await custody.hostLock("host-a")
        XCTAssertTrue(none.isEmpty, "nothing says yet, and it has no statement")

        custody.credReported(cred(.session(sessions: ["ses-1"]), cause: .grant, since: 1_793_264_007_000, by: "dev-mac"), host: "host-a")
        var page = try await custody.hostLock("host-a")
        var state = try XCTUnwrap(page["state"] as? [String: Any])
        XCTAssertEqual(state["state"] as? String, "session")
        XCTAssertEqual(state["since"] as? UInt64, 1_793_264_007_000)
        XCTAssertEqual(state["cause"] as? String, "grant")
        XCTAssertEqual(state["by"] as? String, "dev-mac")
        XCTAssertEqual(state["sessions"] as? [[String: String]], [["id": "ses-1", "name": "An agent"]])
        XCTAssertNil(page["copied"])

        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        station.locks.readError = RemoteCustodyStationError.unavailable
        custody.credReported(cred(cause: .sessionEnd), host: "host-a")
        page = try await custody.hostLock("host-a")
        state = try XCTUnwrap(page["state"] as? [String: Any])
        XCTAssertEqual(state["cause"] as? String, "session_end")
        XCTAssertNil(state["by"], "no manager did it")
        XCTAssertEqual(page["request"] as? [String: String], ["id": first, "by": "auto", "change": "unchecked"],
            "a Station that can't be read hides nothing that waits")

        custody.credReported(nil, host: "host-a")
        page = try await custody.hostLock("host-a")
        XCTAssertNil(page["state"], "a host with no list pinned reports none")
        let other = try await custody.hostLock("host-b")
        XCTAssertTrue(other.isEmpty)
    }

    func testAHostSaysWhichAgentToolsItReadAndLacks() {
        let custody = subject()
        custody.credReported(cred(), host: "host-a")
        let before = revision(custody)
        XCTAssertTrue(custody.hostTools.isEmpty, "nothing said, nothing shown")
        var report = cred()
        report.tools = HostTools(version: 3, missing: ["dialf"])
        custody.credReported(report, host: "host-a")
        XCTAssertEqual(custody.hostTools as NSDictionary, ["host-a": ["version": 3, "missing": ["dialf"]] as [String: Any]])
        XCTAssertGreaterThan(revision(custody), before, "the page reads again")
    }

    func testAHostsChannelReportsItsLockAndTakesTheStatement() async throws {
        let custody = subject()
        async let done: Void = custody.unlockHost("host-a", reason: "Unlock Studio.")
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred())))
        try await settle { sent(.unlockBegin) != nil }
        observers["host-a"]?(.update(.credChanged(cred: cred(.unlocked, cause: .grant, by: "dev-mac"))))
        let state = try await custody.hostLock("host-a")["state"] as? [String: Any]
        XCTAssertEqual(state?["state"] as? String, "unlocked")
        try await custody.lockHost("host-a")
        XCTAssertEqual(channels["host-a"]?.locks, [try XCTUnwrap(station.locks.locks["host-a"])])
        XCTAssertTrue(agentLocks.isEmpty)

        observers["host-a"]?(.update(.error(code: "stale_target", re: sent(.unlockBegin), detail: nil, json: "{}")))
        try await done
        custody.stopPolling()
        try await custody.lockHost("host-a")
        XCTAssertEqual(agentLocks, ["host-a"], "the agent channel, if that is open")
    }

    /// `atem cred lock`: kept outside the host, but not while someone unlocks it here.
    func testALockByCommandIsKeptUnlessAnUnlockWaits() async throws {
        let custody = subject()
        station.hints = [try hints()[1]]
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome()))
        custody.credReported(cred(cause: .command), host: "host-a")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(station.locks.stores, 0, "its unlock is on its way here")
        let row = try vectors.request("for-epoch-2")
        observers["host-a"]?(try session("unlock_pending", ["re": "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id": first,
            "request": row.statement.base64EncodedString(), "signature": row.signature.base64EncodedString(), "ask": ["by": "auto"]]))
        try await settle { custody.requests.count == 1 }
        custody.credReported(cred(since: 11), host: "host-a")
        custody.credReported(cred(cause: .command), host: "host-a")
        try await Task.sleep(nanoseconds: 30_000_000)
        XCTAssertEqual(station.locks.stores, 0, "it waits for the owner")

        try await answering(cred: cred(cause: .command)) { [first] in try await custody.denyHostUnlock("host-a", first) }
        try await settle { station.locks.stores == 1 }
        XCTAssertEqual(station.locks.held("host-a").map { [$0.locked, $0.auto] }, [true, true])
        XCTAssertTrue(authentications.isEmpty)
    }

    // MARK: Unlock Host, and a session's request

    private static let credFeatures = ["host.unlock", "host.creds"]
    private let agent = "ses-abcdefgh2345"

    private func pending(_ id: String, re: String, ask: [String: Any]) throws -> RemoteAgentChannel.Event {
        let row = try vectors.request("for-epoch-2")
        return try session("unlock_pending", ["re": re, "unlock_id": id, "request": row.statement.base64EncodedString(),
            "signature": row.signature.base64EncodedString(), "ask": ask])
    }

    /// The id of the last `operation` this phone sent `host-a`.
    private func sent(_ operation: RemoteAgentOperation) -> String? {
        channels["host-a"]?.performed.last { $0.operation == operation }?.id
    }

    /// The channel the owner's answer goes over: the one that read the unlock closed when it needed a person.
    @discardableResult
    private func answering(cred: CredState? = nil, _ answer: @escaping @MainActor () async throws -> Void) async throws -> PhoneUnlockChannel {
        try await settle { channels["host-a"]?.closed == true }
        let reading = channels["host-a"], asked = asks
        let done = Task { @MainActor in try await answer() }
        try await settle { asks == asked + 1 && channels["host-a"] !== reading }
        observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred)))
        try await done.value
        answerReads()
        return try XCTUnwrap(channels["host-a"])
    }

    /// The host's answers to what a channel reads as it opens.
    private func answerReads() {
        for read in channels["host-a"]?.performed ?? [] {
            switch read.operation {
            case .credRequests, .activityList: observers["host-a"]?(.update(.error(code: "busy", re: read.id, detail: nil, json: "{}")))
            default: break
            }
        }
    }

    private func agentInfo() -> SessionInfo {
        SessionInfo(sessionId: agent, processGen: "33333333-3333-4333-8333-333333333333", provider: "claude", cwdLabel: "app",
            state: "running", activity: "idle", controllerSession: nil, leaseEpoch: nil, capabilities: [], model: nil, models: [],
            signIn: nil, lastMessage: nil, groupId: "prj-11111111", json: "{}")
    }

    func testUnlockHostAsksTheHostOverAChannelOfItsOwnThatStaysUntilTheHostTookTheKey() async throws {
        let custody = subject()
        async let done: Void = custody.unlockHost("host-a", reason: "Unlock Studio.")
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred())))
        try await settle { sent(.unlockBegin) != nil }
        answerReads()
        observers["host-a"]?(try pending(first, re: XCTUnwrap(sent(.unlockBegin)), ask: ["by": "person"]))
        try await done
        let channel = try XCTUnwrap(channels["host-a"])
        guard case .unlockAnswer(first, .grant)? = channel.sent.last else { return XCTFail("a grant on the channel") }
        XCTAssertEqual(authentications, ["Unlock Studio."])
        XCTAssertTrue(custody.requests.isEmpty, "nothing to review: the owner opened it here")
        XCTAssertFalse(channel.closed)
        observers["host-a"]?(try session("unlock_result", ["re": "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id": first,
            "outcome": "accepted"]))
        XCTAssertTrue(channel.closed)
        try await settle { station.locks.reports.count == 1 }
    }

    func testAnUnlockHostTheHostRefusesSaysSoAndOneThatIsUnlockedIsDone() async throws {
        for (code, isDone) in [("stale_target", true), ("busy", false)] {
            channels = [:]
            let custody = subject()
            async let done: Void = custody.unlockHost("host-a", reason: "Unlock Studio.")
            try await settle { channels["host-a"] != nil }
            observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred())))
            try await settle { sent(.unlockBegin) != nil }
            answerReads()
            observers["host-a"]?(.update(.error(code: code, re: sent(.unlockBegin), detail: nil, json: "{}")))
            do { try await done; XCTAssertTrue(isDone) }
            catch { XCTAssertEqual(error as? RemoteUnlockCustodian.Failure, isDone ? nil : .refused(code)) }
            XCTAssertEqual(channels["host-a"]?.closed, true)
        }
        XCTAssertTrue(authentications.isEmpty)
    }

    /// "This session" answers the session's request; "Until locked" the whole host's, which this phone asks for.
    func testASessionsRequestSaysWhoAsksAndIsAnsweredForItOrForTheWholeHost() async throws {
        for wholeHost in [false, true] {
            channels = [:]
            authentications = []
            asks = 0
            requests.agents = { [agent] in
                $0 == "host-a" ? [agent: .init(provider: "claude", process: "p", group: "prj-11111111", state: "running")!] : nil
            }
            let custody = subject()
            station.hints = [try hints()[1]]
            _ = await custody.poll()
            try await settle { channels["host-a"] != nil }
            let reading = try XCTUnwrap(channels["host-a"])
            observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred())))
            XCTAssertTrue(reading.performed.isEmpty, "it reads the unlock and nothing else")
            observers["host-a"]?(try pending(first, re: "aaaaaaaa-0000-4000-8000-0000000000d3",
                ask: ["by": "session", "session_id": agent]))
            try await settle { custody.requests.count == 1 }
            let page = try await custody.hostLock("host-a")
            let request = try XCTUnwrap(page["request"] as? [String: Any])
            XCTAssertEqual(request["by"] as? String, "session")
            XCTAssertEqual(request["session"] as? [String: String], ["id": agent, "name": "Claude Code", "group": "prj-11111111"])
            XCTAssertNil(request["change"])
            if wholeHost {
                async let done: Void = custody.unlockHost("host-a", reason: "Unlock Studio.")
                try await settle { asks == 1 && channels["host-a"] !== reading }
                observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred())))
                try await settle { sent(.unlockBegin) != nil }
                observers["host-a"]?(try pending(second, re: XCTUnwrap(sent(.unlockBegin)), ask: ["by": "person"]))
                try await done
                XCTAssertEqual(custody.requests.map(\.unlockID), [first], "the host ends the session's own")
            } else {
                try await answering { [agent] in try await custody.unlockHost("host-a", session: agent, reason: "Unlock Studio.") }
                XCTAssertTrue(custody.requests.isEmpty)
            }
            guard case .unlockAnswer(let id, .grant)? = channels["host-a"]?.sent.last else { return XCTFail("a grant") }
            XCTAssertEqual(id, wholeHost ? second : first)
            XCTAssertEqual(authentications.count, 1)
            XCTAssertEqual(asks, 1)
            XCTAssertEqual(reading.sent.count, 1, "nothing but the reading went over the first")
        }
    }

    // MARK: Agents' requests

    private func asked(_ id: String, _ reference: String = "NPM_TOKEN") -> [String: Any] {
        ["request_id": id, "ref": reference, "why": "Publish the package", "created_at": wall.now - 1000,
            "expires_at": wall.now - 1000 + 86_400_000, "session_id": agent, "group_id": CredVectors.groupID]
    }

    private func answer(_ operation: RemoteAgentOperation, _ op: String, _ fields: [String: Any]) throws {
        observers["host-a"]?(try session(op, fields.merging(["re": XCTUnwrap(sent(operation))]) { mine, _ in mine }))
    }

    /// The hint names the request; the channel its answer needs reads the host's own list first.
    func testAnAgentsRequestIsShownFromItsHintAndDeniedOverAChannelOfItsOwn() async throws {
        let push = try KeyVectors.load("r9-vectors-push-hint")
        wall.now = try XCTUnwrap(push["verifier_now"] as? UInt64)
        station.requestHints = try XCTUnwrap(push["cred_requested"] as? [Any]).map { try CustodyVectors.json($0) }.filter {
            $0.contains("\"state\":\"open\"") && $0.contains("\"device_id\":\"dev-phone\"")
        }
        XCTAssertFalse(station.requestHints.isEmpty)
        let custody = subject(), shown = revision(custody)
        _ = await custody.poll()
        XCTAssertEqual(custody.agentRequests.count, station.requestHints.count)
        XCTAssertGreaterThan(revision(custody), shown, "the pages read again")
        let row = try XCTUnwrap(custody.agentRequests.first)
        XCTAssertEqual(row["kind"] as? String, "credential")
        XCTAssertEqual(row["host"] as? String, "host-a")
        XCTAssertNotNil(row["expiresAt"] as? UInt64)
        XCTAssertEqual(connects, 0, "a hint opens no channel")
        XCTAssertTrue(authentications.isEmpty)

        let id = try XCTUnwrap(row["id"] as? String)
        async let outcome = custody.answerAgentRequest(id, "denied")
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred())))
        channels["host-a"]?.sessions = [agentInfo()]
        observers["host-a"]?(.update(.registry(outcome: "applied")))
        try await settle { channels["host-a"]?.performed.filter { $0.operation == .credRequests }.count == 2 }
        for read in channels["host-a"]?.performed.filter({ $0.operation == .credRequests }) ?? [] {
            observers["host-a"]?(try session("cred_requests_result", ["re": read.id, "requests": [asked(id)]]))
        }
        try await settle { sent(.credAnswer(request: id, answer: .denied)) != nil }
        XCTAssertEqual(custody.agentRequests.first?["agent"] as? String, "Claude Code")
        try answer(.credAnswer(request: id, answer: .denied), "cred_answer_result", ["request_id": id, "outcome": "recorded"])
        let recorded = try await outcome
        XCTAssertEqual(recorded, "recorded")
        XCTAssertTrue(custody.agentRequests.isEmpty)
        XCTAssertTrue(authentications.isEmpty, "a denial asks for no Face ID")
        let again = try await custody.answerAgentRequest(id, "session")
        XCTAssertEqual(again, "ended")
        do { _ = try await custody.answerAgentRequest(id, "always"); XCTFail("no such answer") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .invalidInput) }
        await assertThrows(.requestEnded) { try await custody.replyToAgentRequest(id, "Hello") }
    }

    func testWhyAnAnswerDidntGoReadsAsThePageShowsIt() {
        XCTAssertEqual(RemotePhoneCustody.requestFailure(RemotePhoneCustody.LockRefused.requestEnded).message, "This request has ended.")
        XCTAssertEqual(RemotePhoneCustody.requestFailure(RemoteAgentRequests.Failure.agentStopped, replying: true).message, "This agent has stopped.")
        for error: Error in [RemoteChannelError.notReady, RemoteHostReadError.unavailable, RemoteOwnerAuthenticationError.denied] {
            XCTAssertEqual(RemotePhoneCustody.requestFailure(error).message, "The answer wasn’t sent. Try again.")
            XCTAssertEqual(RemotePhoneCustody.requestFailure(error, replying: true).message, "The reply wasn’t sent. Try again.")
        }
        XCTAssertEqual(RemotePhoneCustody.requestFailure(RemoteCredentialError.takeoverRequired(signer: nil)).code, "credentials_lost")
        XCTAssertEqual(RemotePhoneCustody.requestFailure(AccountLoginError.changed).code, "context_changed")
        XCTAssertEqual(RemotePhoneCustody.requestFailure(CancellationError()).message, RemoteCredentialError.cancelled.localizedDescription)
    }

    /// A group's page reads and decides on hosts whose agents this phone isn't showing.
    func testAGroupsActivityIsReadAndDecidedOverAChannelOfItsOwn() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "host-work-items-v1", withExtension: "json", subdirectory: "Fixtures"))
        let results = try XCTUnwrap((JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])?["results"] as? [[String: Any]])
        let answer = try XCTUnwrap(results.first { $0["name"] as? String == "the first page, more to come" }?["result"] as? [String: Any])
        let custody = subject(), read = RemoteAgentOperation.activityList(group: CredVectors.groupID, after: 0)
        async let page = custody.groupActivity(host: "host-a", group: CredVectors.groupID, after: 0)
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome(Self.credFeatures)))
        try await settle { sent(read) != nil }
        observers["host-a"]?(try session("host_work_result", answer.merging(["re": XCTUnwrap(sent(read))]) { $1 }))
        let got = try await page
        XCTAssertTrue(got.more)
        XCTAssertFalse(got.entries.isEmpty)

        let id = got.entries[0].id, cancel = RemoteAgentOperation.workCancel(item: id)
        async let decided: Void = custody.sendWorkRequest("cancel", id: id, host: "host-a")
        try await settle { sent(cancel) != nil }
        observers["host-a"]?(.update(.error(code: "stale_target", re: sent(cancel), detail: nil, json: "{}")))
        do { try await decided; XCTFail("the host refused") }
        catch { XCTAssertEqual(RemotePhoneCustody.activityFailure(error).code, "stale_target") }
        XCTAssertEqual(connects, 1, "one channel for both")
    }

    func testDecliningToReadAGroupsActivityHasACodeOfItsOwn() async throws {
        let custody = subject()
        for (error, code) in [(RemoteOwnerAuthenticationError.denied, "owner_declined"),
                              (RemoteOwnerAuthenticationError.notForeground, "request_unavailable")] {
            connectError = error
            do {
                _ = try await custody.groupActivity(host: "host-a", group: CredVectors.groupID, after: 0)
                XCTFail("no channel opened")
            } catch { XCTAssertEqual(RemotePhoneCustody.activityFailure(error).code, code) }
        }
        XCTAssertEqual(RemotePhoneCustody.activityFailure(RemoteChannelError.notReady).code, "request_unavailable")
    }

    /// Over the agent channel, which the Agents page opened: nothing else is opened.
    func testAnApprovalOverTheAgentChannelIsStoredAndTheSessionsAccessCanBeRemoved() async throws {
        let account = try await Account(), host = RequestingHost()
        try await account.custodian.save("NPM_TOKEN", "npm-1", in: .global)
        host.requests = [asked(third)]
        let store = account.store
        requests = .init(items: { $0 == RequestingHost.id ? host.items : nil },
            agents: { [agent] in $0 == RequestingHost.id ? [agent: .init(provider: "codex", process: "p", group: nil, state: "running")!] : nil },
            store: { store }, connections: { [] }, key: { _ in throw RemoteChannelError.notReady })
        let custody = subject()
        custody.channelReady(RequestingHost.id)
        try await settle { custody.agentRequests.count == 1 }
        let row = custody.agentRequests[0]
        XCTAssertEqual(Set(row.keys), ["id", "kind", "ref", "why", "host", "session", "agent", "group", "expiresAt"])
        XCTAssertEqual(row["agent"] as? String, "Codex")
        let outcome = try await custody.answerAgentRequest(third, "session")
        XCTAssertEqual(outcome, "recorded")
        XCTAssertEqual(host.answers, [.session])
        XCTAssertEqual(connects, 0)

        let list = try await custody.sessionAccesses()
        XCTAssertEqual(list.count, 1)
        let id = try XCTUnwrap(list[0]["id"] as? String)
        XCTAssertEqual(list[0] as? [String: String], ["id": id, "name": "NPM_TOKEN", "host": RequestingHost.id, "agent": "Codex"])
        let confirmations = account.asked
        try await custody.removeSessionAccess(id)
        XCTAssertNil(try account.hostRead(.host(RequestingHost.id), "NPM_TOKEN"))
        XCTAssertEqual(account.asked, confirmations)
    }

    func testASecondCopyIsLockedOnceByACustodianAndSaysWhy() async throws {
        let custody = subject()
        station.locks.copies = ["host-a"]
        await custody.secondCopies(["host-a"], genesis: "another list")
        XCTAssertEqual(station.locks.stores, 0)
        await custody.secondCopies(["host-a"], genesis: vectors.genesis)
        XCTAssertEqual(station.locks.held("host-a").map { [$0.locked, $0.auto] }, [true, true])
        XCTAssertEqual(custody.notices.map(\.title), ["\u{2068}Studio\u{2069} (host-a)"])
        XCTAssertEqual(custody.notices.map(\.text), ["Another computer says it is this host."])
        custody.dismissNotice(custody.notices[0].id)
        await custody.secondCopies(["host-a"], genesis: vectors.genesis)
        XCTAssertEqual(station.locks.stores, 1, "not again while it is locked")
        XCTAssertTrue(custody.notices.isEmpty)
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        var page = try await custody.hostLock("host-a")
        XCTAssertEqual((page["request"] as? [String: String])?["change"], "copy")
        XCTAssertEqual(page["copied"] as? Bool, true)
        await custody.secondCopies([], genesis: vectors.genesis)
        page = try await custody.hostLock("host-a")
        XCTAssertNil(page["copied"])

        head = 8
        station.locks.locks = [:]
        await subject().secondCopies(["host-a"], genesis: vectors.genesis)
        XCTAssertEqual(station.locks.stores, 1, "a demoted phone locks nothing")
    }

    func testNothingIsSignedWhileTheAppIsntInFront() async throws {
        let custody = subject()
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        inFront = false
        let signatures = crypto.signatures
        station.locks.copies = ["host-a"]
        await custody.secondCopies(["host-a"], genesis: vectors.genesis)
        do { try await custody.lockHost("host-a"); XCTFail("signed in the background") }
        catch { XCTAssertEqual(error as? RemoteOwnerAuthenticationError, .notForeground) }
        await assertThrows(.requestEnded) { try await custody.unlockHost("host-a", reason: "Unlock Studio.") }
        XCTAssertEqual(crypto.signatures, signatures)
        XCTAssertEqual(station.locks.stores, 0)
        XCTAssertTrue(linkSent.isEmpty)
    }

    func testAPairingClearsALockLeftOnTheHostsIDAndIsReported() async throws {
        let custody = subject()
        try await custody.lockHost("host-a")
        custody.credReported(cred(cause: .manager, lock: 1, by: "dev-phone"), host: "host-a")
        custody.paired("host-a", account: vectors.account, genesis: "another list")
        custody.paired("host-a", account: vectors.account, genesis: vectors.genesis)
        try await settle { station.locks.events.count == 3 }
        XCTAssertEqual(station.locks.events, ["lock 1", "lock 2", "report"])
        XCTAssertEqual(station.locks.held("host-a").map { [$0.locked, $0.auto] }, [false, true])
        XCTAssertTrue(authentications.isEmpty, "the pairing's own confirmation covers it")
        let page = try await custody.hostLock("host-a")
        XCTAssertNil(page["state"], "what it said was before this pairing")
    }

    /// The pages read a lock again when this moves, so a read never moves it.
    func testTheRevisionMovesWithWhatThePagesShow() async throws {
        let custody = subject()
        _ = try await custody.hostLock("host-a")
        var last = revision(custody)
        XCTAssertGreaterThan(last, 0, "custody started")
        _ = try await custody.hostLock("host-a")
        XCTAssertEqual(revision(custody), last)

        func moved(_ what: String) { XCTAssertGreaterThan(revision(custody), last, what); last = revision(custody) }
        let report = cred()
        custody.credReported(report, host: "host-a")
        moved("a report")
        custody.credReported(report, host: "host-a")
        XCTAssertEqual(revision(custody), last, "the same report")
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        moved("a request")
        try await custody.denyHostUnlock("host-a", first)
        moved("its answer")
        try await custody.lockHost("host-a")
        moved("a lock")

        storeFails = true
        do { try await custody.lockHost("host-a"); XCTFail("acted on a counter that isn't saved") } catch {}
        storeFails = false
        last = revision(custody)
        _ = try await custody.hostLock("host-a")
        XCTAssertEqual(revision(custody), last, "read again from its store")
    }

    // MARK: Removals

    func testASavedRemovalThatDoesntFinishIsRetriedOrCancelled() async throws {
        pending = ("host-a", 1)
        let custody = subject()
        _ = await custody.poll()
        revokeErrors = [RemoteRecoveryError.busy, RemoteRecoveryError.confirmationRequired]
        custody.retryRemoval("host-a")
        try await settle { custody.removals.count == 1 }
        XCTAssertEqual(custody.removals, [.init(host: "host-a", generation: 1, reason: "Another account change is in progress.",
            canCancel: true)])
        let shown = try XCTUnwrap((custody.presentation()["hostRemovals"] as? [[String: Any]])?.first)
        XCTAssertEqual(shown["hostName"] as? String, "Studio")
        XCTAssertEqual(shown["canCancel"] as? Bool, true)

        custody.retryRemoval("host-a")
        XCTAssertTrue(custody.removals.isEmpty)
        try await settle { custody.removals.count == 1 }
        XCTAssertEqual(custody.removals.first?.reason, "The removal wasn't confirmed.")
        custody.cancelRemoval("host-a")
        XCTAssertEqual(cancelled, ["host-a"])
        XCTAssertTrue(custody.removals.isEmpty)

        pending = ("host-a", 1)
        custody.reset()
        _ = await custody.poll()
        pending = nil
        revokeErrors = [RemoteRecoveryError.busy]
        custody.retryRemoval("host-a")
        try await settle { custody.removals.count == 1 }
        XCTAssertEqual(custody.removals.first?.canCancel, false, "nothing saved to cancel")
        custody.cancelRemoval("host-a")
        XCTAssertEqual(cancelled, ["host-a"])
        custody.retryRemoval("host-a")
        try await settle { revoked.count == 4 && custody.removals.isEmpty }
        XCTAssertEqual(revoked.map(\.1), [1, 1, 1, 1])
    }

    func testAnEarlierSavedRemovalIsFinishedOrCancelledFirst() async throws {
        pending = ("host-a", 1)
        let custody = subject()
        _ = await custody.poll()
        pending = ("host-b", 2)
        revokeErrors = [RemoteRecoveryError.requiresReview]
        custody.retryRemoval("host-a")
        try await settle { custody.removals.count == 2 }
        XCTAssertEqual(custody.removals.first, .init(host: "host-b", generation: 2, reason: "Removing it didn't finish.", canCancel: true))
        XCTAssertEqual(custody.removals.last?.host, "host-a")
        XCTAssertEqual(custody.removals.last?.reason, "Removing host-b is still waiting: retry or cancel that first.")
        XCTAssertEqual(custody.removals.last?.canCancel, false)
    }

    func testASavedRemovalIsOfferedWhenCustodyStartsAndLaterPutsItAside() async throws {
        pending = ("host-a", 1)
        let custody = subject()
        _ = await custody.poll()
        XCTAssertEqual(custody.removals, [.init(host: "host-a", generation: 1, reason: "Removing it didn't finish.", canCancel: true)])
        custody.dismissRemoval("host-a")
        XCTAssertTrue(custody.removals.isEmpty)
        XCTAssertTrue(cancelled.isEmpty, "Later keeps the saved removal")
    }

    // MARK: Hints and the phone's own channel

    func testAHintsUnlockIsReadWithNobodyAskedAndTheOwnersAnswerGoesOverAnotherChannel() async throws {
        let custody = subject()
        let hints = try hints()
        station.hints = [hints[0], hints[1]]
        _ = await custody.poll()
        try await settle { connects == 1 && channels["host-a"] != nil }
        let channel = try XCTUnwrap(channels["host-a"])
        XCTAssertTrue(channel.sent.isEmpty, "nothing goes out before the welcome")
        observers["host-a"]?(.ready(welcome()))
        guard case .unlockGet(let unlockID, _)? = channel.sent.first else { return XCTFail("unlock_get") }
        XCTAssertEqual(unlockID, first)
        _ = await custody.poll()
        XCTAssertEqual(connects, 1)
        XCTAssertEqual(channel.sent.count, 1, "a repeated hint is fetched once")

        let row = try vectors.request("for-epoch-2")
        observers["host-a"]?(try session("unlock_pending", ["re": "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id": first,
            "request": row.statement.base64EncodedString(), "signature": row.signature.base64EncodedString(), "ask": ["by": "person"]]))
        try await settle { custody.requests.count == 1 }
        XCTAssertEqual(station.reads.map(\.host), ["host-a"])
        try await settle { channel.closed }
        _ = await custody.poll()
        XCTAssertEqual(connects, 1, "a person's needs it no more")
        XCTAssertEqual(asks, 0, "reading an unlock asks nobody")

        let own = try await answering { try await custody.unlockHost("host-a", reason: "Unlock Studio.") }
        guard case .unlockAnswer(first, .grant)? = own.sent.last else { return XCTFail("unlock_answer on the owner's channel") }
        XCTAssertEqual(channel.sent.count, 1)
        XCTAssertTrue(channel.performed.isEmpty)
        XCTAssertTrue(linkSent.isEmpty)
        observers["host-a"]?(try session("unlock_result", ["re": "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id": first,
            "outcome": "accepted"]))
        XCTAssertTrue(own.closed, "the channel closes once nothing waits on it")
        station.hints = [hints[2]]
        _ = await custody.poll()
        XCTAssertEqual(connects, 2)
        XCTAssertEqual(asks, 1)
    }

    /// What the owner does while the phone reads an unlock by itself opens a channel of its own, and asks for it.
    func testTheChannelOpenedForAnUnlockIsLentToNothingElse() async throws {
        let push = try KeyVectors.load("r9-vectors-push-hint")
        let custody = subject()
        station.hints = [try hints()[1]]
        station.requestHints = try XCTUnwrap(push["cred_requested"] as? [Any]).map { try CustodyVectors.json($0) }.filter {
            $0.contains("\"state\":\"open\"") && $0.contains("\"device_id\":\"dev-phone\"")
        }
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        let reading = try XCTUnwrap(channels["host-a"])
        observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred())))
        XCTAssertEqual(asks, 0)
        let page = try await custody.hostLock("host-a")
        XCTAssertNil(page["state"], "nor does the host report its lock over it")
        try await custody.lockHost("host-a")
        XCTAssertEqual(agentLocks, ["host-a"])

        async let refused: Void = custody.unlockHost("host-a", reason: "Unlock Studio.")
        try await settle { asks == 1 && channels["host-a"] !== reading }
        observers["host-a"]?(.ready(welcome(Self.credFeatures, cred: cred())))
        try await settle { sent(.unlockBegin) != nil }
        answerReads()
        observers["host-a"]?(.update(.error(code: "stale_target", re: sent(.unlockBegin), detail: nil, json: "{}")))
        try await refused
        XCTAssertTrue(reading.performed.isEmpty)
        XCTAssertFalse(reading.closed, "the unlock still waits")
    }

    /// The Station's hint comes again and again; the owner's No is once.
    func testAnUnlockTheOwnerDeniedOpensNoChannelAgain() async throws {
        for answered in [true, false] {
            (connects, asks, channels) = (0, 0, [:])
            let custody = subject()
            station.hints = [try hints()[1]]
            _ = await custody.poll()
            try await settle { channels["host-a"] != nil }
            observers["host-a"]?(.ready(welcome()))
            observers["host-a"]?(try pending(first, re: "aaaaaaaa-0000-4000-8000-0000000000d3", ask: ["by": "person"]))
            try await settle { custody.requests.count == 1 }
            try await answering { [first] in try await custody.denyHostUnlock("host-a", first) }
            guard case .unlockAnswer(first, .denied)? = channels["host-a"]?.sent.last else { return XCTFail("the denial") }
            if answered {
                observers["host-a"]?(try session("unlock_result", ["re": "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id": first,
                    "outcome": "recorded"]))
                XCTAssertEqual(channels["host-a"]?.closed, true)
            } else { observers["host-a"]?(.closed(nil)) }
            wall.now += 100_000
            _ = await custody.poll()
            try await Task.sleep(nanoseconds: 20_000_000)
            XCTAssertEqual([connects, asks], [2, 1])
            wall.now -= 100_000
        }
    }

    /// An answer the host doesn't confirm holds the channel for a moment, not until the channel's own end.
    func testAnAnswerWithNoResultClosesTheChannelAfterAWhile() async throws {
        let custody = subject()
        station.hints = [try hints()[1]]
        station.copies = [:]
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome()))
        observers["host-a"]?(try pending(first, re: "aaaaaaaa-0000-4000-8000-0000000000d3", ask: ["by": "auto"]))
        try await settle { channels["host-a"]?.sent.count == 2 }
        guard case .unlockAnswer(first, .denied)? = channels["host-a"]?.sent.last else { return XCTFail("no copy of its key here") }
        _ = await custody.poll()
        XCTAssertEqual(channels["host-a"]?.closed, false)
        wall.now += RemoteUnlockChannels.patience
        _ = await custody.poll()
        XCTAssertEqual(channels["host-a"]?.closed, true)
    }

    func testTheChannelForAnUnlockClosesWhenThatExpires() async throws {
        let custody = subject()
        station.hints = [try hints()[1]]
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome()))
        _ = await custody.poll()
        XCTAssertEqual(channels["host-a"]?.closed, false)
        wall.now += 300_000
        _ = await custody.poll()
        XCTAssertEqual(channels["host-a"]?.closed, true)
        XCTAssertEqual(connects, 1)
    }

    func testAPendingRequestThatDoesntMatchItsHintIsIgnored() async throws {
        let custody = subject()
        station.hints = [try hints()[1]]
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome()))
        let row = try vectors.request("ten-days")
        observers["host-a"]?(try session("unlock_pending", ["re": "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id": first,
            "request": row.statement.base64EncodedString(), "signature": row.signature.base64EncodedString(), "ask": ["by": "person"]]))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(custody.requests.isEmpty)
        XCTAssertTrue(station.reads.isEmpty)
    }

    /// Over the link it always asks the owner. Over the phone's own channel an automatic one may need nobody.
    func testAnAutomaticUnlockFromTheLinkIsReadOverAChannelToo() async throws {
        station.hints = [try hints()[1]]
        let person = subject()
        person.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first, ask: ["by": "person"]))
        try await settle { person.requests.count == 1 }
        _ = await person.poll()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(connects, 0, "a person's needs no channel")

        let custody = subject()
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome()))
        guard case .unlockGet(first, _)? = channels["host-a"]?.sent.first else { return XCTFail("unlock_get") }
        XCTAssertEqual(asks, 0)
    }

    func testAHostWithoutUnlockClosesTheChannelAndAFailureWaitsItsTurn() async throws {
        station.hints = [try hints()[1]]
        let other = subject()
        _ = await other.poll()
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome([])))
        XCTAssertTrue(try XCTUnwrap(channels["host-a"]).closed)
        XCTAssertTrue(try XCTUnwrap(channels["host-a"]).sent.isEmpty)
        _ = await other.poll()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(connects, 1)

        connects = 0
        connectError = RemoteRecoveryTransportError.unavailable
        let failing = subject()
        _ = await failing.poll()
        try await settle { connects == 1 }
        _ = await failing.poll()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(connects, 1, "tried again after its backoff")
        wall.now += 10_000
        connectError = nil
        _ = await failing.poll()
        try await settle { connects == 2 }
    }

    func testLeavingTheFrontStopsPollingAndClosesThePhonesChannelsAndTheirPrompts() async throws {
        let custody = subject()
        station.hints = [try hints()[1]]
        custody.startPolling()
        try await settle { channels["host-a"] != nil && station.hintCalls >= 3 }
        observers["host-a"]?(.ready(welcome()))
        let row = try vectors.request("for-epoch-2")
        observers["host-a"]?(try session("unlock_pending", ["re": "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id": first,
            "request": row.statement.base64EncodedString(), "signature": row.signature.base64EncodedString(), "ask": ["by": "person"]]))
        try await settle { custody.requests.count == 1 }
        custody.stopPolling()
        XCTAssertTrue(try XCTUnwrap(channels["host-a"]).closed)
        XCTAssertTrue(custody.requests.isEmpty)
        // A call sent just before stopping may still be counted (the fake runs off the main actor); none starts after.
        try await Task.sleep(nanoseconds: 20_000_000)
        let calls = station.hintCalls
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(station.hintCalls, calls, "the polling loop stopped")
        XCTAssertEqual(connects, 1, "a poll still in flight opens nothing")
    }

    /// While the phone is locked or the app is away nothing is signed.
    func testAChannelThatCantBeSignedNowIsOpenedAtTheNextPoll() async throws {
        let errors: [RemoteOwnerAuthenticationError] = [.staleContext, .notForeground, .cancelled]
        for error in errors {
            connects = 0
            channels = [:]
            connectError = error
            let custody = subject()
            station.hints = [try hints()[1]]
            _ = await custody.poll()
            try await settle { connects == 1 }
            try await Task.sleep(nanoseconds: 20_000_000)
            connectError = nil
            _ = await custody.poll()
            try await settle { channels["host-a"] != nil }
            XCTAssertEqual(connects, 2, "\(error): tried again at once")
            observers["host-a"]?(.ready(welcome()))
            guard case .unlockGet(let unlockID, _)? = channels["host-a"]?.sent.first else { return XCTFail("\(error): unlock_get") }
            XCTAssertEqual(unlockID, first, "\(error)")
        }
    }

    func testAChannelThatClosesBeforeTheHostAnswersWaitsItsTurn() async throws {
        let custody = subject()
        station.hints = [try hints()[1]]
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        // The Station refused the upgrade: closed before the welcome.
        observers["host-a"]?(.closed(RemoteRelayHandshakeError(statusCode: 403)))
        _ = await custody.poll()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(connects, 1, "backed off")
        wall.now += 10_000
        _ = await custody.poll()
        try await settle { connects == 2 }

        // Closed after the welcome, before `unlock_pending`: twice as long.
        observers["host-a"]?(.ready(welcome()))
        observers["host-a"]?(.closed(nil))
        wall.now += 10_000
        _ = await custody.poll()
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(connects, 2)
        wall.now += 10_000
        _ = await custody.poll()
        try await settle { connects == 3 }

        // Once the host answered, a close before the check is done is only a lost path.
        observers["host-a"]?(.ready(welcome()))
        let row = try vectors.request("for-epoch-2")
        observers["host-a"]?(try session("unlock_pending", ["re": "aaaaaaaa-0000-4000-8000-0000000000d3", "unlock_id": first,
            "request": row.statement.base64EncodedString(), "signature": row.signature.base64EncodedString(), "ask": ["by": "person"]]))
        observers["host-a"]?(.closed(nil))
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(custody.requests.isEmpty)
        _ = await custody.poll()
        try await settle { connects == 4 }
    }

    func testAnErrorAnswerToUnlockGetIsAskedAgainAfterABackoff() async throws {
        let custody = subject()
        station.hints = [try hints()[1]]
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        let channel = try XCTUnwrap(channels["host-a"])
        observers["host-a"]?(.ready(welcome()))
        XCTAssertEqual(channel.sent.count, 1)
        observers["host-a"]?(.update(.error(code: "busy", re: "op-9", detail: nil, json: "{}")))
        _ = await custody.poll()
        XCTAssertEqual(channel.sent.count, 1, "another operation's error changes nothing")
        observers["host-a"]?(.update(.error(code: "busy", re: "op-1", detail: nil, json: "{}")))
        _ = await custody.poll()
        XCTAssertEqual(channel.sent.count, 1, "asked again only after its backoff")
        wall.now += 10_000
        _ = await custody.poll()
        XCTAssertEqual(channel.sent.count, 2)
        guard case .unlockGet(let unlockID, _)? = channel.sent.last else { return XCTFail("unlock_get again") }
        XCTAssertEqual(unlockID, first)
        _ = await custody.poll()
        XCTAssertEqual(channel.sent.count, 2)
    }

    func testPollingBacksOffWhileTheStationFailsAndOnlyForACustodian() async throws {
        let custody = subject()
        station.hintsError = RemoteRecoveryTransportError.unavailable
        var delays: [TimeInterval] = []
        for _ in 0..<6 { delays.append(await custody.poll()) }
        XCTAssertEqual(delays, [10, 20, 40, 60, 60, 60])
        station.hintsError = nil
        let delay = await custody.poll()
        XCTAssertEqual(delay, 5)
        let again = await custody.poll()
        XCTAssertEqual(again, 5)

        head = 8
        let calls = station.hintCalls
        let demoted = await subject().poll()
        XCTAssertEqual(demoted, 5)
        XCTAssertEqual(station.hintCalls, calls, "a demoted phone doesn't ask")
    }

    func testAManagersPollReadsItsMessageHintsOnce() async throws {
        let push = try KeyVectors.load("r9-vectors-push-hint")
        station.messageHintTexts = try XCTUnwrap(push["astation_message"] as? [Any]).map { try CustodyVectors.json($0) }
        let facts = try XCTUnwrap(push["astation_message_details"] as? [[String: Any]]).map {
            try XCTUnwrap($0["facts"] as? [String: String])
        }
        // dev-phone's two: one an agent sent, and one with nobody to answer.
        let shown = facts[1...2].filter { $0["from_session"] != nil && $0["text"]?.isEmpty == false }
        XCTAssertFalse(shown.isEmpty)
        let custody = subject()
        await custody.poll()
        let cards = custody.agentRequests
        XCTAssertEqual(cards.map { $0["id"] as? String }, shown.map { $0["message_id"] })
        XCTAssertEqual(cards.map { $0["why"] as? String }, shown.map { $0["text"] })
        XCTAssertEqual(cards.first?["kind"] as? String, "need")
        XCTAssertEqual(cards.first?["host"] as? String, "host-a")
        await custody.poll()
        XCTAssertEqual(custody.agentRequests.count, cards.count, "a repeat")
        XCTAssertEqual(station.messageHintCalls, 2)
        XCTAssertEqual(connects, 0)

        head = 8
        await subject().poll()
        XCTAssertEqual(station.messageHintCalls, 2, "a phone without manage doesn't ask")
    }

    func testAHintThatWontOpenIsShownOnceWithTheHostsIsolatedName() async throws {
        let custody = subject()
        crypto.openFails = true
        station.hints = [try hints()[1]]
        for _ in 0..<4 { _ = await custody.poll() }
        XCTAssertEqual(custody.notices.count, 1)
        let notice = try XCTUnwrap((custody.presentation()["custodyNotices"] as? [[String: Any]])?.first)
        XCTAssertEqual(notice["title"] as? String, "Can't Check \u{2068}Studio\u{2069} (host-a)'s Unlock")
        custody.dismissNotice(custody.notices[0].id)
        XCTAssertTrue(custody.notices.isEmpty)
        crypto.openFails = false
        _ = await custody.poll()
        try await settle { connects == 1 }
    }

    func testSigningOutClosesEverything() async throws {
        let custody = subject()
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { custody.requests.count == 1 }
        scoped = false
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: second))
        XCTAssertTrue(custody.requests.isEmpty)
        XCTAssertTrue(linkSent.isEmpty, "a prompt closed by sign-out answers nothing")
    }

    func testLeavingTheFrontDoesntBackOffThePhonesOwnChannels() async throws {
        let custody = subject()
        station.hints = [try hints()[1]]
        _ = await custody.poll()
        try await settle { channels["host-a"] != nil }
        observers["host-a"]?(.ready(welcome()))
        let closing = try XCTUnwrap(observers["host-a"])
        channels["host-a"]?.onClose = { closing(.closed(nil)) }
        custody.stopPolling()
        _ = await custody.poll()
        try await settle { connects == 2 }
    }

    /// A custodian whose write failed decides nothing more; the next use reads it again from its store, and the
    /// removals it offered stay.
    func testAFailedCustodyWriteIsReadAgainFromTheStore() async throws {
        pending = ("host-a", 1)
        let custody = subject()
        storeFails = true
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: first))
        try await settle { station.reads.count == 1 }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(custody.requests.isEmpty)
        XCTAssertEqual(custody.removals.map(\.host), ["host-a"])
        storeFails = false
        custody.linkRequest(host: "host-a", link: "link-1", try request("for-epoch-2", id: second))
        try await settle { custody.requests.count == 1 }
        XCTAssertEqual(custody.requests.first?.unlockID, second)
        XCTAssertEqual(custody.removals.map(\.host), ["host-a"])
        XCTAssertNotNil(checkpoint)
    }

    // MARK: The bridge

    /// A phone promoted to manager takes the copies handed on in its handoff (after `activateManager`) and answers
    /// a locked host's unlock from them before it has a copy of its own.
    func testAPromotedPhoneAnswersAnUnlockFromItsBridgedCopy() async throws {
        head = 13
        wall.now = 1_793_264_500_000
        let custody = subject()
        _ = await custody.poll()
        let hostBKey = CustodyVectors.hex(String(repeating: "b1", count: 32))
        bridged = ("dev-mac", [RemoteCustodyBridge(custody: try vectors.object("hostb-e1-dev-mac"), storageKey: hostBKey)])
        custody.receiveBridge()
        XCTAssertTrue(custody.notices.isEmpty)
        XCTAssertEqual(bridgesTaken, 1)
        XCTAssertNil(bridged, "the handoff's copies are taken once")

        let seed = CustodyVectors.hex(try XCTUnwrap(try vectors.key("host_b_unlock_auth")["seed"] as? String))
        let (statement, signature) = try CustodyCopyMaker.request(account: vectors.account, host: "host-b", kid: "e5f6a7b8",
            time: wall.now / 1000, unlockAuth: seed)
        custody.linkRequest(host: "host-b", link: "link-b", .init(statement: statement, signature: signature, unlockID: first,
            ask: UnlockAsk(by: .person, machine: nil)))
        try await settle { custody.requests.count == 1 }
        XCTAssertEqual(custody.requests[0].hostID, "host-b")
        try await custody.unlockHost("host-b", reason: "Unlock host-b.")
        guard case .grant(let wire)? = linkSent.first?.body else { return XCTFail("a grant from the bridged copy: \(linkSent)") }
        let checked = try unlockCheckGrant(log: vectors.log(head: 13, now: wall.now), grant: wire, request: statement,
            accountId: vectors.account, deviceId: "host-b")
        XCTAssertEqual(checked.storageKid(), "e5f6a7b8")
    }

    /// A copy taken before reads as overtaken once the phone's own newer copy replaced it: a relaunch that takes the
    /// handoff again (its copies weren't dropped) shows nothing.
    func testARelaunchAfterTheOwnCopyReplacedTheBridgeShowsNothing() async throws {
        head = 13
        wall.now = 1_793_264_500_000
        let log = try vectors.log(head: 13)
        let bridge = ("dev-mac", [RemoteCustodyBridge(custody: try vectors.object("hostb-e1-dev-mac"),
            storageKey: CustodyVectors.hex(String(repeating: "b1", count: 32)))])
        bridged = bridge
        let launched = subject()
        _ = await launched.poll()
        XCTAssertEqual(bridgesTaken, 1)

        func input(_ device: String, _ field: String) throws -> Data {
            CustodyVectors.hex(try XCTUnwrap(try vectors.key(device)[field] as? String))
        }
        station.copies["host-b"] = try CustodyCopyMaker.copy(account: vectors.account, genesis: vectors.genesis,
            host: "host-b", hostSecret: input("host-b", "host_secret"), unlockAuthPub: input("host_b_unlock_auth", "pub"),
            custodian: "dev-phone", encKid: XCTUnwrap(try vectors.key("dev-phone")["enc_kid"] as? String),
            sealTo: input("dev-phone", "enc_pub"), epoch: 2, kid: "f6a7b8c9", storageKey: Data(repeating: 0xb2, count: 32),
            createdAt: 1_793_264_400_000, head: log.head())
        let (statement, signature) = try CustodyCopyMaker.request(account: vectors.account, host: "host-b", kid: "f6a7b8c9",
            time: wall.now / 1000, unlockAuth: input("host_b_unlock_auth", "seed"))
        launched.linkRequest(host: "host-b", link: "link-b", .init(statement: statement, signature: signature, unlockID: first,
            ask: UnlockAsk(by: .person, machine: nil)))
        try await settle { launched.requests.count == 1 }
        XCTAssertEqual(station.reads.map(\.host), ["host-b"], "its own copy replaced the bridge")

        bridged = bridge
        let relaunched = subject()
        _ = await relaunched.poll()
        XCTAssertEqual(bridgesTaken, 2)
        XCTAssertTrue(relaunched.notices.isEmpty, "\(relaunched.notices)")
    }

    func testABridgedCopyThatDoesntCheckIsShownOnce() async throws {
        head = 13
        wall.now = 1_793_264_500_000
        bridged = ("dev-mac", [RemoteCustodyBridge(custody: try vectors.object("hostb-e1-dev-mac"),
            storageKey: Data(repeating: 0, count: 32))])
        let custody = subject()
        _ = await custody.poll()
        XCTAssertEqual(custody.notices.count, 1)
        XCTAssertEqual(bridgesTaken, 1)
        XCTAssertTrue(custody.notices.first?.title.contains("Handed-On Key Copy Was Refused") == true)
        XCTAssertTrue(custody.notices.first?.text.contains("key_check_mismatch") == true)
        custody.dismissNotice(custody.notices[0].id)
        custody.receiveBridge()
        XCTAssertTrue(custody.notices.isEmpty, "a refusal is shown once")
    }

    // MARK: The link's messages

    func testLinkMessagesReadAndWriteTheirUnlockID() throws {
        XCTAssertNil(RemoteCustodyLink.request(Data(#"{"request":"AA==","signature":"AA=="}"#.utf8)), "no unlock_id: dropped")
        let unreadable = try XCTUnwrap(RemoteCustodyLink.request(Data(#"{"request":"%%","signature":"AA==","unlock_id":"u"}"#.utf8)))
        XCTAssertEqual(unreadable.statement, Data())
        XCTAssertEqual(unreadable.unlockID, "u")
        let denied = UnlockDenied(code: .storageKidNotCurrent, reason: "another kid", revoked: true,
            held: UnlockHeldKid(storageKid: "4e5f6a7b", epoch: 1))
        let frame = try XCTUnwrap(JSONSerialization.jsonObject(with: RemoteCustodyLink.answer(.denied(denied: denied), unlockID: first))
            as? [String: Any])
        XCTAssertEqual(frame["type"] as? String, "unlockDenied")
        let data = try XCTUnwrap(frame["data"] as? [String: Any])
        XCTAssertEqual(data["code"] as? String, "storage_kid_not_current")
        XCTAssertEqual(data["revoked"] as? Bool, true)
        XCTAssertEqual(data["held"] as? [String: AnyHashable], ["storage_kid": "4e5f6a7b", "epoch": 1])
        XCTAssertEqual(data["unlock_id"] as? String, first)
    }

    /// A journal a build with v1 escrow wrote still holds `storage`: it loads without a write, and the next change
    /// leaves the field out.
    func testAJournalWithTheRetiredStorageFieldLoadsAndItsNextChangeLeavesItOut() throws {
        let held: [String: Any] = ["current": ["kid": "0a1b2c3d", "key": Data(repeating: 7, count: 32)]]
        let pin: [String: Any] = ["generation": 1, "deviceKey": Data(repeating: 1, count: 32),
            "signingKey": Data(repeating: 2, count: 32), "unlockKey": Data(repeating: 3, count: 32),
            "channelKey": Data(repeating: 4, count: 32)]
        let session: [String: Any] = ["host": "host-a", "id": "session-a", "token": "token-a", "lastUsed": 1_000]
        let backend = UnwritableCheckpoint()
        backend.data = try PropertyListSerialization.data(fromPropertyList: ["epoch": 3, "sessions": ["host-a": session],
            "pins": ["host-a": pin], "storage": ["binding": held]], format: .binary, options: 0)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        // The real store: a write that fails leaves it uncertain, and every later read throws.
        let store = try RemoteRecoveryStore(name: "host-authority", directory: directory, backend: backend)
        let authority = RemotePhoneHostAuthority(identity: identity, account: vectors.account, genesis: vectors.genesis,
            append: { _, _ in throw RemoteChannelError.staleLink }, now: { HostClock(wallMs: 2_000, monoMs: 0, bootId: "test") },
            read: store.read, write: store.write, localMembership: { throw RemoteChannelError.staleLink },
            refresh: { _ in throw RemoteChannelError.staleLink })
        for _ in 0..<2 {
            XCTAssertTrue(try authority.hasPin(host: "host-a"))
            XCTAssertEqual(try authority.liveSessions().map(\.id), ["session-a"])
        }
        XCTAssertEqual(backend.writes, 0, "loading writes nothing")

        backend.failing = false
        _ = try authority.grant(host: "host-b")
        XCTAssertEqual(backend.writes, 1)
        let stored = try XCTUnwrap(PropertyListSerialization.propertyList(from: XCTUnwrap(backend.data), format: nil)
            as? [String: Any])
        XCTAssertNil(stored["storage"])
        XCTAssertEqual(stored["epoch"] as? Int, 3)
        XCTAssertEqual((stored["pins"] as? [String: Any])?.keys.sorted(), ["host-a"])
        XCTAssertEqual(try authority.liveSessions().map(\.host), ["host-a", "host-b"])
        XCTAssertTrue(try authority.hasPin(host: "host-a"))
    }
}
