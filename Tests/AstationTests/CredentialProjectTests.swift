import XCTest
@testable import Menubar

final class CredentialProjectTests: XCTestCase {
    func testGitRemotesNormalizeToOneProjectKey() throws {
        XCTAssertEqual(try CredentialProject.project("ssh://git@github.com/Owner/Repo.git"), "github.com/owner/repo")
        XCTAssertEqual(try CredentialProject.project("git@github.com:Owner/Repo.git"), "github.com/owner/repo")
        XCTAssertEqual(try CredentialProject.project("https://user:password@example.com/owner/repo.git"), "example.com/owner/repo")
        XCTAssertEqual(try CredentialProject.projectLabel("https://github.com/Agora-Build/Atem.GIT"), "github.com/Agora-Build/Atem")
        XCTAssertNil(try CredentialProject.project(nil))
    }

    func testAmbiguousProjectsAreRejected() {
        for project in ["dialf", "github.com/owner/../repo", "github.com//repo", "host/repo", "https://github.com",
                        "file:///tmp/repo", "github.com/a/b?token=example"] {
            XCTAssertThrowsError(try CredentialProject.project(project), project)
        }
    }

    func testLabelsKeepOneSpellingPerProject() {
        XCTAssertEqual(CredentialProject.projectLabels(["github.com/org/repo", "github.com/Org/Repo", "bad"]), ["github.com/Org/Repo"])
    }
}
