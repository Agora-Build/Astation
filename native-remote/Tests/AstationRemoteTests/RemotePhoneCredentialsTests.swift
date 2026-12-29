import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The phone's device check: what it showed, and the owner's answer.
final class CredOwnerCheck: @unchecked Sendable {
    private let lock = NSLock()
    private var _shown: [String] = []
    private var _allow = true

    var shown: [String] { lock.withLock { _shown } }
    var allow: Bool {
        get { lock.withLock { _allow } }
        set { lock.withLock { _allow = newValue } }
    }

    func ask(_ text: String) -> Bool {
        lock.withLock {
            _shown.append(text)
            return _allow
        }
    }
}

private struct MemoryBackend: RecoveryCheckpointBackend {
    let path: URL
    func read() throws -> Data? { try? Data(contentsOf: path) }
    func write(_ data: Data, creating: Bool) throws { try data.write(to: path, options: .atomic) }
}

final class RemotePhoneCredentialsTests: XCTestCase {
    /// A phone that manages `HandoffFixture`'s list, and a directory statement of its own to sign.
    @MainActor
    private func manager(roles: [String] = ["control", "manage", "view"]) throws
        -> (device: DeviceIdentityFixture, identity: RemoteAppleDeviceIdentity, list: HandoffFixture, request: CredStatementRequest) {
        let device = DeviceIdentityFixture()
        let identity = try device.load(account: "account-a")
        let list = try HandoffFixture(phoneRoles: ["control", "manage", "view"], member: identity.publicIdentity)
        let id = identity.publicIdentity.deviceID
        let statement = try credStatementEncode(statement: .directory(directory: CredDirectory(account: "account-a", signer: id,
            counter: 1, indexKid: "1d2e3f40", entries: [])))
        let request = try CredStatementRequest(log: list.log, kind: .directory, statement: statement, signer: id, keyId: id)
        if roles != ["control", "manage", "view"] {
            try list.append(["action": "set_roles", "device_id": id, "roles": roles])
        }
        return (device, identity, list, request)
    }

    // MARK: - The device-list key

    @MainActor
    func testThePhoneSignsOnlyCredentialStatementsAsAManagerOfTheList() throws {
        let (device, identity, list, request) = try manager()
        let signature = try identity.signCredentialStatement(request.signRequest(), log: list.log)
        XCTAssertNoThrow(try verifyCredStatement(log: list.log, kind: .directory, statement: request.statementBytes(),
            signature: request.finish(signature: signature), device: nil, valueC1: nil))
        XCTAssertEqual([device.crypto.signatures, device.crypto.noninteractiveSignatures], [1, 0])

        func refused(_ change: (inout SignRequest) -> Void, _ message: String) {
            var other = request.signRequest()
            change(&other)
            XCTAssertThrowsError(try identity.signCredentialStatement(other, log: list.log), message)
        }
        refused({ $0.keyId = "another" }, "another key")
        refused({ $0.purpose = .channel }, "another purpose")
        refused({ $0.freshConfirmation = false }, "a confirmed write that isn't marked fresh")
        refused({ $0.label = "atem-device-verified-v1" }, "another statement")
        refused({ $0.bodyJson = "{}" }, "a device-list entry")
        // Routine is the core's word, and never a grant's.
        refused({ $0.purpose = .credentialsRoutine }, "a routine write marked fresh")
        refused({ $0.purpose = .credentialsRoutine; $0.freshConfirmation = false; $0.label = "atem-cred-grant-v1" }, "a routine grant")
        XCTAssertEqual([device.crypto.signatures, device.crypto.noninteractiveSignatures], [1, 0], "nothing refused was signed")

        var routine = request.signRequest()
        routine.purpose = .credentialsRoutine
        routine.freshConfirmation = false
        XCTAssertNoThrow(try identity.signCredentialStatement(routine, log: list.log))
        XCTAssertEqual([device.crypto.signatures, device.crypto.noninteractiveSignatures], [1, 1], "a routine one never prompts")
    }

    @MainActor
    func testAPhoneThatIsNoManagerSignsNoCredentialStatement() throws {
        let (device, identity, list, request) = try manager(roles: ["control", "view"])
        XCTAssertThrowsError(try identity.signCredentialStatement(request.signRequest(), log: list.log)) {
            XCTAssertEqual($0 as? RemoteDeviceIdentityError, .invalidIdentity)
        }
        XCTAssertEqual(device.crypto.signatures + device.crypto.noninteractiveSignatures, 0)
    }

