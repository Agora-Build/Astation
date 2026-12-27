import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The enrollment's and restore's private checkpoints, in their synthesized Codable shapes: an active replacement
/// whose restore published the account key, or a device that joined.
private enum PhoneCheckpoint: Encodable {
    case enrolled(Data)
    case replacement(Replacement)
    struct Replacement: Encodable {
        let kitText: String
        let member: String
        let operation: Data?
        let membership: String?
        let active: Bool
    }
}

private struct EnrolledCheckpoint: Encodable {
    struct Key: Encodable { let kid: String; let k: String }
    var version = 1
    let issuer: String, owner: String, station: String, account: String, genesis: String, device: String
    let auth: String, encryption: String, membership: String
    let keys: [Key]
}

private struct RestoreCheckpoint: Encodable {
    struct StoredKey: Encodable { let kid: String; let bytes: Data }
    var version = 1
    let accountID: String
    let genesisHash: String
    let kitTag: Data
    let keys: [StoredKey]
    let entries: [String]
    let prepared: String?
    let published: Bool
    let stopped: String?
    let membership: String?
}

private struct MemoryBackend: RecoveryCheckpointBackend {
    let path: URL
    func read() throws -> Data? { try? Data(contentsOf: path) }
    func write(_ data: Data, creating: Bool) throws { try data.write(to: path, options: .atomic) }
}

/// The Station this restored phone reads: its list, backup and handoff. Activation reads no account states.
private final class RestoredStation: @unchecked Sendable {
    var page = Data()
    var envelope = ""
    var handoff: String?
    var handoffStatus: Int?
    var backupFailing = false
    /// Every request for the list or a handoff, in order.
    var asked: [String] = []
    /// The handoffs this phone sealed, by target.
    var sent: [String: String] = [:]

