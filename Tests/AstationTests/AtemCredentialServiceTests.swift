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

    /// A handoff is opened only as the manager the list names, under the keys it names for this Mac.
    func testTheMacOpensAManagerHandoffOnlyAsTheManagerTheListNames() throws {
        let log = try vectorLog()
        // mgr-1's signing key, with an encryption key that isn't the one the list names for mgr-1.
        let (identity, _, _) = try identity()
        for manager in ["mgr-1", "viewer-1", "mgr-old", "stranger"] {
            XCTAssertThrowsError(try identity.openManagerHandoff(enc: Data(repeating: 1, count: 32),
                ciphertext: Data(repeating: 2, count: 48), info: Data(), aad: Data(), log: log, managerID: manager), manager) {
                guard case AtemIdentityError.identityChanged = $0 else { return XCTFail("\(manager): \($0)") }
            }
        }
    }

    @MainActor func testTheCredentialsReadTheListsProjectsWithTheirHostsAndNoRepos() throws {
        let list = try ProjectListFixture()
        XCTAssertEqual(AtemCredentialService.listView(list.log), CredListView(hosts: ["dev-1", "genie", "truck"], projects: []))

        let id = UUID().uuidString.lowercased(), repo = "github.com/agora-build/astation"
        try list.append(RemoteMessagingProjectChange.set(ProjectInfo(id: id, name: "Web", address: "Web", hosts: ["dev-1", "truck"],
            messaging: false, reposHash: try projectReposBuild(projectId: id, repos: [repo]).reposHash))
            .action(in: list.log, signedAt: list.now.wallMs))
        let view = AtemCredentialService.listView(list.log)
        XCTAssertEqual(view, CredListView(hosts: ["dev-1", "genie", "truck"],
            projects: [CredLiveProject(projectId: id, hosts: ["dev-1", "truck"], repos: [])]))

        // The project's key goes to its hosts. A repo's goes to none while no view carries the project's repos.
        let called = try credKeysCalledFor(view: view, scopes: [.global, .project(id), .repo(repo)])
        let scopes = Dictionary(called.map { ($0.hostId, Set($0.scopes)) }, uniquingKeysWith: { first, _ in first })
        XCTAssertEqual(scopes["dev-1"], [.global, .project(id)])
        XCTAssertEqual(scopes["truck"], [.global, .project(id)])
        XCTAssertEqual(scopes["genie"], [.global])

        // A host that left the list is in no project's view.
        try list.append(["action": "remove_host", "host_id": "truck"])
        XCTAssertEqual(AtemCredentialService.listView(list.log), CredListView(hosts: ["dev-1", "genie"],
            projects: [CredLiveProject(projectId: id, hosts: ["dev-1"], repos: [])]))
    }

    @MainActor func testOnlyAnEntryThisMacsManagerSignedMayAskTheOwner() throws {
        let list = try ProjectListFixture()
        XCTAssertTrue(AtemCredentialService.signedHere(list.log, manager: "mgr-1"))
        XCTAssertFalse(AtemCredentialService.signedHere(list.log, manager: "mgr-ed"), "the entry was signed on another device")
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
