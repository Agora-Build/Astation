import Foundation
import Security
import XCTest
@testable import AstationRemote

/// Service, then account. Stands in for the phone's Keychain.
private final class MemoryKeychain {
    var items: [String: [String: Data]] = [:]
    var opened: Set<String> = []
    var locked = false
    var refusesToList = false
    var refusesToDelete: String?

    func list() throws -> [RemotePhoneFreshStart.Item] {
        if refusesToList { throw RemoteRecoveryStoreError.keychain(errSecInteractionNotAllowed) }
        return items.flatMap { service, accounts in accounts.keys.map { (service, $0) } }
    }
    func delete(_ item: RemotePhoneFreshStart.Item) throws {
        if item.account == refusesToDelete { throw RemoteRecoveryStoreError.keychain(errSecInteractionNotAllowed) }
        items[item.service]?[item.account] = nil
    }
}

private struct MemoryItem: RecoveryCheckpointBackend {
    let keychain: MemoryKeychain
    let name: String
    func read() throws -> Data? {
        if keychain.locked { throw RemoteRecoveryStoreError.keychain(errSecInteractionNotAllowed) }
        return keychain.items[RemoteRecoveryStore.keychainService]?[name]
    }
    func write(_ data: Data, creating: Bool) throws {
        guard try creating == (read() == nil) else { throw RemoteRecoveryStoreError.keychain(errSecDuplicateItem) }
        keychain.items[RemoteRecoveryStore.keychainService, default: [:]][name] = data
    }
}

@MainActor
final class RemotePhoneFreshStartTests: XCTestCase {
    private let keychain = MemoryKeychain()
    private let suite = "Astation.phone-fresh-start.\(UUID())"
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent("PhoneFreshStart-\(UUID())")
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private lazy var start = RemotePhoneFreshStart(items: keychain.list, delete: keychain.delete, defaults: defaults)

    private let issuer = "https://auth.example", station = "https://station.example", owner = "account-a"
    private let signIn = "build.agora.astation.mobile.oidc.v1"
    private let otherStation = "build.agora.astation.mobile.verifiers.v1|development"
    private let keptDefaults = [RemotePhoneName.defaultsKey, "mobile.environment", "mobile.station.development"]
    private let shownKeys = ["account-a", "account-b"].map { RemotePhoneFreshStart.shownRecoveryKidKey + $0 }

    override func setUp() async throws {
        let keychain = keychain
        RemoteRecoveryStore.testStorage = (directory, { name in
            keychain.opened.insert(name)
            return MemoryItem(keychain: keychain, name: name)
        })
    }

    override func tearDown() async throws {
        RemoteRecoveryStore.testStorage = nil
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
    }

    private var listItems: [String: Data] { keychain.items[RemoteRecoveryStore.keychainService] ?? [:] }
    private var identityName: String? { listItems.keys.first { $0.hasPrefix(RemotePhoneFreshStart.identity) } }

    private func identity() throws -> RemoteDevicePublicIdentity {
        let item = MemoryItem(keychain: keychain, name: try XCTUnwrap(keychain.opened.first { $0.hasPrefix("device-identity:") }))
        return try RemoteAppleDeviceIdentity(issuer: issuer, accountID: owner, crypto: SoftwareDeviceCryptography(),
            read: item.read, write: { try item.write($0, creating: item.read() == nil) }).publicIdentity
    }

    private func setupState() throws -> RemotePhoneEnrollment.SetupState {
        try RemotePhoneEnrollment.setupState(issuer: issuer, owner: owner, station: station)
    }