    func answer(_ request: URLRequest) throws -> (Int, Data) {
        let parts = request.url!.pathComponents
        let last = parts.last!, kind = parts.dropLast().last!
        if last == "entries" || kind == "manager-handoffs" { asked.append((request.httpMethod ?? "GET") + " " + last) }
        switch (request.httpMethod ?? "GET", kind, last) {
        case (_, _, "entries"): return (200, page)
        // The device check's round hears nothing.
        case ("POST", _, "verifier-reports"): return (503, Data())
        case ("GET", "backups", _): return backupFailing ? (500, Data()) : (200, Data(envelope.utf8))
        case ("GET", "manager-handoffs", let target):
            if let handoffStatus { return (handoffStatus, Data()) }
            guard let handoff = sent[target] ?? handoff else {
                return (404, Data(#"{"error":{"code":"manager_handoff_not_found"}}"#.utf8))
            }
            return (200, Data(handoff.utf8))
        case ("PUT", "manager-handoffs", let target):
            let body = try JSONSerialization.data(withJSONObject: RemoteRecoveryHTTPTests.requestBody(request))
            sent[target] = String(decoding: body, as: UTF8.self)
            return (200, body)
        default:
            XCTFail("Unexpected \(request.httpMethod ?? "") \(request.url!.path)")
            return (500, Data())
        }
    }
}

@MainActor
private final class RestoredPhoneFixture {
    let device = DeviceIdentityFixture()
    let identity: RemoteAppleDeviceIdentity
    let list: HandoffFixture
    let station = RestoredStation()
    let origin = "https://station-dev.agora.build"
    let stores: URL
    let host: String
    let http: RemoteRecoveryHTTP
    var checkpoint: Data?
    var key: AccountKey { list.accountKey }
    var phoneID: String { identity.publicIdentity.deviceID }

    init() throws {
        identity = try device.load(account: "account-a")
        list = try HandoffFixture(member: identity.publicIdentity)
        station.envelope = try list.backUp(list.accountKey)
        let log = list.log, key = list.accountKey
        station.page = try JSONSerialization.data(withJSONObject: ["head": ["seq": log.head().seq, "hash": log.head().hash],
            "more": false, "entries": []])
        stores = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stores, withIntermediateDirectories: true)
        let directory = stores
        RemoteRecoveryStore.testStorage = (directory, { name in
            MemoryBackend(path: directory.appendingPathComponent(
                SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() + ".bin"))
        })
        let restore = RestoreCheckpoint(accountID: list.kit.accountID, genesisHash: list.kit.genesisHash,
            kitTag: list.kit.handle.kitTag(), keys: [.init(kid: key.kid, bytes: key.k)], entries: [], prepared: nil,
            published: true, stopped: nil, membership: nil)
        checkpoint = try PropertyListEncoder().encode(PhoneCheckpoint.replacement(.init(kitText: list.kit.text(),
            member: identity.publicIdentity.deviceID, operation: PropertyListEncoder().encode(restore), membership: log.storedJson(), active: true)))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        http = try RemoteRecoveryHTTP(relayURL: origin, configuration: config, accessToken: { "test-account-token" })
        host = try XCTUnwrap(URL(string: origin)?.host)
        let station = station
        RecoveryHTTPStub.install(host: host) { try station.answer($0) }
    }

    func close() {
        RecoveryHTTPStub.remove(host: host)
        RemoteRecoveryStore.testStorage = nil
        try? FileManager.default.removeItem(at: stores)
    }

    /// manager-a takes this phone's manager role away, on the list the phone holds and the Station serves.
    func demote() throws {
        try list.append(["action": "set_roles", "device_id": phoneID, "roles": ["control", "view"]])
        try publish()
    }

    /// The list as it is now, on the Station and in the phone's checkpoint.
    func publish() throws {
        let log = list.log
        station.page = try JSONSerialization.data(withJSONObject: ["head": ["seq": log.head().seq, "hash": log.head().hash],
            "more": false, "entries": []])
        let restore = RestoreCheckpoint(accountID: list.kit.accountID, genesisHash: list.kit.genesisHash,
            kitTag: list.kit.handle.kitTag(), keys: [.init(kid: key.kid, bytes: key.k)], entries: [], prepared: nil,
            published: true, stopped: nil, membership: nil)
        checkpoint = try PropertyListEncoder().encode(PhoneCheckpoint.replacement(.init(kitText: list.kit.text(),
            member: phoneID, operation: PropertyListEncoder().encode(restore), membership: log.storedJson(), active: true)))
    }

    /// Waits until the phone hands no more keys to manager-a in the background.
    func settle() async throws {
        var sent: [String: String]?
        while sent != station.sent {
            sent = station.sent
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    /// The phone joined through another device's invitation instead, and was made a manager since.
    func join() throws {
        let device = identity.publicIdentity
        checkpoint = try PropertyListEncoder().encode(PhoneCheckpoint.enrolled(PropertyListEncoder().encode(EnrolledCheckpoint(
            issuer: "https://auth.dev.agora.build", owner: "account-a", station: origin, account: "account-a",
            genesis: list.kit.genesisHash, device: device.deviceID, auth: RemoteEnrollmentCoding.text(device.authKey.raw),
            encryption: RemoteEnrollmentCoding.text(device.encryptionKey.raw), membership: list.log.storedJson(),
            keys: [.init(kid: key.kid, k: RemoteEnrollmentCoding.text(key.k))]))))
    }

    func phone() -> RemotePhoneEnrollment {
        RemotePhoneEnrollment(issuer: "https://auth.dev.agora.build", owner: "account-a", station: origin, transport: http,
            identity: identity, read: { [unowned self] in checkpoint }, write: { [unowned self] in checkpoint = $0 },
            now: { [unowned self] in list.now })
    }
}

final class RemotePhoneRestoredActivationTests: XCTestCase {
    /// The Kit opens the current keys, which alone make the restored phone ready; a handoff that verifies is still
    /// taken, after its signer is confirmed.
    @MainActor
    func testARestoredPhoneIsReadyFromItsKitAndTakesAVerifiedHandoff() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID).json()
        let phone = f.phone()
        XCTAssertTrue(try phone.isRestoredManager())
        var confirmed: [String] = []
        let activation = try await phone.activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertEqual(confirmed, ["manager-a"])
        XCTAssertEqual(try phone.managerActivation(in: f.list.log), .ready)
        XCTAssertTrue(try phone.canPairHost())
    }

    @MainActor
    func testARestoredPhoneIsReadyFromItsKitWhenTheHandoffCannotBeRead() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.handoffStatus = 500
        var confirmed: [String] = []
        let activation = try await f.phone().activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertTrue(confirmed.isEmpty, "no handoff was opened")
    }

