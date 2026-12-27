import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The enrollment's and restore's private checkpoints, in their synthesized Codable shapes: an active replacement
/// whose restore published the account key.
private enum PhoneCheckpoint: Encodable {
    case replacement(Replacement)
    struct Replacement: Encodable {
        let kitText: String
        let member: String
        let operation: Data?
        let membership: String?
        let active: Bool
    }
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

private struct FileBackend: RecoveryCheckpointBackend {
    let path: URL
    func read() throws -> Data? { try? Data(contentsOf: path) }
    func write(_ data: Data, creating: Bool) throws { try data.write(to: path, options: .atomic) }
}

func bodyData(_ request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open(); defer { stream.close() }
    var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        data.append(contentsOf: buffer.prefix(count))
    }
    return data
}

/// A Station that keeps the signed list and its backups, accepting appends at its head.
final class ListStation: @unchecked Sendable {
    var entries: [String] = []
    var envelopes: [UInt64: String] = [:]
    var uploadFails = false
    /// The next append is stored, but its answer is lost.
    var loseAppendReply = false
    /// Runs once, before the next append is judged: another manager's entry landing first.
    var beforeAppend: (() throws -> Void)?
    var appended: [String] = []
    /// The targets handed the account keys, in order.
    var handoffs: [String] = []
    let account: String, genesis: String, now: HostClock

    init(account: String, genesis: String, now: HostClock) { self.account = account; self.genesis = genesis; self.now = now }

    func log() throws -> MembershipLog {
        try MembershipLog.verify(accountId: account, genesisHash: genesis, entries: entries, now: now)
    }

    private func page(after: Int) throws -> Data {
        let head = try log().head()
        let rest = try entries.dropFirst(after).map { try JSONSerialization.jsonObject(with: Data($0.utf8)) }
        return try JSONSerialization.data(withJSONObject: ["head": ["seq": head.seq, "hash": head.hash], "more": false,
            "entries": rest])
    }

