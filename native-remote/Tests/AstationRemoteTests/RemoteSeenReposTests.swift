import XCTest
@testable import AstationRemote

final class RemoteSeenReposTests: XCTestCase {
    private let atem = "github.com/agora-build/atem", astation = "github.com/agora-build/astation"

    /// `workspace_list`'s answer, as Atem's host-work.md writes it.
    private func listing(_ projects: [String?], configured: [String] = []) -> [String: Any] {
        ["kind": "workspaces", "roots": ["~/Dev"], "repos": configured.map { ["repo": $0, "refs": ["main"]] as [String: Any] },
            "workspaces": projects.enumerated().map { index, project in
                var workspace: [String: Any] = ["id": "ws-\(index)", "root": "~/Dev", "path": "folder\(index)", "state": "ready"]
                workspace["project"] = project
                return workspace
            }, "more": false]
    }

    func testAHostsListingSaysWhichReposItHas() {
        var seen = RemoteSeenRepos()
        seen.read(listing([atem, atem, "local:scratch", nil]), from: "dev-1")
        seen.read(listing([astation, atem], configured: ["github.com/agora-build/vox"]), from: "dev-2")
        XCTAssertEqual(seen.repos, [astation, atem], "no folder without a remote, and no repo it only may clone")
        XCTAssertEqual(seen.hosts(with: atem, of: ["dev-2", "dev-1", "dev-3"]), ["dev-2", "dev-1"])
        XCTAssertEqual(seen.hosts(with: astation, of: ["dev-1"]), [])
        XCTAssertEqual(Set(seen.byHost.keys), ["dev-1", "dev-2"], "the hosts that answered")

        seen.read(listing([]), from: "dev-1")
        XCTAssertEqual(seen.hosts(with: atem, of: ["dev-1"]), [], "the newest listing counts")
        seen.read(["kind": "refused"], from: "dev-2")
        XCTAssertEqual(seen.hosts(with: atem, of: ["dev-2"]), ["dev-2"], "an answer that is no listing says nothing")
    }

    func testTheDirectoryNamesReposWithoutTheirHosts() {
        var seen = RemoteSeenRepos()
        seen.named = [astation]
        seen.read(listing([atem]), from: "dev-1")
        XCTAssertEqual(seen.repos, [astation, atem])
        XCTAssertEqual(seen.hosts(with: astation, of: ["dev-1"]), [])
    }
}
