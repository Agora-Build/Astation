import XCTest
@testable import AstationRemote

final class RemoteProjectRepoTests: XCTestCase {
    private let astation = "github.com/agora-build/astation", atem = "github.com/agora-build/atem"

    func testARepoKeyIsWhatTheSharedCoreMakesOfARemote() {
        XCTAssertEqual(RemoteProjectRepo.key("git@github.com:Agora-Build/Atem.git"), atem, "the contract's example")
        XCTAssertEqual(RemoteProjectRepo.key(" https://github.com/Agora-Build/Astation.git "), astation)
        XCTAssertEqual(RemoteProjectRepo.key("github.com/agora-build/astation"), astation, "typed with no scheme")
        XCTAssertEqual(RemoteProjectRepo.key("git@github.com:org/repo"), "github.com/org/repo", "an scp-style remote")
        XCTAssertEqual(RemoteProjectRepo.key("ssh://git@github.com:2222/Org/Repo.git"), "github.com/org/repo", "no port")
        XCTAssertEqual(RemoteProjectRepo.key("https://git.example.com:8443/Team/Tool/"), "git.example.com/team/tool",
            "no port and no slash at the end")
        XCTAssertEqual(RemoteProjectRepo.key("https://github.com/org/repo.git/"), "github.com/org/repo")
        XCTAssertEqual(RemoteProjectRepo.key("github.com/org/repo.git/"), "github.com/org/repo")
        XCTAssertEqual(RemoteProjectRepo.key("http://git.example.com/Team/Tool"), "git.example.com/team/tool")
        XCTAssertEqual(RemoteProjectRepo.key(astation), astation, "a key stays as it is")
        for nonsense in ["not a remote", "  ", "https://", "x", "github.com", "github.com/org/re po"] {
            XCTAssertNil(RemoteProjectRepo.key(nonsense), nonsense)
        }
        XCTAssertNil(RemoteProjectRepo.key("local:astation"), "a folder with no remote is no project repo")
        XCTAssertNil(RemoteProjectRepo.key(" Local:astation"))
    }

    func testARepoSpelledTwoWaysHasOneNameByItsKey() {
        XCTAssertEqual(RemoteProjectRepo.names([atem, "github.com/Agora-Build/Astation", "github.com/Agora-Build/Atem"]),
            [astation: "github.com/Agora-Build/Astation", atem: "github.com/Agora-Build/Atem"])
        // The core puts only A to Z in lowercase.
        let accented = "git.example.com/ÉQUIPE/Tool"
        XCTAssertEqual(RemoteProjectRepo.names([accented]), [RemoteProjectRepo.key(accented) ?? "": accented])
    }

    func testCredentialsInARemoteNeverReachTheKey() {
        XCTAssertEqual(RemoteProjectRepo.key("https://user:TOKEN@github.com/Org/Repo.git"), "github.com/org/repo")
        XCTAssertNil(RemoteProjectRepo.key("user:TOKEN@github.com/org/repo.git"),
            "with no scheme the core reads an scp remote, and its key would hold the token")
        XCTAssertNil(RemoteProjectRepo.key("us er:TOKEN@github.com/org/repo.git"), "nor is it read again as an https remote")
    }

    func testAKeyTheCoreCouldNotPlaceIsRefused() {
        XCTAssertNil(RemoteProjectRepo.key("https://github.com/org/repo.git?x=1#frag"))
        XCTAssertNil(RemoteProjectRepo.key("file:///Users/someone/repo"))
        XCTAssertNil(RemoteProjectRepo.key("user:secret@github.com/org/repo.git"))
        XCTAssertEqual(RemoteProjectRepo.key("https://github.com:443/org/repo/"), "github.com/org/repo")
    }

    /// The remotes the phones' Dart tests give their gateway.
    func testThePhonesRemotesGiveTheSameKeys() {
        for remote in ["git@github.com:Agora-Build/Atem.git", "https://GitHub.com/Agora-Build/Atem.git",
            "https://owner:hunter2@github.com/Agora-Build/Atem.git", "ssh://git@github.com:22/Agora-Build/Atem.git",
            "https://github.com:443/agora-build/atem", "github.com/agora-build/atem/", "github.com/agora-build/atem.git/",
            "github.com/agora-build/atem.git/.git//"] {
            XCTAssertEqual(RemoteProjectRepo.key(remote), atem, remote)
        }
        for remote in ["", "atem", "github.com", "github.com/", "not a repo", "github.com/agora build/atem",
            "github.com/agora-build/\u{200B}atem", "local:0f3a", "Local:0f3a/atem", "https://",
            "https://github.com:atem/agora-build", "https://github.com/agora-build/atem?x=1#frag",
            "github.com/agora-build/atem@v1"] {
            XCTAssertNil(RemoteProjectRepo.key(remote), remote)
        }
        // Their test gateway refuses white space at the ends, which the rule trims as the screens do before asking.
        XCTAssertEqual(RemoteProjectRepo.key("github.com/agora-build/atem\n"), atem)
    }
}
