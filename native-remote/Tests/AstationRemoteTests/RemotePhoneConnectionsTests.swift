import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// Agora.Build's Portal in memory: Agora Console with two projects. No request leaves the test.
private actor TestPortal: AccountOIDCHTTP {
    static let connections = "/api/v1/connections", projects = "/api/v1/connections/agora/projects"
    static let certificate = "/api/v1/connections/agora/certificate"
    static let connected = #"{"agora":{"ready":true,"connect":true,"connected":true,"name":"Test Lab"}}"#

    private var replies: [String: (body: String, status: Int)] = [
        connections: (connected, 200),
        projects: (#"""
            {"projects":[{"projectId":"p-dev","appId":"0123456789abcdef0123456789abcdef","name":"Astation dev","status":"active"},
             {"projectId":"p-play","appId":"fedcba9876543210fedcba9876543210","name":"Playground","status":"active"}]}
            """#, 200),
    ]
    /// Each project's App ID and certificate, by its Portal id. Playground has no certificate.
    private var keys: [String: (appID: String, certificate: String?)] = [
        "p-dev": ("0123456789abcdef0123456789abcdef", "00112233445566778899aabbccddeeff"),
        "p-play": ("fedcba9876543210fedcba9876543210", nil),
    ]
    private var certificateStatus = 200
    private(set) var paths: [String] = []
    /// The Portal ids of the projects whose certificate was asked for.
    private(set) var asked: [String] = []

    func set(_ path: String, _ body: String, _ status: Int = 200) { replies[path] = (body, status) }
    func certificate(_ project: String, _ certificate: String?) { keys[project]?.certificate = certificate }
    /// Agora Console has one project left, `p-dev`, under another App ID.
    func replaceDev(_ appID: String) {
        keys["p-dev"]?.appID = appID
        set(Self.projects, #"{"projects":[{"projectId":"p-dev","appId":"\#(appID)","name":"Astation dev","status":"active"}]}"#)
    }
    func certificates(status: Int) { certificateStatus = status }
    func forget() { paths = [] }

    func send(_ request: URLRequest) async throws -> (Data, Int) {
        let path = request.url!.path
        paths.append(path)
        guard path == Self.certificate else { return (Data(replies[path]!.body.utf8), replies[path]!.status) }
        let project = try JSONDecoder().decode([String: String].self, from: request.httpBody!)["projectId"]!
        asked.append(project)
        guard certificateStatus == 200 else { return (Data("{}".utf8), certificateStatus) }
        var reply: [String: Any] = ["projectId": project, "appId": keys[project]!.appID]
        reply["certificate"] = keys[project]!.certificate
        return (try JSONSerialization.data(withJSONObject: reply), 200)
    }
}

/// acct-1 of the pinned core's vectors, managed by mgr-1 with dev-1 its host, on a Station in memory.
final class RemotePhoneConnectionsTests: XCTestCase {
    private let dev = "0123456789abcdef0123456789abcdef", playground = "fedcba9876543210fedcba9876543210"
    private let onHost: [String: Any] = ["scope": "host", "id": "dev-1"]
    private let host = CredScope.host("dev-1")

    private var portal: TestPortal!
    private var station: CredMemoryStation!
    private var signer: CredTestSigner!
    private var store: RemoteCredentialStore!

    override func setUp() async throws {
        let (log, genesis, now) = try CredVectors.list()
        portal = TestPortal()
        station = CredMemoryStation(log: log)
        signer = CredTestSigner()
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1",
            keyID: signer.keyID, station: station, storage: CredMemoryStorage(), membership: { log }, signing: signer,
            clock: { now })
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        store = RemoteCredentialStore(custodian)
    }

    /// The page for one call, as the app makes it: Agora Console as the Portal gives it now.
    private func page() async throws -> RemotePhoneConnectionPage {
        try await RemotePhoneConnectionPage(PortalAgoraHTTP(origin: "https://portal.example", http: portal) { "portal-access" })
    }

    private var commits: Int { station.locked { station.commitBodies.count } }

    private func connections(_ answer: [String: Any]) throws -> [[String: Any]] {
        try XCTUnwrap(answer["connections"] as? [[String: Any]])
    }

    /// Agora Console's connection as the Flutter page sends it back: `ticked` are the items Atem sees, each for
    /// dev-1's agents, with `described` the first one's description.
    private func chosen(_ ticked: [String], described: String = "") async throws -> [String: Any] {
        let read = try await page().read(in: store)
        var connection = try XCTUnwrap(connections(read).first)
        var items = try XCTUnwrap(connection["items"] as? [[String: Any]])
        for index in items.indices where ticked.contains(items[index]["id"] as? String ?? "") {
            items[index]["places"] = [onHost]
            if items[index]["id"] as? String == ticked.first { items[index]["description"] = described }
        }
        connection["only"] = ticked
        connection["items"] = items
        return connection
    }

    /// What hosts read of the items ticked for dev-1, as the Flutter page sends it.
    private func names(_ refs: [String], described: String = "", default isDefault: String? = nil) -> [String: Any] {
        ["entries": refs.map { ["ref": $0, "description": $0 == refs.first ? described : "", "scopes": [onHost]] as [String: Any] },
            "defaults": isDefault.map { [["service": "Agora", "ref": $0]] } ?? []]
    }

    /// Astation dev ticked for dev-1's agents, saved on the first read.
    private func saveDev() async throws {
        try await page().save([try await chosen([dev], described: "Test calls")],
            names: names(["Agora:Astation dev"], described: "Test calls"), revision: "", in: store)
        await portal.forget()
    }

    private func key(_ appID: String, _ certificate: String?) -> CredContent {
        .connection(publicFields: [CredField(name: "app_id", value: appID)],
            secretFields: certificate.map { [CredField(name: "certificate", value: $0)] } ?? [], sessions: [])
    }

    func testAReadIsAgoraConsoleUnderTheMacsIdsInThePagesJSON() async throws {
        let read = try await page().read(in: store)
        // The channel's codec takes it as it is.
        XCTAssertTrue(JSONSerialization.isValidJSONObject(read))
        XCTAssertEqual(read["revision"] as? String, "", "nothing is saved yet")
        func item(_ id: String, _ name: String) -> [String: Any] {
            ["id": id, "name": name, "ref": "Agora:\(name)", "description": "", "places": [], "isDefault": false, "defaultIn": []]
        }
        XCTAssertEqual(try connections(read) as NSArray, [["id": "agora", "source": "Agora Console", "service": "Agora",
            "does": "", "only": [], "items": [item(dev, "Astation dev"), item(playground, "Playground")]] as [String: Any]])
        let paths = await portal.paths
        XCTAssertEqual(paths, [TestPortal.connections, TestPortal.projects], "nothing is saved, so no certificate is read")
        XCTAssertNil(station.directoryStatement, "a read writes nothing")
    }

    func testASaveIsOneCommitWithTheProjectsKeyFromThePortal() async throws {
        let connection = try await chosen([dev], described: "Test calls")
        try await page().save([connection], names: names(["Agora:Astation dev"], described: "Test calls", default: "Agora:Astation dev"),
            revision: "", in: store)
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(signer.summaries.count, 1, "one device check")
        let asked = await portal.asked
        XCTAssertEqual(asked, ["p-dev"], "the certificate is asked for by the Portal's project id")
        XCTAssertEqual(try station.hostRead(host, "Agora:Astation dev"), key(dev, "00112233445566778899aabbccddeeff"))

        let read = try await page().read(in: store)
        XCTAssertEqual(read["revision"] as? String, "1")
        let saved = try XCTUnwrap(connections(read).first)
        XCTAssertEqual(saved["only"] as? [String], [dev])
        let item = try XCTUnwrap((saved["items"] as? [[String: Any]])?.first)
        XCTAssertEqual(item["description"] as? String, "Test calls")
        XCTAssertEqual(item["places"] as? NSArray, [onHost])
        XCTAssertEqual(item["isDefault"] as? Bool, true)
    }

    func testAProjectWithNoCertificateHasAnEmptyOne() async throws {
        try await page().save([try await chosen([playground])], names: names(["Agora:Playground"]), revision: "", in: store)
        XCTAssertEqual(try station.hostRead(host, "Agora:Playground"), key(playground, nil))
    }

    /// The app reads this when it opens and every hour, so it only ever shows what is saved.
    func testWhatIsSavedIsShownWhileAgoraConsoleIsNotConnected() async throws {
        await portal.set(TestPortal.connections, #"{"agora":{"ready":true,"connect":true,"connected":false,"name":null}}"#)
        let nothing = try await page().read(in: store)
        XCTAssertEqual(nothing as NSDictionary, ["connections": [Any](), "revision": ""], "nothing is saved yet")
        await portal.set(TestPortal.connections, TestPortal.connected)
        try await saveDev()
        let saved = station.directoryStatement, signed = [signer.summaries.count, signer.signed, signer.routine]
        await portal.certificate("p-dev", "ffeeddccbbaa99887766554433221100")
        let reconnect = #"{"error":"reconnect","reconnect":true}"#
        let states: [(path: String, body: String, status: Int, calls: [String])] = [
            (TestPortal.connections, #"{"agora":{"ready":true,"connect":true,"connected":false,"name":null}}"#, 200, [TestPortal.connections]),
            (TestPortal.connections, #"{"agora":{"ready":true,"connect":true,"connected":true,"name":"Test Lab","reconnect":true}}"#, 200,
                [TestPortal.connections]),
            (TestPortal.connections, #"{"agora":{"ready":false,"connect":false,"connected":false,"name":null}}"#, 200,
                [TestPortal.connections]),
            (TestPortal.connections, reconnect, 401, [TestPortal.connections]),
            (TestPortal.projects, reconnect, 401, [TestPortal.connections, TestPortal.projects]),
        ]
        for state in states {
            await portal.set(TestPortal.connections, TestPortal.connected)
            await portal.set(state.path, state.body, state.status)
            let read = try await page().read(in: store)
            XCTAssertTrue(JSONSerialization.isValidJSONObject(read))
            XCTAssertEqual(read as NSDictionary, ["connections": [["id": "agora", "source": "Agora Console", "service": "Agora",
                "does": "", "needsSignIn": true, "only": ["Agora:Astation dev"], "items": [["id": "Agora:Astation dev",
                    "name": "Astation dev", "ref": "Agora:Astation dev", "description": "Test calls", "places": [onHost],
                    "isDefault": false, "defaultIn": [String]()] as [String: Any]]] as [String: Any]], "revision": ""], state.body)
            let paths = await portal.paths
            XCTAssertEqual(paths, state.calls, "no certificate is read")
            await portal.forget()
        }
        XCTAssertEqual(commits, 1, "what was saved stays")
        XCTAssertEqual(station.directoryStatement, saved)
        XCTAssertEqual([signer.summaries.count, signer.signed, signer.routine], signed, "nobody is asked, and nothing is signed")
        XCTAssertEqual(try station.hostRead(host, "Agora:Astation dev"), key(dev, "00112233445566778899aabbccddeeff"))
    }

    func testACertificateThatChangedIsSavedOnTheWayWithNobodyAsked() async throws {
        try await saveDev()
        // Nothing changed: the certificate is read, and nothing is written.
        var read = try await page().read(in: store)
        XCTAssertEqual(read["revision"] as? String, "1")
        XCTAssertEqual(commits, 1)
        var asked = await portal.asked
        XCTAssertEqual(asked, ["p-dev", "p-dev"], "once for the save, once for this read")

        await portal.certificate("p-dev", "ffeeddccbbaa99887766554433221100")
        read = try await page().read(in: store)
        XCTAssertEqual(read["revision"] as? String, "2", "the page is answered the read after the update")
        XCTAssertEqual(commits, 2)
        XCTAssertEqual(signer.summaries.count, 1, "only the save was confirmed")
        XCTAssertGreaterThan(signer.routine, 0)
        XCTAssertEqual(try station.hostRead(host, "Agora:Astation dev"), key(dev, "ffeeddccbbaa99887766554433221100"))
        XCTAssertEqual(try connections(read).first?["only"] as? [String], [dev], "who can use it doesn't change")

        // A certificate the Portal can't give now leaves the read as it is.
        await portal.certificates(status: 503)
        read = try await page().read(in: store)
        XCTAssertEqual(read["revision"] as? String, "2")
        XCTAssertEqual(commits, 2)
        asked = await portal.asked
        XCTAssertEqual(asked.count, 4)
    }

    func testAnUpdateTheOwnerWouldConfirmLeavesTheReadAsItIs() async throws {
        try await saveDev()
        // Another App ID under the same name is no new key from the service, so the core would ask the owner.
        await portal.replaceDev("0123456789abcdef0123456789abcdee")
        let read = try await page().read(in: store)
        XCTAssertEqual(read["revision"] as? String, "1")
        XCTAssertEqual(try connections(read).first?["only"] as? [String], ["0123456789abcdef0123456789abcdee"])
        XCTAssertEqual(signer.summaries.count, 1, "only the save was confirmed")
        XCTAssertEqual(commits, 1)
        XCTAssertEqual(try station.hostRead(host, "Agora:Astation dev"), key(dev, "00112233445566778899aabbccddeeff"))
    }

    func testASaveOnAnOldReadIsRefusedAsStale() async throws {
        try await saveDev()
        do {
            try await page().save([try await chosen([dev, playground])], names: names(["Agora:Astation dev", "Agora:Playground"]),
                revision: "", in: store)
            XCTFail("The connections changed since that read")
        } catch {
            XCTAssertEqual(error as? RemoteCredentialStoreError, .stale)
            XCTAssertEqual(RemotePhoneConnectionPage.failure(error).code, "stale")
        }
        XCTAssertEqual(commits, 1)
    }

    func testADeclinedCheckSavesNothingAndSaysSo() async throws {
        signer.cancel = true
        do {
            try await page().save([try await chosen([dev])], names: names(["Agora:Astation dev"]), revision: "", in: store)
            XCTFail("The owner declined")
        } catch {
            let failure = RemotePhoneConnectionPage.failure(error)
            XCTAssertEqual([failure.code, failure.message], ["account_error", "Authentication was cancelled. Nothing was changed."])
        }
        XCTAssertNil(station.directoryStatement)
    }

    func testAProjectAgoraConsoleNoLongerHasIsNotSaved() async throws {
        var connection = try await chosen([dev])
        var items = try XCTUnwrap(connection["items"] as? [[String: Any]])
        items[0]["id"] = "00000000000000000000000000000000"
        connection["items"] = items
        connection["only"] = ["00000000000000000000000000000000"]
        do {
            try await page().save([connection], names: names(["Agora:Astation dev"]), revision: "", in: store)
            XCTFail("Agora Console has no such project")
        } catch { XCTAssertEqual(error as? RemoteCredentialError, .notFound) }
        XCTAssertNil(station.directoryStatement)
        let asked = await portal.asked
        XCTAssertEqual(asked, [])
    }

    func testWhatThePageDidNotSendIsRefused() async throws {
        let connection = try await chosen([dev]), list = names(["Agora:Astation dev"])
        var unnamed = connection
        unnamed["service"] = nil
        let sent: [(connections: Any?, names: Any?, revision: Any?)] = [
            (nil, list, ""), ([connection], nil, ""), ([connection], list, nil), ([connection], list, 1),
            (connection, list, ""), ([unnamed], list, ""), ([connection], ["entries": []], ""),
        ]
        for bad in sent {
            do {
                try await page().save(bad.connections, names: bad.names, revision: bad.revision, in: store)
                XCTFail("Not a save the page makes")
            } catch { XCTAssertEqual(error as? RemoteChannelError, .invalidInput) }
        }
        XCTAssertNil(station.directoryStatement)
    }

    func testFailuresCarryTheCodesThePageKnows() {
        func failure(_ error: Error) -> [String] {
            let failure = RemotePhoneConnectionPage.failure(error)
            return [failure.code, failure.message]
        }
        XCTAssertEqual(RemotePhoneConnectionPage.needsConsent.code, "needs_consent")
        XCTAssertEqual(RemotePhoneConnectionPage.needsConsent.message,
            "Allow Astation to read your Agora projects and their certificates in Agora.Build Portal.")
        XCTAssertEqual(failure(PortalAgoraError.connectAgora),
            ["account_error", "Connect or reconnect Agora Console through Agora.Build, then try again."])
        XCTAssertEqual(failure(PortalAgoraError.signInRequired),
            ["account_error", "Sign in to Agora.Build again."])
        XCTAssertEqual(failure(PortalAgoraError.unavailable),
            ["account_error", "Agora projects are unavailable. Check your Agora.Build connection and try again."])
        for refused in [PortalAgoraError.permission, .invalidResponse] {
            XCTAssertEqual(failure(refused).first, "account_error")
            XCTAssertFalse(failure(refused)[1].contains("PortalAgoraError"), "a sentence, not the error's name")
        }
        // The rest read as on the Credentials page.
        XCTAssertEqual(failure(AccountLoginError.changed), ["context_changed", "Open the page again."])
        XCTAssertEqual(failure(RemoteCredentialError.waitingForKeys(signer: "manager-a")), ["account_error",
            "This device is waiting for the credential keys from another manager of this account. Nothing was changed."])
    }

    func testAPortalThatDoesNotAnswerFailsTheRead() async throws {
        await portal.set(TestPortal.connections, "{}", 503)
        do {
            _ = try await page()
            XCTFail("The Portal didn't answer")
        } catch { XCTAssertEqual(error as? PortalAgoraError, .unavailable) }
    }
}
