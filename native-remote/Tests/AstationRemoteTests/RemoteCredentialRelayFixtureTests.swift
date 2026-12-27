import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// Astation's writes as the relay's PostgreSQL suite replays them through the real
/// manager routes, then reads back as dev-1 (relay-server/src/credentials/tests/postgres.rs).
/// `ASTATION_WRITE_CRED_FIXTURE=1 swift test --filter RemoteCredentialRelayFixtureTests`
/// writes it again; otherwise the checked-in copy is replayed here against the shared core.
final class RemoteCredentialRelayFixtureTests: XCTestCase {
    private static let file = CredVectors.relayFixtures.appendingPathComponent("astation-writes-v1.json")

    /// A named value dev-1 reads: in global, or in the repo scope of `project` (a repo key).
    private struct Read {
        let project: String?
        let name: String
        let value: String
    }

    private let reads = [
        Read(project: nil, name: "ANTHROPIC_API_KEY", value: "sk-ant-astation-2"),
        Read(project: CredVectors.repo.id, name: "GITHUB_TOKEN", value: "ghp-astation"),
    ]

    func testTheRelayFixtureIsAstationsWritesAndDev1ReadsThem() async throws {
        if ProcessInfo.processInfo.environment["ASTATION_WRITE_CRED_FIXTURE"] == "1" {
            try await write()
        }
        let fixture = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: Self.file)) as? [String: Any])
        let (log, genesis, _) = try CredVectors.list()
        XCTAssertEqual(fixture["genesis"] as? String, genesis)
        let station = CredMemoryStation(log: log)
        for step in fixture["steps"] as! [[String: Any]] {
            let body = try JSONSerialization.data(withJSONObject: step.first { $0.key != "device" }!.value)
            if let commit = step["commit"] {
                _ = try await station.commit(genesis: genesis, body: JSONSerialization.data(withJSONObject: commit))
            } else if step["grants"] != nil {
                try await station.grants(genesis: genesis, body: body)
            } else {
                try await station.putDevice(genesis: genesis, device: step["device"] as! String, body: body)
            }
        }
        // dev-1 ends with grants at the current kids only: the index key, global's and the repo's.
        XCTAssertEqual(station.locked { station.grants.count }, 3)
        for read in fixture["reads"] as! [[String: Any]] {
            let scope = (read["project"] as? String).map(CredScope.repo) ?? .global
            XCTAssertEqual(try station.hostValue(read["name"] as! String, in: scope), read["value"] as? String)
        }
        XCTAssertEqual((fixture["reads"] as! [[String: Any]]).count, reads.count)
        let connection = try station.hostRead(CredVectors.repo, "OpenRouter:work")
        XCTAssertEqual(connection, Self.openRouter(key: "sk-or-astation-2"))
        XCTAssertEqual(try station.hostRead(.global, "OpenRouter:work"), connection)
    }

    private static func openRouter(key: String) -> CredContent {
        .connection(publicFields: [CredField(name: "base_url", value: "https://openrouter.ai/api/v1")],
            secretFields: [CredField(name: "api_key", value: key)], sessions: [])
    }

    /// The first commit has no host to grant; the certificate and a grants post follow. Then a
    /// repo scope, a connection in two scopes, its new key from the service (routine), an update,
    /// a delete, a connection ticked as a whole (routine) and a new repo key with dev-1's grant
    /// in the same commit. dev-1 is in a project that holds the repo.
    private func write() async throws {
        let (log, genesis, now) = try CredVectors.list()
        let station = CredMemoryStation(log: log)
        let storage = CredMemoryStorage()
        let view = CredListView(hosts: ["dev-1"], projects: [CredLiveProject(projectId: CredVectors.projectID, hosts: ["dev-1"],
            repos: [CredVectors.repo.id!])])
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1",
            keyID: "mgr-1-key", station: station, storage: storage, membership: { log }, listView: { _ in view },
            signing: CredTestSigner(), clock: { now })
        try await custodian.save("ANTHROPIC_API_KEY", "sk-ant-astation-1")
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        try await custodian.grant()
        try await custodian.save("GITHUB_TOKEN", "ghp-astation", in: CredVectors.repo)
        try await custodian.connect("OpenRouter:work", Self.openRouter(key: "sk-or-astation-1"), in: [.global, CredVectors.repo])
        try await custodian.connect("OpenRouter:work", Self.openRouter(key: "sk-or-astation-2"), in: [.global, CredVectors.repo])
        try await custodian.save("ANTHROPIC_API_KEY", "sk-ant-astation-2")
        try await custodian.save("OLD_TOKEN", "gone")
        try await custodian.remove("OLD_TOKEN")
        var list = try await custodian.names()
        list.entries.append(CredListEntry(reference: "Agora:Astation dev", service: nil, description: "Test calls for Astation", scopes: []))
        try await custodian.apply([.names(list)])
        try await custodian.apply([.newKey(CredVectors.repo)])
        let fixture: [String: Any] = [
            "about": "Astation's credential writes (native-remote RemoteCredentialRelayFixtureTests) over credentials-v1.json's device list, signed by mgr-1 and built by the core's commit builder: each step is a manager request in order; reads are the named values dev-1 then reads (project: the repo key of a repo scope, null for global; value: the named value itself).",
            "genesis": genesis,
            "steps": station.locked { station.journal },
            "reads": try reads.map { read -> [String: Any] in
                let index = try XCTUnwrap(storage.keystore().index).key
                let scope = try credScopeHmac(indexKey: index, scope: read.project.map(CredScope.repo) ?? .global)
                return ["project": read.project ?? NSNull(), "name": read.name, "value": read.value, "scope_hmac": scope,
                        "name_hmac": try credNameHmac(indexKey: index, scopeHmac: scope, reference: read.name)]
            },
        ]
        try JSONSerialization.data(withJSONObject: fixture, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            .write(to: Self.file)
    }
}
