import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// The Mac's writes as the relay's PostgreSQL suite replays them through the real
/// manager routes, then reads back as dev-1 (relay-server/src/credentials/tests/postgres.rs).
/// `ASTATION_WRITE_CRED_FIXTURE=1 swift test --filter RemoteCredentialRelayFixtureTests`
/// writes it again; otherwise the checked-in copy is replayed here against the shared core.
final class RemoteCredentialRelayFixtureTests: XCTestCase {
    private static let file = CredVectors.fixtures.appendingPathComponent("astation-writes-v1.json")

    private struct Read {
        let project: String?
        let name: String
        let value: String
    }

    private let reads = [
        Read(project: nil, name: "ANTHROPIC_API_KEY", value: "sk-ant-astation-2"),
        Read(project: CredVectors.project, name: "GITHUB_TOKEN", value: "ghp-astation"),
    ]

    func testTheRelayFixtureIsTheMacsWritesAndDev1ReadsThem() async throws {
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
        for read in fixture["reads"] as! [[String: Any]] {
            let project = read["project"] as? String
            XCTAssertEqual(try station.hostRead(project: project, name: read["name"] as! String), read["value"] as? String)
        }
        XCTAssertEqual((fixture["reads"] as! [[String: Any]]).count, reads.count)
    }

    /// Five writes and a late certificate: the first commit has no host to grant,
    /// the upload and a grants post follow, then a project scope, an update, a
    /// delete and a rotation with dev-1's new grant in the same commit.
    private func write() async throws {
        let (log, genesis, now) = try CredVectors.list()
        let station = CredMemoryStation(log: log)
        let storage = CredMemoryStorage()
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1",
            keyID: "mgr-1-key", station: station, storage: storage, membership: { log }, signing: CredTestSigner(), clock: { now })
        try await custodian.apply(.put(scope: .global, label: nil, name: "ANTHROPIC_API_KEY", value: "sk-ant-astation-1", hosts: ["dev-1"]))
        try await custodian.uploadCertificate(device: "dev-1", certificate: CredVectors.certificate(log: log))
        try await custodian.grantAccess()
        try await custodian.apply(.put(scope: .project(CredVectors.project), label: "github.com/Agora-Build/DialF",
            name: "GITHUB_TOKEN", value: "ghp-astation", hosts: ["dev-1"]))
        try await custodian.apply(.put(scope: .global, label: nil, name: "ANTHROPIC_API_KEY", value: "sk-ant-astation-2", hosts: []))
        try await custodian.apply(.put(scope: .global, label: nil, name: "OLD_TOKEN", value: "gone", hosts: []))
        try await custodian.apply(.delete(scope: .global, name: "OLD_TOKEN"))
        try storage.edit { keystore in
            for key in keystore.scopes.keys where keystore.scopes[key]!.project == nil { keystore.scopes[key]!.hosts.append("host-old") }
        }
        try await custodian.apply(.setHosts(scope: .global, hosts: ["dev-1"]))
        let fixture: [String: Any] = [
            "about": "Astation's credential writes (native-remote RemoteCredentialRelayFixtureTests) over credentials-v1.json's device list, signed by mgr-1: each step is a manager request in order; reads are what dev-1 then reads.",
            "genesis": genesis,
            "steps": station.locked { station.journal },
            "reads": try reads.map { read -> [String: Any] in
                let index = try XCTUnwrap(storage.keystore().index).key
                let scope = try credScopeHmac(indexKey: index, projectKey: read.project)
                return ["project": read.project ?? NSNull(), "name": read.name, "value": read.value, "scope_hmac": scope,
                        "name_hmac": try credNameHmac(indexKey: index, scopeHmac: scope, name: read.name)]
            },
        ]
        try JSONSerialization.data(withJSONObject: fixture, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            .write(to: Self.file)
    }
}
