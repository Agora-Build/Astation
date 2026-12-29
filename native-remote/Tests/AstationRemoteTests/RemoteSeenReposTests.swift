import XCTest
@testable import AstationRemote

final class RemoteSeenReposTests: XCTestCase {
    private let atem = "github.com/agora-build/atem", astation = "github.com/agora-build/astation"
    /// As Git spells them, and as Atem sends them.
    private let atemLabel = "github.com/Agora-Build/Atem", astationLabel = "github.com/Agora-Build/Astation"

    /// `workspace_list`'s answer, as Atem's host-work.md writes it.
    private func listing(_ repos: [String?], configured: [String] = []) -> [String: Any] {
        ["kind": "workspaces", "roots": ["~/Dev"], "repos": configured.map { ["repo": $0, "refs": ["main"]] as [String: Any] },
            "workspaces": repos.enumerated().map { index, repo in
                var workspace: [String: Any] = ["id": "ws-\(index)", "root": "~/Dev", "path": "folder\(index)", "state": "ready"]
                workspace["repo"] = repo
                return workspace
            }, "more": false]
    }

    func testAHostsListingSaysWhichReposItHas() {
        var seen = RemoteSeenRepos()
        seen.read(listing([atem, atemLabel, "local:scratch", nil]), from: "dev-1")
        seen.read(listing([astationLabel, atem], configured: ["github.com/Agora-Build/Vox"]), from: "dev-2")
        XCTAssertEqual(seen.names, [astation: astationLabel, atem: atemLabel], "of two spellings, the one with capitals")
        XCTAssertEqual(seen.repos, [astation, atem], "no folder without a remote, and no repo it only may clone")
        XCTAssertEqual(seen.hosts(with: atem, of: ["dev-2", "dev-1", "dev-3"]), ["dev-2", "dev-1"])
        XCTAssertEqual(seen.hosts(with: astation, of: ["dev-1"]), [])
        XCTAssertEqual(Set(seen.byHost.keys), ["dev-1", "dev-2"], "the hosts that answered")

        seen.read(listing([]), from: "dev-1")
        XCTAssertEqual(seen.hosts(with: atem, of: ["dev-1"]), [], "the newest listing counts")
        seen.read(["kind": "refused"], from: "dev-2")
        XCTAssertEqual(seen.hosts(with: atem, of: ["dev-2"]), ["dev-2"], "an answer that is no listing says nothing")
    }
}
