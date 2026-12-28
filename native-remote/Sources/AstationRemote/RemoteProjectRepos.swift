import AtemClient
import Foundation

public enum RemoteProjectReposError: Error, Equatable, LocalizedError {
    case insecureURL, unauthorized, invalidResponse, unavailable
    /// The copy is sealed under an account key the caller doesn't hold: its kid.
    case missingKey(String)
    /// The Station's 4xx, with its HTTP status.
    case refused(Int)

    public var errorDescription: String? {
        switch self {
        case .insecureURL: return "The Station address must use HTTPS."
        case .unauthorized: return AccountLoginError.signInAgain(mac: "Sign in to your account again to reach the Station.")
        case .invalidResponse: return "The Station sent an unexpected answer for the project's repos."
        case .unavailable: return "The Station can't be reached for the project's repos. Try again shortly."
        case .missingKey: return "This device doesn't hold the account key the project's repos are sealed under."
        case .refused(let status): return "The Station refused the project's repos request (\(status))."
        }
    }
}

private final class ProjectReposRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// A project's repos document on the Station (Atem's projects.md, section 3; relay-server/README.md,
/// "Project repos documents"): one copy per digest, sealed under the account key. The core builds, seals,
/// opens and checks the document; its refusals are thrown as they are (`AtemError.Field`, `AtemError.Repos`).
public final class RemoteProjectReposHTTP: @unchecked Sendable {
    /// The Station's and the core's limit on the sealed text.
    static let maxSealed = 128 << 10
    private let base: String
    private let session: URLSession
    private let accessToken: @Sendable () async throws -> String

    public convenience init(relayURL: String, accessToken: @escaping @Sendable () async throws -> String) throws {
        try self.init(relayURL: relayURL, configuration: .ephemeral, accessToken: accessToken)
    }