    /// What a phone of an earlier list holds, beside what isn't the list's. Each store is opened by the app's own code.
    private func fillStores() throws -> RemoteDevicePublicIdentity {
        let genesis = String(repeating: "a", count: 64), device = "phone-1"
        XCTAssertThrowsError(try RemoteAppleDeviceIdentity.loadExisting(issuer: issuer, accountID: owner)) // names its item
        let identity = try identity()
        _ = try setupState()
        for operation in ["phone-last-chat", "phone-launches", "phone-hosts"] {
            _ = try RemoteRecoveryStore(accountID: genesis, operation: operation)
        }
        _ = try RemoteRecoveryStore(journalScope: genesis, relatedOperation: "manager-authority-v2")
        _ = try RemoteRecoveryStore(custodyAccountID: owner, genesisHash: genesis, deviceID: device)
        _ = try RemoteRecoveryStore(chatReceiptsAccount: owner, genesisHash: genesis, deviceID: device)
        _ = try RemoteRecoveryStore(taskHistoryAccount: owner, genesisHash: genesis, deviceID: device)
        _ = try RemotePhoneCredentialKeychain(account: owner, genesis: genesis, device: device)
        _ = try RemotePhoneHostCertificates(account: owner, genesis: genesis, device: device)
        // Nothing of an earlier list is read, so it needn't be readable.
        for name in keychain.opened where !name.hasPrefix("device-identity:") && name != RemotePhoneFreshStart.marker {
            keychain.items[RemoteRecoveryStore.keychainService, default: [:]][name] = Data("an earlier list".utf8)
        }
        for service in [signIn, otherStation] { keychain.items[service] = ["development": Data("saved".utf8)] }
        for key in keptDefaults { defaults.set("saved", forKey: key) }
        for key in shownKeys { defaults.set("00000000", forKey: key) }
        HostNameCache(defaults: defaults).remember("Genie", for: "host-a")
        return identity
    }

    private func assertKept(_ expected: RemoteDevicePublicIdentity, line: UInt = #line) throws {
        XCTAssertEqual(try identity(), expected, line: line)
        XCTAssertEqual(keychain.items[signIn], ["development": Data("saved".utf8)], line: line)
        for key in keptDefaults { XCTAssertEqual(defaults.string(forKey: key), "saved", key, line: line) }
    }

    func testAPhoneOfAnEarlierListReadsAsNeverSetUpAndKeepsTheRest() throws {
        let identity = try fillStores()
        XCTAssertEqual(listItems.count, 11)
        XCTAssertThrowsError(try setupState())

        try start.run()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(try setupState(), .notEnrolled)
        XCTAssertEqual(Set(listItems.keys), [try XCTUnwrap(identityName), RemotePhoneFreshStart.marker])
        XCTAssertEqual(listItems[RemotePhoneFreshStart.marker], Data("2".utf8))
        XCTAssertEqual(keychain.items[otherStation], [:])
        XCTAssertNil(HostNameCache(defaults: defaults).name(for: "host-a"))
        for key in shownKeys { XCTAssertNil(defaults.object(forKey: key), key) }
        try assertKept(identity)
    }

    func testANewPhoneIsMarkedAndItsListStaysOnTheNextLaunch() throws {
        try start.run()
        let identity = try fillStores()
        let items = keychain.items
        try start.run()
        XCTAssertEqual(keychain.items, items)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(HostNameCache(defaults: defaults).name(for: "host-a"), "Genie")
        for key in shownKeys { XCTAssertEqual(defaults.string(forKey: key), "00000000", key) }
        try assertKept(identity)
    }

    func testAnUnreadableKeychainDeletesNothingAndTheNextLaunchTriesAgain() throws {
        let identity = try fillStores()
        let items = keychain.items
        keychain.locked = true
        XCTAssertThrowsError(try start.run())
        keychain.locked = false
        keychain.refusesToList = true
        XCTAssertThrowsError(try start.run())
        XCTAssertEqual(keychain.items, items)
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertEqual(HostNameCache(defaults: defaults).name(for: "host-a"), "Genie")
        keychain.refusesToList = false
        try start.run()
        XCTAssertEqual(try setupState(), .notEnrolled)
        try assertKept(identity)
    }

    func testALaunchThatStoppedPartWayIsFinishedByTheNext() throws {
        let identity = try fillStores()
        keychain.refusesToDelete = listItems.keys.first { $0.hasPrefix("phone-enrollment-v1:") }
        XCTAssertThrowsError(try start.run())
        XCTAssertNil(listItems[RemotePhoneFreshStart.marker])
        keychain.refusesToDelete = nil
        try start.run()
        XCTAssertEqual(Set(listItems.keys), [try XCTUnwrap(identityName), RemotePhoneFreshStart.marker])
        try assertKept(identity)
    }

    func testAnOlderMarkerStartsOver() throws {
        let identity = try fillStores()
        keychain.items[RemoteRecoveryStore.keychainService]?[RemotePhoneFreshStart.marker] = Data("1".utf8)
        try start.run()
        XCTAssertEqual(try setupState(), .notEnrolled)
        XCTAssertEqual(listItems[RemotePhoneFreshStart.marker], Data("2".utf8))
        try assertKept(identity)
    }
}