    // MARK: - The signer

    private func ask(_ purpose: SigningPurpose, fresh: Bool) -> SignRequest {
        SignRequest(keyId: "phone", purpose: purpose, freshConfirmation: fresh, label: "atem-cred-row-v1",
            input: Data(repeating: 7, count: 32), bodyJson: nil)
    }

    func testAChangeIsSignedAfterOneCheckThatShowsIt() async throws {
        let check = CredOwnerCheck(), signed = CredOwnerCheck()
        let signer = RemotePhoneCredentialSigner(confirm: { check.ask($0) }) { request in
            // The check comes before any signature.
            XCTAssertEqual(check.shown.count, 1)
            _ = signed.ask(request.label)
            return Data(repeating: 1, count: 64)
        }
        let summary = RemoteCredentialSummary(title: "Save TEST_TOKEN in Global.", details: ["Update the list of names."])
        let signatures = try await signer.sign([ask(.credentials, fresh: true), ask(.credentials, fresh: true)], summary: summary)
        XCTAssertEqual(signatures.count, 2)
        XCTAssertEqual(check.shown, ["Save TEST_TOKEN in Global. Update the list of names."])
        XCTAssertEqual(signed.shown.count, 2)
    }

    func testADeclinedCheckSignsNothing() async throws {
        let check = CredOwnerCheck(), signed = CredOwnerCheck()
        check.allow = false
        let signer = RemotePhoneCredentialSigner(confirm: { check.ask($0) }) { request in
            _ = signed.ask(request.label)
            return Data(repeating: 1, count: 64)
        }
        do {
            _ = try await signer.sign([ask(.credentials, fresh: true)], summary: .init(title: "Delete TEST_TOKEN from Global.", details: []))
            XCTFail("The owner declined")
        } catch { XCTAssertEqual(error as? RemoteCredentialError, .cancelled) }
        XCTAssertEqual(check.shown.count, 1)
        XCTAssertEqual(signed.shown, [])
    }

    func testOnlyARoutineCommitIsSignedWithNoCheck() async throws {
        let check = CredOwnerCheck(), signed = CredOwnerCheck()
        let signer = RemotePhoneCredentialSigner(confirm: { check.ask($0) }) { request in
            _ = signed.ask(request.label)
            return Data(repeating: 1, count: 64)
        }
        let signatures = try await signer.signRoutine([ask(.credentialsRoutine, fresh: false)])
        XCTAssertEqual(signatures.count, 1)
        do {
            _ = try await signer.signRoutine([ask(.credentialsRoutine, fresh: false), ask(.credentials, fresh: true)])
            XCTFail("A write that needs the owner's confirmation was sent without one")
        } catch {
            guard case .refused? = error as? RemoteCredentialError else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(check.shown, [], "a routine commit never asks")
        XCTAssertEqual(signed.shown.count, 1, "nothing of the refused batch was signed")
    }

    // MARK: - The keystore's item

    @MainActor
    func testTheKeystoreIsOneProtectedItemForAnAccountListAndDevice() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var names: [String] = []
        RemoteRecoveryStore.testStorage = (directory, { name in
            names.append(name)
            return MemoryBackend(path: directory.appendingPathComponent(
                SHA256.hash(data: Data(name.utf8)).map { String(format: "%02x", $0) }.joined() + ".bin"))
        })
        defer {
            RemoteRecoveryStore.testStorage = nil
            try? FileManager.default.removeItem(at: directory)
        }
        let genesis = String(repeating: "a", count: 64)
        let item = try RemotePhoneCredentialKeychain(account: "account-a", genesis: genesis, device: "phone-1")
        XCTAssertNil(try item.read())
        try item.write(Data("one".utf8))
        try item.write(Data("two".utf8))
        XCTAssertEqual(try item.read(), Data("two".utf8))
        XCTAssertEqual(try RemotePhoneCredentialKeychain(account: "account-a", genesis: genesis, device: "phone-1").read(),
            Data("two".utf8), "the same item after a relaunch")
        for other in [("account-b", genesis, "phone-1"), ("account-a", String(repeating: "b", count: 64), "phone-1"),
            ("account-a", genesis, "phone-2")] {
            XCTAssertNil(try RemotePhoneCredentialKeychain(account: other.0, genesis: other.1, device: other.2).read())
        }
        XCTAssertEqual(Set(names).count, 4)
        XCTAssertTrue(names.allSatisfy { $0.hasPrefix("atem-credentials-v2:") && !$0.contains("account-a") })
    }