    init(relayURL: String, configuration: URLSessionConfiguration,
        accessToken: @escaping @Sendable () async throws -> String) throws {
        guard var components = URLComponents(string: relayURL) else { throw RemoteProjectReposError.insecureURL }
        if components.scheme == "wss" { components.scheme = "https" }
        if components.scheme == "ws" { components.scheme = "http" }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(components.host?.lowercased() ?? "")
        components.path = ""
        components.query = nil
        components.fragment = nil
        guard components.scheme == "https" || (components.scheme == "http" && local), components.user == nil,
              components.password == nil, let url = components.url else { throw RemoteProjectReposError.insecureURL }
        base = url.absoluteString
        self.accessToken = accessToken
        let config = configuration
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        session = URLSession(configuration: config, delegate: ProjectReposRedirectGuard(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    /// Stores the document of `labels` (1 to 256 repos as Git spells them, any order) sealed under `key`, and
    /// returns its `repos_hash` for the `project_set` signed after it. The core refuses an empty list (a project
    /// with no repos has no document), so nothing is sent for one. Only a manager's device stores a document. `sign`
    /// is the routine `auth_key` signature of a rows request, `time` milliseconds since the Unix epoch.
    public func save(projectID: String, labels: [String], key: AccountKey, genesis: String, device: String,
        time: UInt64, sign: (Data) throws -> Data) async throws -> String {
        let built = try projectReposBuild(projectId: projectID, labels: labels)
        try await put(built.document, reposHash: built.reposHash, key: key, genesis: genesis, device: device,
            time: time, sign: sign)
        return built.reposHash
    }

    /// The repos of the document `reposHash` names, each as Git spells it by its key, opened with the one of `keys`
    /// the copy names and accepted against the hash and the project; nil when the Station keeps no copy of it.
    public func read(projectID: String, reposHash: String, keys: [AccountKey], genesis: String,
        device: String) async throws -> [String: String]? {
        try await accepted(projectID: projectID, reposHash: reposHash, keys: keys, genesis: genesis, device: device)
            .map { RemoteProjectRepo.names(try projectReposRead(document: $0).labels) }
    }

    /// Before the `on` of a new account key: the same document stored again, sealed under `key`. Its bytes
    /// and so its digest don't change, and no entry is signed. False when the Station keeps no copy of it.
    public func reseal(projectID: String, reposHash: String, keys: [AccountKey], under key: AccountKey,
        genesis: String, device: String, time: UInt64, sign: (Data) throws -> Data) async throws -> Bool {
        guard let document = try await accepted(projectID: projectID, reposHash: reposHash, keys: keys,
            genesis: genesis, device: device) else { return false }
        try await put(document, reposHash: reposHash, key: key, genesis: genesis, device: device, time: time, sign: sign)
        return true
    }

    /// Before the `on` of the new account key `kid`: the document of every live project in `log`, stored again
    /// under it. Throws at the first one that can't be, one the Station keeps no copy of included.
    public func resealAll(in log: MembershipLog, keys: [AccountKey], under kid: String, device: String,
        time: () -> UInt64 = { RemoteSystemClock.now().wallMs }, sign: (Data) throws -> Data) async throws {
        for project in log.projects() {
            guard let hash = project.reposHash else { continue }
            guard let key = keys.first(where: { $0.kid == kid }) else { throw RemoteProjectReposError.missingKey(kid) }
            guard try await reseal(projectID: project.id, reposHash: hash, keys: keys, under: key, genesis: log.genesisHash(),
                device: device, time: time(), sign: sign) else { throw RemoteProjectReposError.refused(404) }
        }
    }

    /// The document's bytes, opened and accepted against the hash and the project; nil for a `404`.
    private func accepted(projectID: String, reposHash: String, keys: [AccountKey], genesis: String,
        device: String) async throws -> Data? {
        let data: Data
        do {
            data = try await call(try request("GET", path(reposHash, genesis: genesis, device: device)), expecting: 200)
        } catch RemoteProjectReposError.refused(404) {
            return nil
        }
        guard let text = String(data: data, encoding: .utf8), let kid = try? fieldKid(text: text) else {
            throw RemoteProjectReposError.invalidResponse
        }
        guard let key = keys.first(where: { $0.kid == kid }) else { throw RemoteProjectReposError.missingKey(kid) }
        let document = try projectReposOpen(kid: kid, accountKey: key.k, projectId: projectID, text: text)
        _ = try projectReposAccept(document: document, reposHash: reposHash, projectId: projectID)
        return document
    }

    private func put(_ document: Data, reposHash: String, key: AccountKey, genesis: String, device: String,
        time: UInt64, sign: (Data) throws -> Data) async throws {
        let sealed = Data(try projectReposSeal(kid: key.kid, accountKey: key.k, document: document).utf8)
        let path = try path(reposHash, genesis: genesis, device: device)
        var request = try request("PUT", path)
        request.httpBody = sealed
        request.setValue("text/plain; charset=utf-8", forHTTPHeaderField: "Content-Type")
        for (name, value) in try RemoteRowsRequest.headers(device: device, genesis: genesis, method: "PUT",
            path: path, body: sealed, time: time, sign: sign) {
            request.setValue(value, forHTTPHeaderField: name)
        }
        _ = try await call(request, expecting: 204)
    }

    /// The path with its query string, exactly as sent: the device signs it.
    private func path(_ reposHash: String, genesis: String, device: String) throws -> String {
        guard RemoteRecoveryKit.validHash(reposHash), RemoteRecoveryKit.validHash(genesis),
              RemoteRecoveryKit.validID(device) else { throw RemoteChannelError.invalidInput }
        return "/api/project-repos/\(reposHash)?id=\(device)&genesis=\(genesis)"
    }

    private func request(_ method: String, _ path: String) throws -> URLRequest {
        guard let url = URL(string: base + path) else { throw RemoteChannelError.invalidInput }
        var request = URLRequest(url: url)
        request.httpMethod = method
        return request
    }

    private func call(_ request: URLRequest, expecting expected: Int) async throws -> Data {
        var request = request
        let token = try await accessToken()
        try Task.checkCancellation()
        guard !token.isEmpty, token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw RemoteProjectReposError.unauthorized
        }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        var data = Data()
        let status: Int
        do {
            let (stream, response) = try await session.bytes(for: request)
            defer { stream.task.cancel() }
            guard let response = response as? HTTPURLResponse,
                  response.expectedContentLength <= Int64(Self.maxSealed) else {
                throw RemoteProjectReposError.invalidResponse
            }
            for try await byte in stream {
                guard data.count < Self.maxSealed else { throw RemoteProjectReposError.invalidResponse }
                data.append(byte)
            }
            status = response.statusCode
        } catch let error as URLError where error.code != .cancelled {
            throw RemoteProjectReposError.unavailable
        }
        switch status {
        case expected: return data
        case 401: throw RemoteProjectReposError.unauthorized
        case 400..<500: throw RemoteProjectReposError.refused(status)
        case 500..<600: throw RemoteProjectReposError.unavailable
        default: throw RemoteProjectReposError.invalidResponse
        }
    }
}