    func answer(_ request: URLRequest) throws -> (Int, Data) {
        let url = request.url!, parts = url.pathComponents
        let last = parts.last!, kind = parts.dropLast().last!
        switch (request.httpMethod ?? "GET", kind, last) {
        case ("GET", _, "entries"):
            let after = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "after" }?.value
            return (200, try page(after: Int(after ?? "0") ?? 0))
        case ("POST", _, "entries"):
            if let hook = beforeAppend { beforeAppend = nil; try hook() }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bodyData(request)) as? [String: Any])
            let expected = try XCTUnwrap(body["expected"] as? [String: Any])
            let head = try log().head()
            let seq = (expected["seq"] as? NSNumber)?.uint64Value ?? 0
            guard seq == head.seq, expected["hash"] as? String == head.hash else { return (409, try page(after: Int(seq))) }
            let entry = try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: body["entry"]!), as: UTF8.self))
            entries.append(entry)
            _ = try log()
            appended.append(entry)
            if loseAppendReply { loseAppendReply = false; return (503, Data()) }
            return (200, try JSONSerialization.data(withJSONObject: ["entry": body["entry"]!]))
        case ("PUT", "backups", let version):
            if uploadFails { return (503, Data()) }
            let text = String(decoding: bodyData(request), as: UTF8.self), number = UInt64(version)!
            if let held = envelopes[number], held != text {
                return (409, try JSONSerialization.data(withJSONObject: ["max_occupied": envelopes.keys.max()!]))
            }
            envelopes[number] = text
            return (200, Data("{}".utf8))
        case ("GET", "backups", let version):
            guard let text = envelopes[UInt64(version)!] else {
                return (404, Data(#"{"error":{"code":"recovery_record_not_found"}}"#.utf8))
            }
            return (200, Data(text.utf8))
        case ("GET", "manager-handoffs", _):
            return (404, Data(#"{"error":{"code":"manager_handoff_not_found"}}"#.utf8))
        case ("PUT", "manager-handoffs", let target):
            handoffs.append(target)
            return (200, Data("{}".utf8))
        case ("GET", _, "capabilities"):
            return (200, Data(#"{"api":"atem-remote","host_messaging_enrollment":true}"#.utf8))
        default:
            XCTFail("Unexpected \(request.httpMethod ?? "") \(url.path)")
            return (500, Data())
        }
    }
}

/// A manager phone restored from the Recovery Kit, the account's other manager `manager-a`, and a Station.
@MainActor
final class RotatingPhoneFixture {
    let device = DeviceIdentityFixture()
    let identity: RemoteAppleDeviceIdentity
    let list: HandoffFixture
    let station: ListStation
    let origin = "https://station-rotation.agora.build"
    let stores: URL
    let host: String
    let http: RemoteRecoveryHTTP
    var checkpoint: Data?
    var key: AccountKey { list.accountKey }
    var phoneID: String { identity.publicIdentity.deviceID }

    init() throws {
        identity = try device.load(account: "account-a")
        list = try HandoffFixture(member: identity.publicIdentity)
        station = ListStation(account: list.kit.accountID, genesis: list.kit.genesisHash, now: list.now)
        station.envelopes[1] = try list.backUp(list.accountKey)
        // A device the removal below takes away, after the newest k_backup.
        try list.append(["action": "add", "member": ["device_id": "laptop", "kind": "native", "roles": ["view"],
            "auth_key": ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(HandoffManagerKeys().raw)],
            "enc_key": ["alg": "x25519",
                        "pub": RemoteRecoveryKit.base64URL(Curve25519.KeyAgreement.PrivateKey().publicKey.rawRepresentation)]]])
        try list.append(["action": "remove", "device_id": "laptop"])
        station.entries = list.log.entries()
        stores = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: stores, withIntermediateDirectories: true)
        let directory = stores
        RemoteRecoveryStore.testStorage = (directory, { name in
            FileBackend(path: directory.appendingPathComponent(
                SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() + ".bin"))
        })
        let restore = RestoreCheckpoint(accountID: list.kit.accountID, genesisHash: list.kit.genesisHash,
            kitTag: list.kit.handle.kitTag(), keys: [.init(kid: list.accountKey.kid, bytes: list.accountKey.k)], entries: [],
            prepared: nil, published: true, stopped: nil, membership: nil)
        checkpoint = try PropertyListEncoder().encode(PhoneCheckpoint.replacement(.init(kitText: list.kit.text(),
            member: identity.publicIdentity.deviceID, operation: PropertyListEncoder().encode(restore), membership: list.log.storedJson(), active: true)))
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

    /// Waits until no more keys are handed to the other managers in the background.
    func settle() async throws {
        var sent = -1
        while sent != station.handoffs.count {
            sent = station.handoffs.count
            try await Task.sleep(for: .milliseconds(200))
        }
    }

    func phone() -> RemotePhoneEnrollment {
        RemotePhoneEnrollment(issuer: "https://auth.dev.agora.build", owner: "account-a", station: origin, transport: http,
            identity: identity, read: { [unowned self] in checkpoint }, write: { [unowned self] in checkpoint = $0 },
            now: { [unowned self] in list.now })
    }

    var scope: RemotePhoneCustody.Scope {
        .init(account: list.kit.accountID, genesis: list.kit.genesisHash, device: phoneID, station: origin)
    }

    func book(_ phone: RemotePhoneEnrollment) throws -> RemoteKeyBook? {
        try phone.custodyKeyBook(scope).read().map { try PropertyListDecoder().decode(RemoteKeyBook.self, from: $0) }
    }

    func signer(of entry: String) throws -> String? {
        let info = try signedObjectInfo(json: entry)
        return (try JSONSerialization.jsonObject(with: Data(info.bodyJcs.utf8)) as? [String: Any])?["signer"] as? String
    }
}

final class RemotePhoneKeyRotationTests: XCTestCase {
    /// Reads the phone makes by itself don't fail the owner's.
    @MainActor
    func testReadsOfTheListWaitForEachOther() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let reads = (0..<3).map { _ in Task { @MainActor in try await phone.enrolledHosts(current: { true }).count } }
        for read in reads { _ = try await read.value }
        try await f.settle()
    }

    /// A removal after the newest `k_backup`: the phone signs the next one routinely, keeping the listed kid. Its keys,
    /// the Station's backup and its key book all follow, and nothing more is due.
    @MainActor
    func testADueRotationCommitsANewKeyFirstAndMarksItCommitted() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        let activation = try await phone.activateManager(current: { true }) { _ in true }
        XCTAssertEqual(activation, .ready)
        XCTAssertTrue(RemoteKeyRotation.due(try phone.localMembership(), now: f.list.now))
        let promptsBefore = f.device.confirmations

        let kid = try await phone.rotateKey(on: [], current: { true })
        let new = try XCTUnwrap(kid)
        XCTAssertEqual(f.device.confirmations, promptsBefore, "a rotation asks no one")
        let committed = try f.station.log()
        XCTAssertEqual(committed.kBackup()?.kids, [new, f.key.kid])
        XCTAssertEqual(f.station.appended.count, 1)
        XCTAssertEqual(try f.signer(of: XCTUnwrap(f.station.appended.first)), f.phoneID)
        let opened = try f.list.kit.openBackup(XCTUnwrap(f.station.envelopes[try XCTUnwrap(committed.kBackup()?.blobVersion)]))
        XCTAssertEqual(opened.map(\.kid), [new, f.key.kid])
        XCTAssertEqual(try phone.custodyAccountKeys(f.scope).keys.sorted(), [new, f.key.kid].sorted())
        XCTAssertEqual(try phone.custodyAccountKeys(f.scope)[new], opened.first?.k)
        XCTAssertEqual(try f.book(phone)?.committed, new, "only now may it sign enabling for the new kid")
        XCTAssertEqual(try phone.localMembership().kBackup()?.kids, [new, f.key.kid])
        XCTAssertEqual(phone.keyStatus(), .rotating(kid: new, hostsOn: 0, hosts: 0))
        XCTAssertEqual(phone.currentKeyID(), new)

        let again = try await phone.rotateKey(on: [], current: { true })
        XCTAssertNil(again, "nothing is due after it")
        XCTAssertEqual(f.station.appended.count, 1)
    }

    /// With nothing due, the rule changes nothing, and the owner's own change still makes a new key once they confirm.
    @MainActor
    func testTheOwnersChangeMakesANewKeyWhenNothingIsDue() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let first = try await phone.rotateKey(on: [], current: { true })
        let listed = try XCTUnwrap(first)
        XCTAssertFalse(RemoteKeyRotation.due(try phone.localMembership(), now: f.list.now))

        var asked = 0
        try await phone.changeKey(current: { true }) { asked += 1; return true }
        XCTAssertEqual(asked, 1)
        XCTAssertEqual(f.station.appended.count, 2)
        let kids = try XCTUnwrap(f.station.log().kBackup()?.kids)
        XCTAssertEqual(Array(kids.dropFirst()), [listed, f.key.kid])
        XCTAssertNotEqual(kids.first, listed)
        XCTAssertEqual(try f.book(phone)?.committed, kids.first)
        XCTAssertEqual(phone.currentKeyID(), kids.first)
        XCTAssertEqual(f.station.handoffs, ["manager-a"], "the other manager gets the new keys")
    }

    /// A manager's access is lowered to either choice by one confirmation and one entry; then the account key changes.
    @MainActor
    func testLoweringAManagerIsOneConfirmedEntryAndChangesTheKey() async throws {
        for control in [true, false] {
            let f = try RotatingPhoneFixture()
            defer { f.close() }
            let phone = f.phone()
            _ = try await phone.activateManager(current: { true }) { _ in true }
            _ = try await phone.rotateKey(on: [], current: { true })
            let row = try XCTUnwrap(phone.trustedDevices()?.first { $0.device == "manager-a" })
            XCTAssertEqual(row.roles, ["control", "manage", "view"])

            var asked = 0
            do {
                try await phone.changeDeviceRole(on: row, control: control, current: { true }) { asked += 1; return false }
                XCTFail("declined")
            } catch { XCTAssertEqual(error as? RemoteRecoveryError, .confirmationRequired) }
            XCTAssertEqual(f.station.appended.count, 1, "nothing is signed without the owner")

            // The answer is lost once the Station has stored the entry: the same choice finishes it, and asks no more.
            f.station.loseAppendReply = true
            do {
                try await phone.changeDeviceRole(on: row, control: control, current: { true }) { asked += 1; return true }
                XCTFail("the answer was lost")
            } catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .unavailable) }
            try await phone.changeDeviceRole(on: row, control: control, current: { true }) { asked += 1; return true }
            XCTAssertEqual(asked, 2)
            XCTAssertEqual(f.station.appended.count, 3, "the key change before it, the roles, and the key change after")
            let log = try f.station.log()
            XCTAssertEqual(log.member(deviceId: "manager-a")?.roles.sorted(), control ? ["control", "view"] : ["view"])
            XCTAssertEqual(log.kBackup()?.kids.count, 3)
            XCTAssertFalse(RemoteKeyRotation.due(log, now: f.list.now))

            let lowered = try XCTUnwrap(phone.trustedDevices()?.first { $0.device == "manager-a" })
            do {
                try await phone.changeDeviceRole(on: lowered, control: control, current: { true }) { asked += 1; return true }
                XCTFail("unchanged")
            } catch { XCTAssertEqual(error as? RemoteRecoveryError, .requiresReview) }
            XCTAssertEqual(asked, 2)
        }
    }

    /// The owner says no: no key is made or saved, and nothing is signed.
    @MainActor
    func testTheOwnersChangeDoesNothingWithoutTheirConfirmation() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let listed = try await phone.rotateKey(on: [], current: { true })
        do {
            try await phone.changeKey(current: { true }) { false }
            XCTFail("the owner declined")
        } catch RemoteRecoveryError.confirmationRequired {}
        XCTAssertEqual(f.station.appended.count, 1)
        XCTAssertEqual(phone.currentKeyID(), listed)
        let rule = try await f.phone().rotateKey(on: [], current: { true })
        XCTAssertNil(rule, "no key was left for a later poll to finish")
        XCTAssertEqual(f.station.appended.count, 1)
    }

    /// A verified `on` for the listed kid retires the kids after it; the next k_backup keeps it and the new key only.
    @MainActor
    func testARotationKeepsTheListedKidsUpToTheNewestOn() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let new = try await phone.rotateKey(on: [f.key.kid], current: { true })
        XCTAssertEqual(try f.station.log().kBackup()?.kids, [try XCTUnwrap(new), f.key.kid])
    }

    /// The upload fails after the new key was saved: the next try finishes that same key, rule or not.
    @MainActor
    func testAnUnfinishedRotationFinishesTheSameKeyOnItsOwn() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        f.station.uploadFails = true
        do {
            _ = try await phone.rotateKey(on: [], current: { true })
            XCTFail("the Station is unavailable")
        } catch {}
        XCTAssertTrue(f.station.appended.isEmpty)
        XCTAssertNil(try f.book(phone)?.committed)

        f.station.uploadFails = false
        let relaunched = f.phone()
        let new = try await relaunched.rotateKey(on: [], current: { true })
        XCTAssertEqual(f.station.appended.count, 1)
        XCTAssertEqual(try f.station.log().kBackup()?.kids, [try XCTUnwrap(new), f.key.kid])
        XCTAssertEqual(try f.book(relaunched)?.committed, new)
    }

    /// Another manager's newer k_backup lands first: this rotation stops and its key is dropped, never committed.
    @MainActor
    func testAnotherManagersRotationFirstStopsThisOne() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let theirs = HandoffFixture.key(0x66)
        f.station.beforeAppend = { [unowned f] in
            f.station.envelopes[2] = try f.list.backUp(theirs, f.key, version: 2)
            f.station.entries = f.list.log.entries()
        }
        do {
            _ = try await phone.rotateKey(on: [], current: { true })
            XCTFail("superseded")
        } catch { XCTAssertEqual(error as? RemoteKeyRotationError, .superseded) }
        XCTAssertTrue(f.station.appended.isEmpty)
        XCTAssertEqual(try f.station.log().kBackup()?.kids, [theirs.kid, f.key.kid])
        XCTAssertNil(try f.book(phone)?.committed)
        let after = try await phone.rotateKey(on: [], current: { true })
        XCTAssertNil(after, "the other manager's rotation covered the removal; the dropped key isn't resumed")
    }

    /// Another manager's rotation retired the key this phone restored with: its Kit opens the new backup, and the
    /// phone holds the new key and can pair again.
    @MainActor
    func testAnotherManagersRotationIsOpenedWithThePhonesOwnKit() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let theirs = HandoffFixture.key(0x66)
        f.station.envelopes[2] = try f.list.backUp(theirs, version: 2)
        f.station.entries = f.list.log.entries()
        _ = try await phone.refreshCustodyMembership(current: { true })
        XCTAssertFalse(try phone.canPairHost(), "it lacks the new key")

        let opened = try await phone.openKeysWithKit(current: { true })
        XCTAssertTrue(opened)
        XCTAssertEqual(try phone.custodyAccountKeys(f.scope), [theirs.kid: theirs.k], "the retired key is gone")
        XCTAssertTrue(try phone.canPairHost())
        let again = try await phone.openKeysWithKit(current: { true })
        XCTAssertFalse(again, "it holds them now")
    }

    /// The phone's k_backup lands but its answer is lost; manager-a then appends a k_backup listing `listing(new)`.
    /// The phone's new key.
    @MainActor
    private func commitWithLostReplyThenBackUpElsewhere(_ f: RotatingPhoneFixture,
        listing: (AccountKey) -> [AccountKey]) async throws -> AccountKey {
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        f.station.loseAppendReply = true
        do {
            _ = try await phone.rotateKey(on: [], current: { true })
            XCTFail("the answer was lost")
        } catch {}
        let mine = try XCTUnwrap(f.station.appended.first)
        XCTAssertNil(try f.list.log.extend(entries: [mine], now: f.list.now).stop)
        let new = try XCTUnwrap(f.list.kit.openBackup(XCTUnwrap(f.station.envelopes[2])).first)
        let keys = listing(new)
        let envelope = try sealKBackup(accountId: f.list.kit.accountID, genesisHash: f.list.kit.genesisHash, blobVersion: 3,
            recoveryKey: f.list.kit.handle.recoveryKey(), keys: keys)
        let backup = try parseKBackup(envelopeJson: envelope)
        try f.list.append(["action": "k_backup", "k_backup": ["blob_version": 3, "kids": keys.map(\.kid),
            "recovery_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(f.list.kit.handle.recoveryKey().raw)],
            "backup_hash": backup.backupHash]])
        f.station.envelopes[3] = envelope
        f.station.entries = f.list.log.entries()
        return new
    }

    /// Review fix (#396, Codex, the iPhone's twin): a key this phone committed stays when another manager's later
    /// k_backup still lists it, though that one dropped another kid the rotation kept; it isn't current, so the book
    /// doesn't mark it committed.
    @MainActor
    func testACommittedKeyAnotherManagersLaterBackupStillListsJoinsTheRing() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let theirs = HandoffFixture.key(0x67)
        let new = try await commitWithLostReplyThenBackUpElsewhere(f) { [theirs, $0] }
        let relaunched = f.phone()
        do {
            _ = try await relaunched.rotateKey(on: [], current: { true })
            XCTFail("another manager's k_backup is newer")
        } catch { XCTAssertEqual(error as? RemoteKeyRotationError, .superseded) }
        XCTAssertEqual(try relaunched.custodyAccountKeys(f.scope), [new.kid: new.k], "the committed key is kept")
        XCTAssertNil(try f.book(relaunched)?.committed)
        let again = try await relaunched.rotateKey(on: [], current: { true })
        XCTAssertNil(again, "the saved rotation is settled; nothing is due")
    }

    /// Review fix (#396, Codex): a key no later k_backup lists is dropped, so the saved rotation doesn't wait forever.
    @MainActor
    func testACommittedKeyTheNewestBackupDoesntListIsDropped() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let theirs = HandoffFixture.key(0x68)
        _ = try await commitWithLostReplyThenBackUpElsewhere(f) { _ in [theirs] }
        let relaunched = f.phone()
        do {
            _ = try await relaunched.rotateKey(on: [], current: { true })
            XCTFail("another manager's k_backup is newer")
        } catch { XCTAssertEqual(error as? RemoteKeyRotationError, .superseded) }
        XCTAssertTrue(try relaunched.custodyAccountKeys(f.scope).isEmpty)
        let again = try await relaunched.rotateKey(on: [], current: { true })
        XCTAssertNil(again)
    }

    /// Review fix (#397, Claude #5, the iPhone's twin): a k_backup whose current key isn't its kid's doesn't pass for
    /// the Kit's, though another manager's rotation left none of the keys this phone restored with listed.
    @MainActor
    func testTheKitRefusesABackupWhoseCurrentKeyIsntItsKids() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        _ = try await phone.activateManager(current: { true }) { _ in true }
        let forged = AccountKey(kid: HandoffFixture.key(0x69).kid, k: Data(repeating: 0x6a, count: 32))
        f.station.envelopes[2] = try f.list.backUp(forged, version: 2)
        f.station.entries = f.list.log.entries()
        do {
            _ = try await phone.exportedRecoveryKit(genesis: f.list.kit.genesisHash, current: { true }) { true }
            XCTFail("the current key isn't its kid's")
        } catch { XCTAssertEqual(error as? RemoteRecoveryError, .kitNotCurrent) }
    }

    /// Without every listed key the phone waits rather than failing, and nothing is signed.
    @MainActor
    func testAPhoneWithoutEveryListedKeyDoesntRotate() async throws {
        let f = try RotatingPhoneFixture()
        defer { f.close() }
        let phone = f.phone()
        do {
            _ = try await phone.rotateKey(on: [], current: { true })
            XCTFail("no keys yet")
        } catch { XCTAssertEqual(error as? RemoteKeyRotationError, .keysMissing) }
        XCTAssertTrue(f.station.appended.isEmpty)
    }
}