    // MARK: - The page's calls

    /// acct-1 of the core's vectors, managed by mgr-1, on a Station in memory.
    private func store(_ signer: CredTestSigner = CredTestSigner(),
        storage: CredMemoryStorage = CredMemoryStorage()) throws -> (store: RemoteCredentialStore, station: CredMemoryStation) {
        let (log, genesis, now) = try CredVectors.list()
        let station = CredMemoryStation(log: log)
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1",
            keyID: signer.keyID, station: station, storage: storage, membership: { log }, signing: signer,
            clock: { now })
        return (RemoteCredentialStore(custodian), station)
    }

    /// A change as the Flutter page sends it over the method channel.
    private func change(_ op: String, kind: String = "credential", name: String = "TEST_TOKEN", value: String? = nil) -> [String: Any] {
        var change: [String: Any] = ["op": op, "item": ["id": "", "kind": kind, "name": name, "description": "For tests",
            "detail": "", "scope": ["scope": "global"], "service": NSNull(), "isDefault": false] as [String: Any]]
        change["value"] = value
        return change
    }

    func testThePageReadsAndSavesInItsOwnJSON() async throws {
        let (store, station) = try store()
        let empty = try await RemotePhoneCredentialPage.items("credential", in: store)
        XCTAssertEqual(empty["items"] as? NSArray, [])

        try await RemotePhoneCredentialPage.save(change("add", value: "test-value"), in: store)
        XCTAssertEqual(station.directoryStatement?.counter, 1)
        let read = try await RemotePhoneCredentialPage.items("credential", in: store)
        let rows = try XCTUnwrap(read["items"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        let row = try XCTUnwrap(rows.first)
        XCTAssertEqual(Set(row.keys), ["id", "kind", "name", "description", "detail", "scope", "isDefault"])
        XCTAssertEqual((row["id"] as? String)?.isEmpty, false)
        XCTAssertEqual(row["kind"] as? String, "credential")
        XCTAssertEqual(row["name"] as? String, "TEST_TOKEN")
        XCTAssertEqual(row["description"] as? String, "For tests")
        XCTAssertEqual(row["detail"] as? String, "Version 1 · never fetched")
        XCTAssertEqual(row["scope"] as? [String: String], ["scope": "global"])
        XCTAssertEqual(row["isDefault"] as? Bool, false)
        // The channel's codec takes it as it is.
        XCTAssertTrue(JSONSerialization.isValidJSONObject(read))

        var saved = row
        saved["service"] = NSNull()
        try await RemotePhoneCredentialPage.save(["op": "delete", "item": saved], in: store)
        let after = try await RemotePhoneCredentialPage.items("credential", in: store)
        XCTAssertEqual(after["items"] as? NSArray, [])
    }

    /// The page says so while a change to the device list isn't in the credentials yet, and only then.
    func testThePageLearnsOfAMissedChange() async throws {
        let storage = CredMemoryStorage(), store = try store(storage: storage).store
        try await RemotePhoneCredentialPage.save(change("add", value: "test-value"), in: store)
        var page = try await RemotePhoneCredentialPage.items("credential", in: store)
        XCTAssertNil(page["unfinished"])
        try storage.edit { $0.behind = 1 }
        page = try await RemotePhoneCredentialPage.items("credential", in: store)
        XCTAssertEqual(page["unfinished"] as? Bool, true)
        XCTAssertEqual((page["items"] as? NSArray)?.count, 1)
        try await store.finish()
        page = try await RemotePhoneCredentialPage.items("credential", in: store)
        XCTAssertNil(page["unfinished"])
    }

    func testMemoryAndVaultsPagesUseTheSameJSON() async throws {
        let host = "phone-rows.station.invalid", genesis = String(repeating: "12", count: 32), signer = P256.Signing.PrivateKey()
        let station = RowsStation(genesis: genesis, key: PublicKeyData(alg: .p256, raw: signer.publicKey.x963Representation))
        RecoveryHTTPStub.install(host: host, handler: station.take)
        defer { RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        let http = try RemoteRowsHTTP(relayURL: "https://" + host, configuration: config, device: station.device, genesis: genesis,
            time: { 1_798_761_600_000 }, sign: { try signer.signature(for: $0).rawRepresentation }, accessToken: { "test-account-token" })
        let key = AccountKey(kid: "0123abcd", k: Data(repeating: 0x55, count: 32))
        let store = RemoteRowsStore(http, keys: [key], kid: key.kid, repos: { [] }, name: { _ in nil }, log: { XCTFail($0) })
        for kind in ["fact", "vault"] {
            try await RemotePhoneCredentialPage.save(change("add", kind: kind, name: "Run tests first"), in: store)
            let read = try await RemotePhoneCredentialPage.items(kind, in: store)
            let row = try XCTUnwrap((read["items"] as? [[String: Any]])?.first)
            XCTAssertEqual(row["kind"] as? String, kind)
            XCTAssertEqual(row["name"] as? String, "Run tests first")
            XCTAssertEqual(row["scope"] as? [String: String], ["scope": "global"])
            XCTAssertTrue(JSONSerialization.isValidJSONObject(read))
            try await RemotePhoneCredentialPage.save(["op": "delete", "item": row], in: store)
            let after = try await RemotePhoneCredentialPage.items(kind, in: store)
            XCTAssertEqual(after["items"] as? NSArray, [])
        }
    }

    func testWhatThePageDidNotSendIsRefused() async throws {
        let (store, station) = try store()
        for kind in ["skill", nil, 3] as [Any?] {
            do {
                _ = try await RemotePhoneCredentialPage.items(kind, in: store)
                XCTFail("Not a kind the page has")
            } catch { XCTAssertEqual(error as? RemoteChannelError, .invalidInput) }
        }
        var unknown = change("add", value: "test-value")
        unknown["op"] = "rename"
        for bad in [nil, "add", ["op": "add"], unknown] as [Any?] {
            do {
                try await RemotePhoneCredentialPage.save(bad, in: store)
                XCTFail("Not a change the page makes")
            } catch { XCTAssertEqual(error as? RemoteChannelError, .invalidInput) }
        }
        XCTAssertNil(station.directoryStatement)
    }

    func testADeclinedCheckSavesNothingAndSaysSo() async throws {
        let signer = CredTestSigner()
        signer.cancel = true
        let (store, station) = try store(signer)
        do {
            try await RemotePhoneCredentialPage.save(change("add", value: "test-value"), in: store)
            XCTFail("The owner declined")
        } catch {
            let failure = RemotePhoneCredentialPage.failure(error)
            XCTAssertEqual(failure.code, "account_error")
            XCTAssertEqual(failure.message, "Authentication was cancelled. Nothing was changed.")
        }
        XCTAssertNil(station.directoryStatement)
    }

    func testFailuresCarryTheCodesThePagesKnow() {
        func failure(_ error: Error) -> [String] {
            let failure = RemotePhoneCredentialPage.failure(error)
            return [failure.code, failure.message]
        }
        XCTAssertEqual(failure(AccountLoginError.changed), ["context_changed", "Open the page again."])
        XCTAssertEqual(failure(RemoteCredentialStoreError.stale),
            ["stale", "This changed on another device. Check it and try again."])
        XCTAssertEqual(failure(RemoteCredentialError.waitingForKeys(signer: "manager-a")), ["account_error",
            "This device is waiting for the credential keys from another manager of this account. Nothing was changed."])
        let lost = RemoteCredentialError.takeoverRequired(signer: "manager-a")
        let start = "The devices that could open this account’s saved credentials are gone. Start over, then enter them again."
        XCTAssertEqual(failure(lost), ["credentials_lost", start])
        XCTAssertEqual(RemotePhoneConnectionPage.failure(lost).code, "credentials_lost")
        XCTAssertEqual(failure(RemoteCredentialError.invalidName),
            ["account_error", RemoteCredentialError.invalidName.localizedDescription])
        XCTAssertEqual(failure(RemoteCredentialStationError.unavailable),
            ["account_error", "The Station's credentials store is unavailable. Retry later."])
    }

    func testALastUseSaysTheTimeTodayAndTheDayBefore() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let locale = Locale(identifier: "en_US_POSIX")
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 22)))
        let today = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 24, hour: 9, minute: 40)))
        let before = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 3, hour: 9, minute: 40)))
        let said = [today, before].map { RemotePhoneCredentialPage.when($0, now: now, calendar: calendar, locale: locale) }
        XCTAssertTrue(said[0].hasPrefix("at 9:40"), said[0])
        XCTAssertEqual(said[1], "on Dec 3")
    }
}
