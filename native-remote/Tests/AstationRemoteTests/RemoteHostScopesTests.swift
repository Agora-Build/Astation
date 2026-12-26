import AtemClient
import XCTest
@testable import AstationRemote

final class RemoteHostScopesTests: XCTestCase {
    private let atem = "github.com/agora-build/atem", astation = "github.com/agora-build/astation"
    private let everywhere = RemoteConnectionPlace(scope: "global", id: nil), onHost = RemoteConnectionPlace(scope: "host", id: "dev-1")
    private func inProject(_ id: String) -> RemoteConnectionPlace { .init(scope: "project", id: id) }
    private func inRepo(_ key: String) -> RemoteConnectionPlace { .init(scope: "repo", id: key) }

    private func value(_ name: String, _ scope: RemoteConnectionPlace) -> RemoteScopedItem {
        RemoteScopedItem(id: name + scope.scope, kind: .credential, name: name, scope: scope)
    }

    func testAHostReadsItsReposThenItsProjectsThenItselfThenGlobal() {
        XCTAssertEqual(RemoteConnectionPlace.read(by: "dev-1", projects: ["web"], repos: [atem]),
            [inRepo(atem), inProject("web"), onHost, everywhere])
        XCTAssertEqual(RemoteConnectionPlace.read(by: "dev-1", projects: [], repos: []), [onHost, everywhere])
    }

    func testANewSessionLooksInItsFoldersRepoAndItsProject() {
        let projects = [(id: "web", repos: [astation]), (id: "cli", repos: [atem]), (id: "all", repos: [atem])]
        func session(_ repo: String?, _ project: String?) -> [RemoteConnectionPlace] {
            RemoteConnectionPlace.session(on: "dev-1", repo: repo, project: project, projects: projects)
        }
        XCTAssertEqual(session(astation, nil), [inRepo(astation), inProject("web"), onHost, everywhere], "the project that holds it")
        XCTAssertEqual(session(atem, "cli"), [inRepo(atem), inProject("cli"), onHost, everywhere])
        XCTAssertEqual(session(atem, nil), [inRepo(atem), onHost, everywhere], "two hold it, so one has to be picked")
        XCTAssertEqual(session("github.com/agora-build/vox", nil), [onHost, everywhere], "no project brings the repo here")
        XCTAssertEqual(session(nil, "web"), [inProject("web"), onHost, everywhere])
    }

    func testTheFirstScopeThatHoldsAKeyIsWhereAnAgentsKeyComesFrom() {
        let places = [inRepo(atem), inProject("web"), onHost, everywhere]
        func scope(_ credentials: [RemoteScopedItem], codex: Bool = false) -> RemoteConnectionPlace? {
            RemoteScopedItem.signInKey(codex: codex, in: places, of: credentials)?.scope
        }
        let global = value("ANTHROPIC_API_KEY", everywhere), project = value("anthropic_api_key", inProject("web"))
        XCTAssertEqual(scope([global]), everywhere)
        XCTAssertEqual(scope([global, project]), inProject("web"), "the closest wins, in any case of its letters")
        XCTAssertEqual(scope([global, value("ANTHROPIC_API_KEY", inProject("cli"))]), everywhere, "another project's isn't read")
        XCTAssertEqual(scope([global, value("NPM_TOKEN", inRepo(atem))]), everywhere)
        XCTAssertEqual(scope([value("ANTHROPIC_AUTH_TOKEN", onHost)]), onHost)
        XCTAssertNil(scope([]))
        // Atem never takes one scope's base URL with another's key, nor picks between two keys.
        XCTAssertNil(scope([global, value("ANTHROPIC_BASE_URL", onHost)]))
        XCTAssertNil(scope([global, value("ANTHROPIC_API_KEY", onHost), value("ANTHROPIC_AUTH_TOKEN", onHost)]))

        let openAI = value("OPENAI_API_KEY", onHost)
        XCTAssertEqual(scope([global, openAI], codex: true), onHost)
        XCTAssertEqual(scope([global, openAI]), everywhere)
    }

    func testAHostsMachineProofIsNamed() {
        func proof(_ kind: String) -> String { MachineInfo(kind: kind, key: nil, value: nil).proof }
        XCTAssertEqual(["secure_enclave", "tpm2", "fingerprint"].map(proof), ["Secure Enclave", "TPM", "Fingerprint (weaker)"])
    }

    func testThePairingIsTheNewestAddHostsSigner() throws {
        func entry(_ body: [String: Any]) throws -> String {
            let json = try JSONSerialization.data(withJSONObject: ["body": body, "sig": String(repeating: "A", count: 86)])
            return String(decoding: json, as: UTF8.self)
        }
        func addHost(_ host: String, by signer: String) throws -> String {
            try entry(["type": "atem-membership-entry", "v": 1, "account_id": "account-a", "seq": 2,
                "prev_hash": String(repeating: "0", count: 64), "action": "add_host", "signer": signer, "signed_at": 1,
                "host": ["host_id": host, "host_trust_gen": 1, "host_key": ["alg": "ed25519", "pub": "AA"]]])
        }
        let entries = try [addHost("truck", by: "mac"), addHost("genie", by: "mac"), addHost("genie", by: "phone"),
            entry(["type": "atem-membership-entry", "v": 1, "action": "remove_host", "signer": "mac",
                "host_id": "truck"]), "not json"]
        XCTAssertEqual(HostPairing.signers(entries: entries), ["truck": "mac", "genie": "phone"],
            "a host re-paired on another device counts as paired there")
    }
}
