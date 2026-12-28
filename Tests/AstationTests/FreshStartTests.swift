import AstationRemote
import AtemClient
import Security
import XCTest
@testable import Menubar

/// Service, then account. Stands in for the Keychain.
private final class MemoryKeychain: @unchecked Sendable {
    var items: [String: [String: Data]] = [:]
    var refuses: String?
    var emptied: [String] = []

    func empty(_ service: String) throws {
        if refuses == service { throw AtemIdentityError.keychain(errSecInteractionNotAllowed) }
        emptied.append(service)
        items[service] = nil
    }
}

private struct MemoryItem: AccountDataStorage, AtemIdentityStorage, RemoteCredentialKeystoreStorage {
    let keychain: MemoryKeychain
    let service: String
    let account: String
    func read() throws -> Data? { keychain.items[service]?[account] }
    func write(_ data: Data?) throws { keychain.items[service, default: [:]][account] = data }
    func write(_ data: Data) throws { try write(Optional(data)) }
    func write(_ data: Data, creating: Bool) throws { try write(Optional(data)) }
}

private final class MemoryCheckpoint: AstationRecoveryCheckpointStorage {
    let item: MemoryItem
    init(_ item: MemoryItem) { self.item = item }
    func read() throws -> Data? { try item.read() }
    func write(_ data: Data) throws { try item.write(data) }
}

private struct NoStation: RemoteRecoveryTransport {
    func entries(genesisHash: String, after: UInt64) async throws -> RemoteRecoveryLogPage { throw URLError(.notConnectedToInternet) }
    func append(genesisHash: String, request: AppendRequest) async throws -> RemoteRecoveryAppendReply { throw URLError(.notConnectedToInternet) }
    func uploadBackup(genesisHash: String, envelopeJSON: String, signedEntryJSON: String) async throws -> UInt64? { nil }
    func backup(log: MembershipLog) async throws -> String { throw URLError(.notConnectedToInternet) }
    func hostAccept(genesisHash: String, hostID: String, initFrame: Data) async throws -> Data { throw URLError(.notConnectedToInternet) }
}

private struct NoDataKeys: AstationRecoveryDataKeys {
    func recoveryKeys(dataAccount: String) throws -> [AccountDataKey] { [] }
    func generate() throws -> AccountDataKey { throw DataEncryptionKeyError.invalidKey }
    func install(_ value: AccountDataKey, dataAccount: String) throws {}
    func installRecovered(_ values: [AccountDataKey], dataAccount: String) throws {}
    func replaceAll(_ values: [AccountDataKey], dataAccount: String) throws {}
}

@MainActor
final class FreshStartTests: XCTestCase {
    private let keychain = MemoryKeychain()
    private let suite = "Astation.fresh-start.\(UUID())"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("FreshStart-\(UUID())")
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private lazy var marker = item("test.list-era", "this-mac")
    private lazy var start = FreshStart(marker: marker, emptyKeychain: keychain.empty, directory: directory, defaults: defaults)

    private let keptServices = ["build.agora.astation.portal-account-v1.a", "build.agora.astation.station-account-v1.a",
        "build.agora.astation.integrations-v1.a", "build.agora.astation.portal-projects-v1.a",
        "build.agora.astation.data-encryption", // before v0.20.0; not read any more
        RelayIdentityKey.keychainService, "build.agora.astation.transcription", "build.agora.astation.dictation-llm"]
    private let keptFiles = ["identity.txt", LocalBootstrapStore.filename, "Models/model.bin", "Transcripts/one/transcript.txt"]
    private let keptDefaults = [RemotePhoneName.defaultsKey, SettingsWindowController.astationRelayUrlKey,
        AccountServiceSettings.portalKey, RelayIdentityKeyRepairRecord.defaultsKey, "agentApprovalNotificationsEnabled",
        "agentApprovalNotificationsPlatform", "androidSharing.portForwards", HotkeyManager.defaultsKey]

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func item(_ service: String, _ account: String) -> MemoryItem {
        MemoryItem(keychain: keychain, service: service, account: account)
    }

    private var receipts: URL { directory.appendingPathComponent("remote-session-receipts.json") }
    private var launches: URL { directory.appendingPathComponent("remote-host-launches.json") }
    private var identity: AtemE2EIdentity {
        AtemE2EIdentity(storage: item(AtemIdentityKeychainStorage.service, "astation-a"), crypto: TestAtemCryptography())
    }

    private func coordinator() throws -> AstationRecoveryCoordinator {
        try AstationRecoveryCoordinator(accountID: "account-a", managerID: "astation-a", identity: identity,
            relayURL: "https://station.example",
            store: MemoryCheckpoint(item("build.agora.astation.recovery-v2", "account:account-a")), transport: NoStation(),
            dataKeys: NoDataKeys(), allowNewDataKey: { false }, confirmOwner: { _ in false },
            confirmReplacement: { _ in false }, saveKit: { _ in false }, deviceCheck: memoryDeviceCheck)
    }