    /// The credential keys a handoff carries stay with it for the phone's credential custodian, also once its
    /// custody copies are taken and across a relaunch.
    @MainActor
    func testTheCredentialKeysInTheSavedHandoffAreReadForTheCustodian() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let credentials = RemoteCredentialKeySet.sample(repos: 2)
        let storageKey = Data(repeating: 0xb1, count: 32)
        let bridge = RemoteCustodyBridge(custody: try CustodyCopyMaker.copy(account: "account-a", genesis: f.list.log.genesisHash(),
            host: "host-1", hostSecret: Curve25519.Signing.PrivateKey().rawRepresentation,
            unlockAuthPub: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation, custodian: "manager-a",
            encKid: "0123456789abcdef", sealTo: f.list.managerEnc.publicKey.rawRepresentation, kid: "0a1b2c3d",
            storageKey: storageKey, createdAt: f.list.now.wallMs, head: f.list.log.head()), storageKey: storageKey)
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID, custody: [bridge], credentials: credentials).json()
        let phone = f.phone()
        XCTAssertEqual(try phone.handedCredentialKeys(in: f.list.log), [], "no handoff is saved yet")
        let activation = try await phone.activateManager(current: { true }) { _ in true }
        XCTAssertEqual(activation, .ready)
        XCTAssertEqual(try phone.handedCredentialKeys(in: f.list.log), [credentials])

        XCTAssertEqual(try phone.custodyBridge(in: f.list.log)?.bridges, [bridge])
        try phone.custodyBridgeTaken(in: f.list.log)
        XCTAssertNil(try phone.custodyBridge(in: f.list.log))
        XCTAssertEqual(try phone.handedCredentialKeys(in: f.list.log), [credentials])
        XCTAssertEqual(try f.phone().handedCredentialKeys(in: f.list.log), [credentials])

        // A newer handoff with none takes its place.
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID).json()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        XCTAssertEqual(try phone.handedCredentialKeys(in: f.list.log), [])
    }

    /// The app's credential keys go into every handoff this phone seals, and a changed set seals it again.
    @MainActor
    func testThePhoneSealsItsCredentialKeysIntoTheHandoffsItSends() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let managerA = RemoteDevicePublicIdentity(deviceID: "manager-a", authKey: try f.list.manager.publicKey(keyId: "key-a"),
            encryptionKey: PublicKeyData(alg: .x25519, raw: f.list.managerEnc.publicKey.rawRepresentation))
        func received() throws -> RemoteCredentialKeySet? {
            let handoff = try RemoteManagerHandoff(json: XCTUnwrap(f.station.sent["manager-a"]))
            return try f.list.open(handoff, identity: managerA, key: f.list.managerEnc).credentials
        }

        // An app with no credential keys seals none.
        var sent = try await phone.sendMissingManagerHandoffs(current: { true })
        XCTAssertEqual(sent, ["manager-a"])
        XCTAssertNil(try received())

        var held = RemoteCredentialKeySet.sample()
        phone.credentialKeys = { _ in (held, false) }
        sent = try await phone.sendMissingManagerHandoffs(current: { true })
        XCTAssertEqual(sent, ["manager-a"])
        XCTAssertEqual(try received(), held)
        sent = try await phone.sendMissingManagerHandoffs(current: { true })
        XCTAssertEqual(sent, [], "the same keys aren't sealed again")

        held = .sample(repos: 1)
        sent = try await phone.sendMissingManagerHandoffs(current: { true })
        XCTAssertEqual(sent, ["manager-a"])
        XCTAssertEqual(try received(), held)
    }

    /// Reading the list gives the other managers the keys with no page opened: once at each head, and again at the
    /// next read after one that failed.
    @MainActor
    func testReadingTheListHandsTheKeysOnOncePerHead() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        func read() async throws -> [String] {
            f.station.asked = []
            _ = try await phone.beginVerifierCheck(current: { true })
            await phone.keysRound?.value
            phone.deviceRound?.cancel()
            await phone.deviceRound?.value
            // The list as the check reads it.
            XCTAssertEqual(f.station.asked.first, "GET entries")
            return Array(f.station.asked.dropFirst())
        }
        f.station.handoffStatus = 500
        var asked = try await read()
        XCTAssertEqual(asked, ["GET entries", "GET manager-a"])
        XCTAssertEqual(f.station.sent, [:])

        f.station.handoffStatus = nil
        asked = try await read()
        XCTAssertEqual(asked, ["GET entries", "GET manager-a", "PUT manager-a"])
        asked = try await read()
        XCTAssertEqual(asked, [], "nothing at the same head")

        // A new head asks once more, and sends nothing when no one lacks the keys.
        _ = try f.list.addManager("tablet")
        try f.list.append(["action": "remove", "device_id": "tablet"])
        try f.publish()
        asked = try await read()
        XCTAssertEqual(asked, ["GET entries", "GET manager-a"])
        asked = try await read()
        XCTAssertEqual(asked, [])
    }

    // MARK: The phone's credentials client

    /// A named value as the Credentials page adds it.
    private func added(_ name: String) -> [String: Any] {
        ["op": "add", "value": "test-value", "item": ["id": "", "kind": "credential", "name": name, "description": "",
            "detail": "", "scope": ["scope": "global"], "service": NSNull(), "isDefault": false] as [String: Any]]
    }

    private func names(_ read: [String: Any]) -> [String] {
        (read["items"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
    }

    /// manager-a's own client on the same Station.
    @MainActor
    private func managerA(_ f: RestoredPhoneFixture, _ station: CredMemoryStation) -> RemoteCredentialCustodian {
        let log = f.list.log, now = f.list.now
        return RemoteCredentialCustodian(account: "account-a", genesis: log.genesisHash(), signer: "manager-a", keyID: "key-a",
            station: station, storage: CredMemoryStorage(), membership: { log },
            signing: CredTestSigner(secret: f.list.manager.key.rawRepresentation, keyID: "key-a"), clock: { now })
    }

    /// Its changes are signed with its device-list key after one check that shows the change, its keys are kept
    /// in the phone's protected store, and a change of them goes into the handoff the other manager reads.
    @MainActor
    func testAManagerPhoneKeepsCredentialsAndHandsItsKeysOn() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let check = CredOwnerCheck()
        phone.useCredentials(current: { true }, confirm: { check.ask($0) })
        let station = CredMemoryStation(log: f.list.log)
        let custodian = try phone.credentials(station: station)
        XCTAssertTrue(try phone.credentials() === custodian, "one client for the list")

        let empty = try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.items("credential", in: $0) }
        XCTAssertEqual(names(empty), [])
        XCTAssertEqual(check.shown, [], "reading asks nothing")

        let signed = [f.device.crypto.signatures, f.device.crypto.noninteractiveSignatures]
        try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.save(self.added("TEST_TOKEN"), in: $0) }
        XCTAssertEqual(check.shown, ["Save TEST_TOKEN in Global. Update the list of names."])
        XCTAssertGreaterThan(f.device.crypto.signatures, signed[0], "signed with the device-list key")
        let directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual([directory.signer, String(directory.counter)], [f.phoneID, "1"])
        let read = try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.items("credential", in: $0) }
        XCTAssertEqual(names(read), ["TEST_TOKEN"])

        // The keystore is this account's, list's and device's item in the phone's store.
        let genesis = f.list.log.genesisHash()
        XCTAssertNotNil(try RemotePhoneCredentialKeychain(account: "account-a", genesis: genesis, device: f.phoneID).read())
        XCTAssertNil(try RemotePhoneCredentialKeychain(account: "account-a", genesis: genesis, device: "another-phone").read())

        // The new keys started the handoff round.
        let held = await custodian.handing()
        let keys = try XCTUnwrap(held?.keys)
        XCTAssertEqual(held?.own, true)
        let managerA = RemoteDevicePublicIdentity(deviceID: "manager-a", authKey: try f.list.manager.publicKey(keyId: "key-a"),
            encryptionKey: PublicKeyData(alg: .x25519, raw: f.list.managerEnc.publicKey.rawRepresentation))
        func received() throws -> RemoteCredentialKeySet? {
            guard let sent = f.station.sent["manager-a"] else { return nil }
            return try f.list.open(RemoteManagerHandoff(json: sent), identity: managerA, key: f.list.managerEnc).credentials
        }
        for _ in 0..<500 where try received() != keys { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertEqual(try received(), keys)

        // A declined check signs and saves nothing.
        check.allow = false
        do {
            try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.save(self.added("OTHER_TOKEN"), in: $0) }
            XCTFail("The owner declined")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(check.shown.count, 2)
        XCTAssertEqual(station.directoryStatement?.counter, 1)
    }

    /// Without the app's device check there is no client, and a phone that isn't a manager gets none.
    @MainActor
    func testOnlyAManagerPhoneGetsACredentialsClient() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        let station = CredMemoryStation(log: f.list.log)
        XCTAssertThrowsError(try phone.credentials(station: station))
        phone.useCredentials(current: { true }, confirm: { _ in true })
        XCTAssertNoThrow(try phone.credentials(station: station))

        try f.demote()
        let viewer = f.phone()
        viewer.useCredentials(current: { true }, confirm: { _ in true })
        XCTAssertThrowsError(try viewer.credentials(station: station)) {
            XCTAssertEqual($0 as? RemoteDeviceEnrollmentError, .notManager)
        }
        let handed = try await viewer.credentialKeys?(f.list.log)
        XCTAssertNil(handed?.keys, "and hands no keys")
    }

    // MARK: A paired host's certificate

    /// A phone with its credentials client on `station`, and a host about to pair with it.
    @MainActor
    private func pairingPhone(_ f: RestoredPhoneFixture, _ station: CredMemoryStation) throws
        -> (phone: RemotePhoneEnrollment, host: PhoneHostPairing) {
        let phone = f.phone()
        phone.useCredentials(current: { true }, confirm: { _ in true })
        _ = try phone.credentials(station: station)
        return (phone, try PhoneHostPairing(identity: f.identity, list: f.list))
    }

    /// The host's certificate goes to the Station as the pairing ends, and stays in the phone's protected store.
    @MainActor
    func testAHostPairedFromThePhoneGetsItsCertificateToTheStation() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let station = CredMemoryStation(log: f.list.log), genesis = f.list.log.genesisHash()
        let (phone, host) = try pairingPhone(f, station)
        var paired: (certificate: RemoteCredentialCertificate, confirmed: HostClock)?
        _ = try await host.pair { _, certificate, confirmed in paired = (certificate, confirmed) }
        try f.publish()
        _ = try await phone.currentMembership(current: { true })
        let (built, confirmed) = try XCTUnwrap(paired)
        await phone.hostVerified("host-a", built, confirmed: confirmed, account: "account-a", genesis: genesis).value

        let certificate = try XCTUnwrap(station.certificates["host-a"])
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: f.list.log, hostID: "host-a", certificate: certificate, now: f.list.now),
            .bound(devicePub: host.reveal.devicePublicKey))
        // Kept in this account's, list's and device's item.
        XCTAssertEqual(try RemotePhoneHostCertificates(account: "account-a", genesis: genesis, device: f.phoneID).kept(),
            ["host-a": certificate])
        XCTAssertEqual(try RemotePhoneHostCertificates(account: "account-a", genesis: genesis, device: "another-phone").kept(), [:])
    }

    /// A Station that can't be reached doesn't undo the pairing: the certificate is kept, and offered when the
    /// Credentials page reads, also after a relaunch. A Station that holds it is sent nothing more.
    @MainActor
    func testACertificateTheStationDidNotTakeIsOfferedWhenThePageReads() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let station = CredMemoryStation(log: f.list.log), genesis = f.list.log.genesisHash()
        let (phone, host) = try pairingPhone(f, station)
        station.refusesUploads = true
        var upload: Task<Void, Never>?
        var built: RemoteCredentialCertificate?
        let paired = try await host.pair {
            built = $1
            upload = phone.hostVerified($0, $1, confirmed: $2, account: "account-a", genesis: genesis)
        }
        await upload?.value
        XCTAssertFalse(paired.sent.isEmpty, "the host is paired and sent its deviceVerified")
        XCTAssertEqual(station.certificates, [:])
        let certificate = try XCTUnwrap(built)
        XCTAssertEqual(try RemotePhoneHostCertificates(account: "account-a", genesis: genesis, device: f.phoneID).kept(),
            ["host-a": certificate])

        try f.publish()
        station.refusesUploads = false
        let relaunched = f.phone()
        relaunched.useCredentials(current: { true }, confirm: { _ in true })
        let custodian = try relaunched.credentials(station: station)
        await relaunched.offerHostCertificates()
        XCTAssertEqual(station.certificates, ["host-a": certificate])
        let hosts = try await custodian.overview().hosts
        XCTAssertEqual(hosts.map(\.id), ["host-a"])
        XCTAssertEqual(hosts.first?.state, .bound(devicePub: host.reveal.devicePublicKey))

        let uploads = station.journal.count
        await relaunched.offerHostCertificates()
        XCTAssertEqual(station.journal.count, uploads)
    }

    /// A phone that set up the account keeps no handoff: it opens the credential keys of the one the Station holds
    /// for it, and one it can't use leaves it waiting.
    @MainActor
    func testAPhoneThatKeepsNoHandoffOpensTheCredentialKeysOfTheStations() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let keys = RemoteCredentialKeySet.sample()
        func handed(_ handoff: RemoteManagerHandoff?) async throws -> [RemoteCredentialKeySet] {
            try await RemotePhoneEnrollment.stationCredentialKeys(in: f.list.log, identity: f.identity.publicIdentity,
                read: { handoff }, decrypt: { try f.identity.open(enc: $0, ciphertext: $1, info: $2, aad: $3) })
        }
        let mine = try await handed(f.list.seal(keys: [f.key], target: f.phoneID, credentials: keys))
        XCTAssertEqual(mine, [keys])
        let none = try await handed(nil)
        XCTAssertEqual(none, [])
        let without = try await handed(f.list.seal(keys: [f.key], target: f.phoneID))
        XCTAssertEqual(without, [], "a handoff with no credential keys")
        let sealed = try f.list.seal(keys: [f.key], target: f.phoneID, credentials: keys)
        try f.demote()
        let unusable = try await handed(sealed)
        XCTAssertEqual(unusable, [], "one that doesn't verify on the list as it is now")
    }

    /// Another manager wrote the credentials: the phone waits for its keys, reads the newer handoff that carries
    /// them when the page asks again, and then reads and writes.
    @MainActor
    func testAPhoneWaitingForCredentialKeysReadsItsNewerHandoffFirst() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID).json()
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let check = CredOwnerCheck()
        phone.useCredentials(current: { true }, confirm: { check.ask($0) })
        let station = CredMemoryStation(log: f.list.log)
        _ = try phone.credentials(station: station)

        // manager-a writes first, with keys this phone doesn't hold.
        let first = managerA(f, station)
        try await first.save("TEST_TOKEN", "test-value")

        do {
            try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.save(self.added("OTHER_TOKEN"), in: $0) }
            XCTFail("The phone holds no keys yet")
        } catch {
            guard case .waitingForKeys? = error as? RemoteCredentialError else { return XCTFail("\(error)") }
            XCTAssertEqual(RemotePhoneCredentialPage.failure(error).message,
                "This device is waiting for the credential keys from another manager of this account. Nothing was changed.")
        }
        XCTAssertEqual(check.shown, [], "nothing was asked or signed")

        // manager-a's next handoff carries its keys; the phone reads it before it answers "waiting" again.
        let handing = await first.handing()
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID, credentials: XCTUnwrap(handing?.keys)).json()
        try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.save(self.added("OTHER_TOKEN"), in: $0) }
        XCTAssertEqual(check.shown.count, 1)
        let directory = try XCTUnwrap(station.directoryStatement)
        XCTAssertEqual([directory.signer, String(directory.counter)], [f.phoneID, "2"])
        let read = try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.items("credential", in: $0) }
        XCTAssertEqual(names(read).sorted(), ["OTHER_TOKEN", "TEST_TOKEN"])
    }

    /// A phone its Recovery Kit restored keeps no handoff until it takes one: like the phone that set up the account,
    /// it opens the credential keys of the one the Station holds for it.
    @MainActor
    func testARestoredPhoneThatTookNoHandoffOpensTheCredentialKeysOfTheStations() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        phone.useCredentials(current: { true }, confirm: { _ in true })
        let station = CredMemoryStation(log: f.list.log)
        _ = try phone.credentials(station: station)
        let first = managerA(f, station)
        try await first.save("TEST_TOKEN", "test-value")
        let handing = await first.handing()
        let keys = try XCTUnwrap(handing?.keys)
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID, credentials: keys).json()

        try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.save(self.added("OTHER_TOKEN"), in: $0) }
        XCTAssertEqual(station.directoryStatement?.signer, f.phoneID)
        XCTAssertEqual(try phone.handedCredentialKeys(in: f.list.log), [], "the handoff itself isn't taken")
        let read = try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.items("credential", in: $0) }
        XCTAssertEqual(names(read).sorted(), ["OTHER_TOKEN", "TEST_TOKEN"])

        // Once it took one of its own, only that one's keys count.
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID).json()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID, credentials: keys).json()
        let handed = try await phone.credentialKeysHanded(in: f.list.log)
        XCTAssertEqual(handed, [])
        try await f.settle()
    }

    /// A phone another device made a manager has its credential keys from the handoff it accepted there.
    @MainActor
    func testAPhoneMadeAManagerTakesTheCredentialKeysOfTheHandoffItAccepted() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        try f.join()
        let phone = f.phone(), station = CredMemoryStation(log: f.list.log), first = managerA(f, station)
        XCTAssertFalse(try phone.isRestoredManager())
        try await first.save("TEST_TOKEN", "test-value")
        let handing = await first.handing()
        let keys = try XCTUnwrap(handing?.keys)
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID, credentials: keys).json()
        let activation = try await phone.activateManager(current: { true }) { _ in true }
        XCTAssertEqual(activation, .ready)

        phone.useCredentials(current: { true }, confirm: { _ in true })
        _ = try phone.credentials(station: station)
        try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.save(self.added("OTHER_TOKEN"), in: $0) }
        XCTAssertEqual(station.directoryStatement?.signer, f.phoneID)
        try await f.settle()
    }

    /// The page never takes a joined phone's first handoff by itself: its signer is the owner's to confirm.
    @MainActor
    func testThePageDoesNotAcceptAFirstHandoffForItsCredentialKeys() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        try f.join()
        let phone = f.phone()
        phone.useCredentials(current: { true }, confirm: { _ in true })
        let station = CredMemoryStation(log: f.list.log)
        _ = try phone.credentials(station: station)
        let first = managerA(f, station)
        try await first.save("TEST_TOKEN", "test-value")
        let handing = await first.handing()
        f.station.handoff = try f.list.seal(keys: [f.key], target: f.phoneID, credentials: XCTUnwrap(handing?.keys)).json()

        do {
            try await phone.withCredentials(current: { true }) { try await RemotePhoneCredentialPage.save(self.added("OTHER_TOKEN"), in: $0) }
            XCTFail("No handoff was accepted")
        } catch {
            guard case .waitingForKeys? = error as? RemoteCredentialError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try phone.handedCredentialKeys(in: f.list.log), [])
        XCTAssertEqual(station.directoryStatement?.signer, "manager-a")
    }

    /// A handoff that parses but carries another handoff's signature: it reads, then fails verification.
    @MainActor
    private func unverified(_ f: RestoredPhoneFixture) throws -> String {
        let wire = { try JSONSerialization.jsonObject(with: Data(f.list.seal(keys: [f.key],
            target: f.phoneID).json().utf8)) as? [String: Any] }
        var handoff = try XCTUnwrap(wire())
        handoff["sig"] = try XCTUnwrap(wire())["sig"]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: handoff), as: UTF8.self)
        XCTAssertNoThrow(try RemoteManagerHandoff(json: text))
        return text
    }

    /// The handoff doesn't verify, but the Kit's keys make the restored phone ready, so that failure is dropped and no
    /// signer is asked about.
    @MainActor
    func testARestoredPhoneIsReadyFromItsKitWhenTheHandoffDoesNotVerify() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.handoff = try unverified(f)
        var confirmed: [String] = []
        let activation = try await f.phone().activateManager(current: { true }) { confirmed.append($0); return true }
        XCTAssertEqual(activation, .ready)
        XCTAssertTrue(confirmed.isEmpty, "an unverified handoff's signer is never shown")
    }

    /// With nothing ready, the handoff's verification failure is the one shown, ahead of the Kit's.
    @MainActor
    func testWithNothingReadyAHandoffThatDoesNotVerifyIsShown() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.backupFailing = true
        f.station.handoff = try unverified(f)
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            XCTAssertEqual(error as? RemoteDeviceEnrollmentError, .invalidProof)
        }
    }

    /// When nothing is ready, the handoff's read failure is the one shown, ahead of the Kit's.
    @MainActor
    func testWithNothingReadyTheHandoffsReadFailureIsShownFirst() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.backupFailing = true
        // Unlike the backup's unavailable Station, the handoff's read is refused.
        f.station.handoffStatus = 401
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            guard case .authenticationRequired? = error as? RemoteRecoveryTransportError else { return XCTFail("\(error)") }
        }
    }

    /// With no handoff and no readable backup, nothing makes the phone ready, so it says the Station couldn't be read
    /// rather than waiting for a handoff.
    @MainActor
    func testARestoredPhoneWithNothingReadySaysTheBackupCouldNotBeRead() async throws {
        let f = try RestoredPhoneFixture()
        defer { f.close() }
        f.station.backupFailing = true
        do {
            _ = try await f.phone().activateManager(current: { true }) { _ in true }
            XCTFail("Nothing made the phone ready")
        } catch {
            guard case .unavailable? = error as? RemoteRecoveryTransportError else { return XCTFail("\(error)") }
        }
    }
}
