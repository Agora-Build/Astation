import AstationRemote
import AtemClient
import CryptoKit
import Security
import XCTest
@testable import Menubar

private final class MemoryItem: RemoteCredentialKeystoreStorage, @unchecked Sendable {
    var data: Data?
    func read() throws -> Data? { data }
    func write(_ data: Data) throws { self.data = data }
}

/// The shared core's credential vectors' device list: mgr-1 (P-256 secret 32 x 0x55) manages acct-1.
private func vectorLog() throws -> MembershipLog {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("relay-server/src/credentials/fixtures/device-list-v1.json")
    let file = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    let entries = try (file["entries"] as! [[String: Any]]).map {
        String(decoding: try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
    }
    let now = file["now"] as! [String: Any]
    return try MembershipLog.verify(accountId: "acct-1", genesisHash: file["genesis_hash"] as! String, entries: entries,
        now: HostClock(wallMs: (now["wall_ms"] as! NSNumber).uint64Value, monoMs: 1000, bootId: "boot-1"))
}

final class AtemCredentialServiceTests: XCTestCase {
    private func identity() throws -> (AtemE2EIdentity, TestAtemCryptography, Data) {
        let crypto = TestAtemCryptography(signing: try P256.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x55, count: 32)))
        let identity = AtemE2EIdentity(storage: TestAtemStorage(), crypto: crypto)
        return (identity, crypto, try identity.remotePublicKeys().signing)
    }

    private func directoryRequest(_ log: MembershipLog, keyID: String = "mgr-1") throws -> CredStatementRequest {
        let statement = try credStatementEncode(statement: .directory(directory: CredDirectory(account: "acct-1", signer: "mgr-1",
            counter: 1, indexKid: "1d2e3f40", entries: [])))
        return try CredStatementRequest(log: log, kind: .directory, statement: statement, signer: "mgr-1", keyId: keyID)
    }

    private func value(_ value: String) -> CredContent { .value(value: value, sessions: []) }

    private func entry(_ name: String, _ scope: CredScope) -> CredListEntry {
        CredListEntry(reference: name, service: nil, description: "", scopes: [scope])
    }

    @MainActor
    func testANamedValueIsSavedWithTheListThatNamesItInItsOneScope() throws {
        let repo = CredScope.repo("github.com/agora-build/dialf")
        let none = CredNamesList(entries: [], defaults: [])
        let first = try AtemCredentialService.saving(scope: .global, name: "TOKEN", value: "one", list: none)
        let listed = CredNamesList(entries: [entry("TOKEN", .global)], defaults: [])
        XCTAssertEqual(first, [.put(scope: .global, reference: "TOKEN", content: value("one")), .names(listed)])
        // Its next version, typed in any case, keeps its stored spelling and leaves the list as it is;
        // the same name in a repo is a separate credential.
        XCTAssertEqual(try AtemCredentialService.saving(scope: .global, name: "token", value: "two", list: listed),
            [.put(scope: .global, reference: "TOKEN", content: value("two"))])
        XCTAssertEqual(try AtemCredentialService.saving(scope: repo, name: "TOKEN", value: "three", list: listed),
            [.put(scope: repo, reference: "TOKEN", content: value("three")),
             .names(CredNamesList(entries: [entry("TOKEN", .global), entry("TOKEN", repo)], defaults: []))])

        // What a host's credentials launch mode refuses isn't written.
        XCTAssertThrowsError(try AtemCredentialService.saving(scope: .global, name: "ANTHROPIC_BASE_URL", value: "http://api.example.com",
            list: none)) { XCTAssertEqual($0 as? RemoteCredentialError, .invalidURL) }
        XCTAssertThrowsError(try AtemCredentialService.saving(scope: .global, name: "ANTHROPIC_API_KEY", value: "sk ant", list: none))
        // Typed in another case, it is still the stored credential and held to its rules.
        let based = CredNamesList(entries: [entry("ANTHROPIC_BASE_URL", .global)], defaults: [])
        XCTAssertThrowsError(try AtemCredentialService.saving(scope: .global, name: "anthropic_base_url", value: "http://api.example.com",
            list: based)) { XCTAssertEqual($0 as? RemoteCredentialError, .invalidURL) }
        let keyed = CredNamesList(entries: [entry("ANTHROPIC_API_KEY", .global)], defaults: [])
        XCTAssertThrowsError(try AtemCredentialService.saving(scope: .global, name: "ANTHROPIC_AUTH_TOKEN", value: "token", list: keyed)) {
            XCTAssertEqual(($0 as? RemoteCredentialError)?.errorDescription?.contains("ANTHROPIC_API_KEY"), true)
        }
        XCTAssertNoThrow(try AtemCredentialService.saving(scope: repo, name: "ANTHROPIC_AUTH_TOKEN", value: "token", list: keyed))
        XCTAssertNoThrow(try AtemCredentialService.saving(scope: .global, name: "ANTHROPIC_API_KEY", value: "sk-ant-2", list: keyed))
    }

    @MainActor
    func testADeleteTakesTheNameOffTheListAndAReposScopeGoesWithItsLastCredential() {
        let repo = CredScope.repo("github.com/agora-build/dialf")
        let list = CredNamesList(entries: [entry("TOKEN", .global), entry("TOKEN", repo), entry("OTHER", repo)],
            defaults: [CredListDefault(service: "Tokens", reference: "OTHER", projectId: nil)])
        XCTAssertEqual(AtemCredentialService.deleting(scope: .global, name: "TOKEN", list: list),
            [.delete(scope: .global, reference: "TOKEN"),
             .names(CredNamesList(entries: [entry("TOKEN", repo), entry("OTHER", repo)], defaults: list.defaults))])
        let one = CredNamesList(entries: [entry("TOKEN", .global), entry("OTHER", repo)], defaults: list.defaults)
        XCTAssertEqual(AtemCredentialService.deleting(scope: repo, name: "TOKEN", list: list), [.delete(scope: repo, reference: "TOKEN"), .names(one)])
        // The repo's last credential: its scope goes, and the default that named it.
        XCTAssertEqual(AtemCredentialService.deleting(scope: repo, name: "OTHER", list: one),
            [.deleteScope(repo), .names(CredNamesList(entries: [entry("TOKEN", .global)], defaults: []))])
        // Global stays when its last credential goes: it holds the list.
        XCTAssertEqual(AtemCredentialService.deleting(scope: .global, name: "TOKEN", list: CredNamesList(entries: [entry("TOKEN", .global)], defaults: [])),
            [.delete(scope: .global, reference: "TOKEN"), .names(CredNamesList(entries: [], defaults: []))])
    }

    func testTheMacSignsOnlyCredentialStatementsWithItsExpectedKey() throws {
        let log = try vectorLog()
        let (identity, crypto, publicKey) = try identity()
        let request = try directoryRequest(log)
        let signature = try identity.signCredentialStatement(request.signRequest(), keyID: "mgr-1", expectedPublicKey: publicKey)
        let finished = try request.finish(signature: signature)
        XCTAssertNoThrow(try verifyCredStatement(log: log, kind: .directory, statement: request.statementBytes(), signature: finished,
            device: nil, valueC1: nil))

        let calls = crypto.signingCalls
        var other = request.signRequest()
        XCTAssertThrowsError(try identity.signCredentialStatement(other, keyID: "another", expectedPublicKey: publicKey))
        XCTAssertThrowsError(try identity.signCredentialStatement(other, keyID: "mgr-1", expectedPublicKey: Data(repeating: 4, count: 65)))
        other.purpose = .channel
        XCTAssertThrowsError(try identity.signCredentialStatement(other, keyID: "mgr-1", expectedPublicKey: publicKey))
        other = request.signRequest()
        other.freshConfirmation = false
        XCTAssertThrowsError(try identity.signCredentialStatement(other, keyID: "mgr-1", expectedPublicKey: publicKey))
        other = request.signRequest()
        other.label = "atem-device-verified-v1"
        XCTAssertThrowsError(try identity.signCredentialStatement(other, keyID: "mgr-1", expectedPublicKey: publicKey))
        // A routine request is signed with no confirmation, and is never a grant or marked fresh.
        other = request.signRequest()
        other.purpose = .credentialsRoutine
        XCTAssertThrowsError(try identity.signCredentialStatement(other, keyID: "mgr-1", expectedPublicKey: publicKey))
        other.freshConfirmation = false
        other.label = "atem-cred-grant-v1"
        XCTAssertThrowsError(try identity.signCredentialStatement(other, keyID: "mgr-1", expectedPublicKey: publicKey))
        XCTAssertEqual(crypto.signingCalls, calls)
        other.label = request.signRequest().label
        XCTAssertNoThrow(try identity.signCredentialStatement(other, keyID: "mgr-1", expectedPublicKey: publicKey))
        XCTAssertEqual(crypto.signingCalls, calls + 1)
    }

    func testOneConfirmationNamingTheChangeComesBeforeAnySignature() async throws {
        let log = try vectorLog()
        let (identity, crypto, publicKey) = try identity()
        let requests = [try directoryRequest(log), try directoryRequest(log)].map { $0.signRequest() }
        let summary = RemoteCredentialSummary(title: "Add TOKEN to Global.", details: ["Grants dev-1: Global."])
        for approve in [false, true] {
            var reasons: [String] = []
            let signer = AtemCredentialSigner(identity: identity, keyID: "mgr-1", publicKey: publicKey) { reason, reply in
                reasons.append(reason)
                XCTAssertEqual(crypto.signingCalls, 0)
                reply(approve)
                return {}
            }
            do {
                let signatures = try await signer.sign(requests, summary: summary)
                XCTAssertTrue(approve)
                XCTAssertEqual(signatures.count, 2)
                XCTAssertEqual(crypto.signingCalls, 2)
            } catch RemoteCredentialError.cancelled {
                XCTAssertFalse(approve)
                XCTAssertEqual(crypto.signingCalls, 0)
            }
            XCTAssertEqual(reasons, ["sign this change to Atem credentials: Add TOKEN to Global. Grants dev-1: Global."])
        }
    }

    func testARoutineCommitIsSignedWithNoConfirmationAndAFreshOneNeverIs() async throws {
        let log = try vectorLog()
        let (identity, crypto, publicKey) = try identity()
        let signer = AtemCredentialSigner(identity: identity, keyID: "mgr-1", publicKey: publicKey) { _, reply in
            XCTFail("asked the owner")
            reply(false)
            return {}
        }
        let fresh = try directoryRequest(log).signRequest()
        var routine = fresh
        routine.purpose = .credentialsRoutine
        routine.freshConfirmation = false
        let signatures = try await signer.signRoutine([routine, routine])
        XCTAssertEqual(signatures.count, 2)
        XCTAssertEqual(crypto.signingCalls, 2)
        do { _ = try await signer.signRoutine([routine, fresh]); XCTFail("signed a fresh request with no confirmation") }
        catch RemoteCredentialError.refused {}
        XCTAssertEqual(crypto.signingCalls, 2)
    }

    func testHostCeremoniesAreKeptPerGenesisAndAnUnreadableStoreIsKept() throws {
        let item = MemoryItem()
        let store = AtemHostCeremonyStore(account: "acct-1", storage: item)
        let certificate = RemoteCredentialCertificate(hostTrustGen: 3,
            certificate: RemoteCredentialSigned(statement: Data("statement".utf8), signature: Data(repeating: 1, count: 64)),
            hostChannelPub: Data(repeating: 2, count: 32), nonceA: Data(repeating: 3, count: 32), nonceS: Data(repeating: 4, count: 32))
        try store.record(genesis: "g1", host: "dev-1", certificate: certificate)
        XCTAssertEqual(try AtemHostCeremonyStore(account: "acct-1", storage: item).certificates(genesis: "g1"), ["dev-1": certificate])
        XCTAssertEqual(try store.certificates(genesis: "g2"), [:])
        item.data = Data("{".utf8)
        XCTAssertThrowsError(try store.record(genesis: "g1", host: "dev-2", certificate: certificate))
        XCTAssertEqual(item.data, Data("{".utf8))
    }

    func testTheKeystoreItemIsThisDeviceOnlyAndIsolatedByAccountAndGenesis() throws {
        let service = "build.agora.astation.test-atem-credentials.\(UUID().uuidString)"
        let item = AtemCredentialKeychainItem(service: service, account: "acct-1/genesis-a")
        let other = AtemCredentialKeychainItem(service: service, account: "acct-1/genesis-b")
        defer { item.delete(); other.delete() }
        do { try item.write(Data("first".utf8)) } catch LocalCredentialError.keychain(let status) {
            guard status == errSecMissingEntitlement, ProcessInfo.processInfo.environment["ASTATION_REQUIRE_KEYCHAIN_TESTS"] != "1" else {
                throw LocalCredentialError.keychain(status)
            }
            throw XCTSkip("Requires a provisioned XCTest host for Data Protection Keychain")
        }
        try item.write(Data("second".utf8))
        XCTAssertEqual(try item.read(), Data("second".utf8))
        XCTAssertNil(try other.read())
        var query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
            kSecAttrAccount as String: "acct-1/genesis-a", kSecUseDataProtectionKeychain as String: true]
        query[kSecReturnAttributes as String] = true
        var attributes: CFTypeRef?
        XCTAssertEqual(SecItemCopyMatching(query as CFDictionary, &attributes), errSecSuccess)
        XCTAssertEqual((attributes as? [String: Any])?[kSecAttrAccessible as String] as? String,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
    }
}