    private func write(_ name: String) throws {
        let url = directory.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("saved".utf8).write(to: url)
    }

    /// What a Mac of an earlier list holds, beside what isn't the list's.
    private func fillStores() throws {
        for service in FreshStart.keychainServices + keptServices {
            for account in ["one", "two"] { try item(service, account).write(Data("saved".utf8)) }
        }
        _ = try identity.remotePublicKeys()
        // Nothing of an earlier list is read, so it needn't be readable.
        try item("build.agora.astation.recovery-v2", "account:account-a").write(Data("an earlier list".utf8))
        for name in keptFiles + ["sessions.json", "Account Trust/one.lock"] { try write(name) }
        try AtemSessionJournal.persistent(at: receipts).update {
            $0.hosts.append(AtemSessionHostFence(account: "account-a", device: "host-a", trust: 2, runtimeEpoch: 7,
                runtimeGeneration: "11111111-1111-4111-8111-111111111111"))
        }
        try Data("[]".utf8).write(to: launches)
        for key in keptDefaults + FreshStart.defaultsKeys { defaults.set("saved", forKey: key) }
        for account in ["account-a", "account-b"] { defaults.set("00000000", forKey: AstationHubManager.shownRecoveryKidKey + account) }
        HostNameCache(defaults: defaults).remember("Genie", for: "host-a")
    }

    private func assertKept(line: UInt = #line) {
        for service in keptServices { XCTAssertEqual(keychain.items[service]?.count, 2, service, line: line) }
        for name in keptFiles {
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path), name, line: line)
        }
        for key in keptDefaults { XCTAssertEqual(defaults.string(forKey: key), "saved", key, line: line) }
    }

    func testAMacOfAnEarlierListReadsAsNeverSetUpAndKeepsTheRest() throws {
        try fillStores()
        XCTAssertThrowsError(try coordinator())
        XCTAssertEqual(HostNameCache(defaults: defaults).name(for: "host-a"), "Genie")

        XCTAssertTrue(try start.run())

        XCTAssertThrowsError(try coordinator().custodyMembership()) {
            guard case RemoteRecoveryError.notCommitted = $0 else { return XCTFail("\($0)") }
        }
        XCTAssertThrowsError(try identity.remotePublicKeys(create: false))
        XCTAssertNoThrow(try identity.remotePublicKeys())
        XCTAssertEqual(try identity.hostPins(account: "account-a"), [:])
        XCTAssertEqual(AtemSessionJournal.persistent(at: receipts).snapshot, .init())
        XCTAssertNil(HostNameCache(defaults: defaults).name(for: "host-a"))
        for service in FreshStart.keychainServices where service != AtemIdentityKeychainStorage.service {
            XCTAssertNil(keychain.items[service], service)
        }
        for name in FreshStart.files {
            XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path), name)
        }
        for key in FreshStart.defaultsKeys + ["account-a", "account-b"].map({ AstationHubManager.shownRecoveryKidKey + $0 }) {
            XCTAssertNil(defaults.object(forKey: key), key)
        }
        assertKept()
        XCTAssertEqual(try marker.read(), Data("2".utf8))
    }

    func testAMarkedMacDeletesNothing() throws {
        try fillStores()
        try marker.write(Data("2".utf8))
        let items = keychain.items
        XCTAssertFalse(try start.run())
        XCTAssertEqual(keychain.items, items)
        XCTAssertEqual(keychain.emptied, [])
        for name in FreshStart.files {
            XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path), name)
        }
        XCTAssertEqual(HostNameCache(defaults: defaults).name(for: "host-a"), "Genie")
        assertKept()
    }

    func testANewMacIsMarkedAndItsListStaysOnTheNextLaunch() throws {
        XCTAssertTrue(try start.run())
        try fillStores()
        XCTAssertFalse(try start.run())
        XCTAssertEqual(HostNameCache(defaults: defaults).name(for: "host-a"), "Genie")
    }

    func testARefusedKeychainDeletesNothingAndTheNextLaunchTriesAgain() throws {
        try fillStores()
        let items = keychain.items
        keychain.refuses = FreshStart.keychainServices[0]
        XCTAssertThrowsError(try start.run())
        XCTAssertEqual(keychain.items, items)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("sessions.json").path))
        XCTAssertNil(try marker.read())
        keychain.refuses = nil
        XCTAssertTrue(try start.run())
        XCTAssertNil(keychain.items[FreshStart.keychainServices[0]])
    }
}
