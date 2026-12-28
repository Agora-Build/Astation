import AtemClient
import Foundation

/// The phone's Projects page, answered from the verified device list in the page's own JSON. A project is one
/// signed `project_set`; its repos are its sealed document on the Station (designs/projects §2, §7).
@MainActor
public enum RemotePhoneProjectPage {
    /// A save based on a read the list has moved on from.
    public struct Stale: Error {}

    /// `accountProjects`: `{projects: [...], keys, repos, names, revision}`. `keys` are the hosts whose messaging key
    /// is on the list and `revision` is the list's head. `repos` opens the document a project names. The page's own
    /// `repos` are the keys of the ones `labels` gives, the account's repo directory's. `names` are the repos of both as
    /// Git spells them, by key.
    ///
    /// A device that isn't a manager isn't given an account key made after it joined. A project whose repos need one
    /// comes with null for them there; such a device saves nothing.
    static func read(_ log: MembershipLog, manages: Bool, labels: () async -> [String: String],
        repos: (_ project: String, _ reposHash: String) async throws -> [String: String]) async throws -> [String: Any] {
        let seen = await labels()
        var projects: [[String: Any]] = [], names = seen
        for project in log.projects().sorted(by: { ($0.name, $0.id) < ($1.name, $1.id) }) {
            var listed: Any = [String]()
            if let hash = project.reposHash {
                do {
                    let named = try await repos(project.id, hash)
                    names.merge(named, uniquingKeysWith: RemoteProjectRepo.spelling)
                    listed = named.keys.sorted()
                } catch RemoteProjectReposError.missingKey where !manages { listed = NSNull() }
            }
            projects.append(["id": project.id, "name": project.name, "address": project.address, "hosts": project.hosts,
                "messaging": project.messaging, "repos": listed])
        }
        let keys = try RemotePhoneEnrollment.hosts(in: log).map(\.atem_device_id)
            .filter { RemoteMessagingProjectChange.eligible($0, in: log) }.sorted()
        return ["projects": projects, "keys": keys, "repos": seen.keys.sorted(), "names": names, "revision": log.head().hash]
    }

    /// `setAccountProject`'s `project`, as the page sends it: the entry's project without its `repos_hash`, and
    /// its repos as Git spells them. The list sorts a project's hosts; every other rule is the core's, when the entry is drafted.
    static func project(_ value: Any?) throws -> (project: ProjectInfo, repos: [String]) {
        guard let fields = value as? [String: Any],
              Set(fields.keys) == ["id", "name", "address", "hosts", "messaging", "repos"],
              let id = fields["id"] as? String, let name = fields["name"] as? String,
              let address = fields["address"] as? String, let hosts = fields["hosts"] as? [String],
              let messaging = fields["messaging"] as? NSNumber, CFGetTypeID(messaging) == CFBooleanGetTypeID(),
              let repos = fields["repos"] as? [String] else { throw RemoteChannelError.invalidInput }
        return (ProjectInfo(id: id, name: name, address: address, hosts: hosts.sorted(), messaging: messaging.boolValue,
            reposHash: nil), repos)
    }

    /// One save (designs/projects §4.1), based on the page's read at `revision`. `hostKey` asks a host for its
    /// messaging key and signs its `host_enc_key` at the head given; `document` gives the `repos_hash` of the
    /// project's repos; `set` signs the `project_set` at the head given. `membership` is the refreshed list.
    static func save(_ project: ProjectInfo, repos: [String], revision: String,
        membership: () async throws -> MembershipLog, hostKey: (_ host: String, _ head: String) async throws -> Void,
        document: (ProjectInfo, MembershipLog) async throws -> String,
        set: (ProjectInfo, _ head: String) async throws -> Void) async throws {
        var log = try await membership()
        guard log.head().hash == revision else { throw Stale() }
        // Hosts message each other only with their keys on the list, so the ones still missing go first.
        let missing = project.messaging ? project.hosts.filter { !RemoteMessagingProjectChange.eligible($0, in: log) } : []
        for host in missing {
            let head = log.head()
            try await hostKey(host, head.hash)
            log = try await membership()
            // Another device's change landed in between: the page's read is old now.
            guard log.head().seq == head.seq + 1 else { throw Stale() }
        }
        var project = project
        if !repos.isEmpty { project.reposHash = try await document(project, log) }
        try await set(project, log.head().hash)
    }

    /// The `repos_hash` a save signs: a new document's, from `store`. `signed` is a project change this phone
    /// signed at this head whose append was lost. When it is this same save, its entry goes again as signed, so
    /// its document, stored then and opened by `read`, is named again: a new one would have another salt.
    static func reposHash(_ project: ProjectInfo, repos: [String], signed: RemoteMessagingProjectChange?,
        read: (String) async throws -> [String: String]?, store: () async throws -> String) async throws -> String {
        if case .set(let saved) = signed, let hash = saved.reposHash {
            var same = project
            same.reposHash = hash
            if saved == same, let stored = try await read(hash), Set(stored.values) == Set(repos) { return hash }
        }
        return try await store()
    }

    /// A read or a save that didn't go through, for the Flutter bridge: the page shows the message, and reads
    /// again on `stale`.
    public nonisolated static func failure(_ error: Error) -> (code: String, message: String) {
        switch error {
        case is Stale: return ("stale", "This changed on another device. Check it and try again.")
        case is RemotePhoneCredentialFollow.Unchanged: return ("credentials_unchanged", error.localizedDescription)
        case AccountLoginError.changed: return ("context_changed", "Open the page again.")
        case RemoteRecoveryError.busy: return ("account_error", "Another change is in progress. Try again in a moment.")
        case RemoteRecoveryError.requiresReview:
            return ("account_error", "The device list didn’t take this change. Open the group again and try once more.")
        // The owner declined the check that lets this phone reach the hosts.
        case is RemoteOwnerAuthenticationError:
            return ("account_error", RemoteRecoveryError.confirmationRequired.localizedDescription)
        case RemoteChannelError.staleLink, RemoteChannelError.notReady, RemoteChannelError.deadlineExceeded:
            return ("account_error", "A host didn’t answer. Check that it’s online, then try again.")
        default: return ("account_error", error.localizedDescription)
        }
    }
}
