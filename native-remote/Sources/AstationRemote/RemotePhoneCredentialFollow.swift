import AtemClient
import Foundation

/// How the credentials follow the device-list entries one change on this phone signs (Atem's credentials.md, "Scopes
/// and keys"): the owner's answer both share, and whether a credentials change was `missed`. The entries stand either
/// way, so nothing here fails them.
@MainActor
public final class RemotePhoneCredentialFollow {
    public nonisolated static let unchanged = "The credentials weren’t changed. Open Credentials to finish."

    /// What the page that made the change says when its credentials weren't changed.
    public struct Unchanged: LocalizedError {
        let change: String
        public var errorDescription: String? { change + " " + RemotePhoneCredentialFollow.unchanged }
    }

    /// The change whose credentials are being changed. Only what is signed for it goes under its answer, not a save of
    /// the Credentials page made meanwhile.
    @TaskLocal static var running: RemotePhoneCredentialFollow?

    public private(set) var missed = false
    let current: () -> Bool
    private(set) var confirmed: HostClock?
    private var landed: [AppendRequest] = []

    /// `current`: whether what the change was made for still holds.
    public init(current: @escaping () -> Bool) { self.current = current }

    /// Throws `Unchanged` for `change`, a sentence, when it was `missed`.
    public func check(_ change: String) throws {
        if missed { throw Unchanged(change: change) }
    }

    /// The owner's answer an entry was signed under.
    func confirmed(at time: HostClock) { confirmed = time }

    /// `entry` is on the list, and the credentials follow it. `log`: a list before or after it.
    func landed(_ entry: AppendRequest, _ decision: RemotePhoneMemberDecision, in log: MembershipLog) {
        switch decision {
        case .removeHost, .project: landed.append(entry)
        default: if decision.managerLeaving(log) != nil { landed.append(entry) }
        }
    }

    func takeLanded() -> [AppendRequest] {
        defer { landed = [] }
        return landed
    }

    /// That answer again while it `covers`; after that the owner is asked with `summary`.
    func confirm(_ summary: String, now: () -> HostClock, ask: (String) async -> Bool) async -> Bool {
        guard current() else { return false }
        if let confirmed, RemotePhoneDecisionPublisher.covers(confirmed, now: now()) { return true }
        guard await ask(summary) else { return false }
        confirmed = now()
        return true
    }

    /// Makes `change`; a failure leaves it `missed`.
    func attempt(_ change: () async throws -> Void) async {
        do { try await change() } catch { missed = true }
    }

    /// Who holds which key: `log`'s hosts, and its live projects with the repos `read` opens. A document that isn't
    /// there or can't be read fails it: it never counts as no repos.
    static func view(_ log: MembershipLog, read: (_ project: String, _ reposHash: String) async throws -> [String]?) async throws
        -> CredListView {
        var projects: [CredLiveProject] = []
        for project in log.projects() {
            var repos: [String] = []
            if let hash = project.reposHash {
                guard let held = try await read(project.id, hash) else { throw RemoteProjectReposError.refused(404) }
                repos = held
            }
            projects.append(CredLiveProject(projectId: project.id, hosts: project.hosts, repos: repos))
        }
        return CredListView(hosts: RemoteCredentialHostCheck.hosts(log), projects: projects)
    }
}
