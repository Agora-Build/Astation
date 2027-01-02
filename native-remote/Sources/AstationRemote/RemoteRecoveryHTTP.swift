import AtemClient
import CryptoKit
import Foundation

public enum RemoteRecoveryTransportError: LocalizedError {
    case authenticationRequired, registrationRequired, permissionRequired, accessDenied, recordNotFound, unavailable, invalidResponse, insecureURL
    /// A new list's first entry was refused: the account has another list, or this list ended.
    case accountHasDeviceList, deviceListEnded

    /// The Station stored nothing of the new list, so the setup saved for its first entry goes.
    public var refusesNewList: Bool { self == .accountHasDeviceList || self == .deviceListEnded }

    public var errorDescription: String? {
        switch self {
        case .authenticationRequired: return AccountLoginError.signInAgain(mac: "Authorize your Agora.Build account for this Station, then retry.")
        case .registrationRequired: return "Register this device with the selected Station, then retry account security setup."
        case .permissionRequired: return "Your Station authorization does not include account recovery access. Authorize Station access again."
        case .accessDenied: return "This Station refused access to the account's recovery data. Your saved setup was retained."
        case .recordNotFound: return "The selected Station does not have this account's saved security data, or it is not accessible to this sign-in. Connect your existing account security to this Station; your keys and verification are retained."
        case .unavailable: return "Account recovery is unavailable on this relay. Your saved operation was retained; retry later."
        case .invalidResponse: return "The relay returned recovery data that could not be verified. Nothing was trusted from this response."
        case .insecureURL: return "Account recovery requires an HTTPS relay, or a local loopback relay."
        #if os(iOS)
        case .accountHasDeviceList:
            return "You already use Astation on another device. Scan a setup code from it, or use your Recovery Kit."
        case .deviceListEnded: return "This device list has ended. Set up this iPhone again."
        #else
        case .accountHasDeviceList: return "You already use Astation on another device. Restore this Mac with your Recovery Kit."
        case .deviceListEnded: return "This device list has ended. Set up this Mac again."
        #endif
        }
    }
}

/// The Station's reason for not doing what was asked, by its code.
public struct RemoteStationRefusal: Error, Equatable {
    public let code: String
}

public struct RemoteRecoveryLogPage: Sendable {
    public let head: LogHead
    public let entries: [String]
    public let more: Bool

    public init(head: LogHead, entries: [String], more: Bool) {
        self.head = head; self.entries = entries; self.more = more
    }
}

public enum RemoteRecoveryAppendReply: Sendable {
    case stored
    case conflict(RemoteRecoveryLogPage)
}

public protocol RemoteRecoveryTransport: Sendable {
    func entries(genesisHash: String, after: UInt64) async throws -> RemoteRecoveryLogPage
    func append(genesisHash: String, request: AppendRequest) async throws -> RemoteRecoveryAppendReply
    func uploadBackup(genesisHash: String, envelopeJSON: String, signedEntryJSON: String) async throws -> UInt64?
    func backup(log: MembershipLog) async throws -> String
    func hostAccept(genesisHash: String, hostID: String, initFrame: Data) async throws -> Data
}

public protocol RemoteControlTransport: Sendable {
    func controlHeads(genesisHash: String) async throws -> String
    func reserveControlTime(genesisHash: String, principal: String, managerID: String, expected: LogHead) async throws -> UInt64
    @MainActor func publishControl(log: MembershipLog, recordJSON: String) async throws -> Bool
}

public protocol RemoteControlFeedTransport: RemoteControlTransport {
    func controlSync(genesisHash: String, callJSON: String) async throws -> String
}

public protocol RemoteControlStationTransport: RemoteRecoveryTransport, RemoteControlTransport {
    var controlStationOrigin: String { get }
}

public protocol RemoteHostMessagingStation: RemoteControlStationTransport {
    func offersHostMessagingEnrollment() async throws -> Bool
    func listBinding(genesisHash: String) async throws -> RemoteStationListBinding
}

/// A device list's Agora.Build binding at one Station, as the list's owner reads it.
/// `bound` is the owner's own account; a list never bound or unbound gets no host mailbox there.
public enum RemoteStationListBinding: Equatable, Sendable {
    case bound(version: UInt64)
    case otherAccount(version: UInt64)
    case unbound(version: UInt64)
    case neverBound, notRequired, unavailable
    /// A state this build doesn't know.
    case unknown
}

private final class RecoveryRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

/// Only an authenticated GET to this plan's Station can construct this proof.
public struct RemoteStationPlanEnd: Sendable {
    public enum Outcome: String, Sendable { case abandoned, published }
    public let outcome: Outcome
    let context: RemoteControlRecoveryContext
    fileprivate init(context: RemoteControlRecoveryContext, outcome: Outcome) {
        self.context = context
        self.outcome = outcome
    }
}

/// An SDK-decoded challenge received from the selected Station for this exact plan.
public struct RemoteStationSignerChallenge: Sendable {
    public let context: RemoteControlRecoveryContext
    public let json: String
    public let challenge: SignerReportChallenge

    fileprivate init(context: RemoteControlRecoveryContext, json: String, challenge: SignerReportChallenge) {
        self.context = context
        self.json = json
        self.challenge = challenge
    }
}

/// TLS/account login limits storage access. Only the shared verifier grants cryptographic trust.
public final class RemoteRecoveryHTTP: RemoteHostMessagingStation, RemoteDeviceEnrollmentTransport, RemoteControlFeedTransport, RemoteControlStatusTransport, RemoteControlRecoveryOriginalsTransport, RemoteControlRecoveryRetentionTransport, RemoteStationVerifierTransport, RemoteVerifierReportTransport, @unchecked Sendable {
    let baseURL: URL
    private let stationOrigin: String
    public var controlStationOrigin: String { stationOrigin }

    @MainActor func registerManager(_ identity: RemoteAppleDeviceIdentity, label: String, requireInitialEncryptionOff: Bool,
        check: () throws -> Void) async throws -> String {
        let (account, socket, _) = try await openManagerRoom(identity, label: label,
            requireInitialEncryptionOff: requireInitialEncryptionOff, check: check)
        socket.cancel(with: .normalClosure, reason: nil)
        return account
    }

    func managerRoomURL(code: String) -> URL? {
        guard var parts = URLComponents(string: stationOrigin), RemoteRecoveryKit.validID(code) else { return nil }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.percentEncodedPath += "/ws"
        parts.queryItems = [URLQueryItem(name: "role", value: "astation"),
                            URLQueryItem(name: "code", value: code)]
        return parts.url
    }

    func pairingRoomSocket(_ endpoint: URL) -> IdentityRelaySocket {
        let socket = lines.webSocketTask(with: endpoint)
        socket.maximumMessageSize = 4096
        return socket
    }

    /// The caller owns the authenticated socket after registration and closes it on context loss.
    @MainActor func openManagerRoom(_ identity: RemoteAppleDeviceIdentity, label: String, requireInitialEncryptionOff: Bool = false,
        knownHost: (String) throws -> Bool = { _ in false }, accountDevices: ([String: RemoteStationDevice]) -> Void = { _ in },
        check: () throws -> Void) async throws -> (String, URLSessionWebSocketTask, [String]) {
        guard let endpoint = managerRoomURL(code: identity.publicIdentity.deviceID) else {
            throw RemoteRecoveryTransportError.insecureURL
        }
        try check()
        let socket = lines.webSocketTask(with: endpoint)
        socket.maximumMessageSize = 262_144
        socket.resume()
        let deadline = Task {
            try await Task.sleep(for: .seconds(30))
            socket.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        do {
            var connected: [String: String] = [:]
            let account = try await withTaskCancellationHandler {
                try await RemoteManagerRegistration.run(identity: identity, label: label,
                    requireInitialEncryptionOff: requireInitialEncryptionOff, token: accessToken, check: check,
                    hostFrame: { raw in
                        let frame = try RawFields.read(Data(raw.utf8))
                        guard let host = frame.string("atem_id"), let id = frame.string("connection_id"),
                              id.utf8.count == 36, UUID(uuidString: id) != nil, try knownHost(host) else { return }
                        if frame.string("relay_event") == "connected" || (frame.values["payload"] != nil && connected[host] == nil) {
                            connected[host] = id
                        } else if frame.string("relay_event") == "disconnected", connected[host] == id {
                            connected.removeValue(forKey: host)
                        }
                    }, accountDevices: accountDevices,
                    receive: {
                        guard case .string(let text) = try await socket.receive() else {
                            throw RemoteRecoveryTransportError.invalidResponse
                        }
                        return text
                    }, send: { try await socket.send(.string($0)) })
            } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
            try Task.checkCancellation()
            try check()
            let waiting = try connected.map { host, id in
                try RemoteEnrollmentCoding.json(["atem_id": host, "connection_id": id, "relay_event": "connected"])
            }
            return (account, socket, waiting)
        } catch {
            socket.cancel(with: .goingAway, reason: nil)
            throw error
        }
    }

    @MainActor func memberRelay(genesis: String, host: String,
        observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        let open = try await memberRelayFactory(genesis: genesis)
        return try open(host, observe)
    }

    /// The Station's custodian routes, with this login.
    func custodyStation() throws -> RemoteCustodyHTTP {
        try RemoteCustodyHTTP(relayURL: stationOrigin, accessToken: accessToken)
    }

    /// The Station's credential routes, with this login.
    func credentialStation() throws -> RemoteCredentialHTTP {
        try RemoteCredentialHTTP(relayURL: stationOrigin, accessToken: accessToken)
    }

    /// The Station's group repos documents, with this login.
    func groupRepos() throws -> RemoteGroupReposHTTP {
        try RemoteGroupReposHTTP(relayURL: stationOrigin, accessToken: accessToken)
    }

    /// The Station's memory, skill and vault calls, with this login.
    func rows(device: String, genesis: String, time: @escaping () -> UInt64, sign: @escaping (Data) throws -> Data) throws
        -> RemoteRowsHTTP {
        try RemoteRowsHTTP(relayURL: stationOrigin, device: device, genesis: genesis, time: time, sign: sign, accessToken: accessToken)
    }

    /// This device's own channel to `host`, opened with nobody asked and only to answer an unlock that waits there:
    /// `signer` signs its handshake while its app may sign at all, and it carries nothing else.
    @MainActor public func openForUnlock(host: String, device: String, signer: RemoteRoutineChannelSigner,
        log: @MainActor () async throws -> MembershipLog, isCurrent: @escaping () -> Bool,
        observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        try signer.checkForUnlock(isCurrent)
        let log = try await log()
        guard log.host(hostId: host) != nil else { throw RemoteDeviceEnrollmentError.wrongContext }
        let relay = try await memberRelay(genesis: log.genesisHash(), host: host, observe: observe)
        relay.transport = self
        try signer.checkForUnlock(isCurrent)
        try relay.connectForUnlock(identity: ClientIdentity(kind: .native, deviceId: device, keyId: device, grantJson: nil),
            log: log, signer: signer, isCurrent: isCurrent)
        return relay
    }

    @MainActor func memberRelayFactory(genesis: String) async throws
        -> @MainActor (String, @escaping (RemoteAgentChannel.Event) -> Void) throws -> RemoteRelayClient {
        guard let origin = URL(string: stationOrigin) else { throw RemoteRecoveryTransportError.insecureURL }
        let token = try await accessToken()
        return { [lines] host, observe in
            try RemoteRelayClient(relayURL: origin, genesis: genesis, hostID: host, accessToken: token,
                session: lines, observe: observe)
        }
    }
    private let session: URLSession
    /// For sockets. `session` gives up each of its tasks after 30 seconds: such a socket goes on, but can't be closed.
    private let lines: URLSession
    private let accessToken: @Sendable () async throws -> String

    public convenience init(relayURL: String, accessToken: @escaping @Sendable () async throws -> String) throws {
        try self.init(relayURL: relayURL, configuration: .ephemeral, accessToken: accessToken)
    }

    init(relayURL: String, configuration: URLSessionConfiguration, longestRequest: TimeInterval = 30,
        accessToken: @escaping @Sendable () async throws -> String) throws {
        var components = URLComponents(string: try RemoteRecoveryKit.checkedRelayURL(relayURL))!
        if components.scheme == "wss" { components.scheme = "https" }
        if components.scheme == "ws" { components.scheme = "http" }
        let local = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(components.host?.lowercased() ?? "")
        guard components.scheme == "https" || (components.scheme == "http" && local), let url = components.url else {
            throw RemoteRecoveryTransportError.insecureURL
        }
        baseURL = url.appendingPathComponent("api/remote/v1/logs", isDirectory: true)
        stationOrigin = url.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.accessToken = accessToken
        let config = configuration
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 15
        // A session copies its configuration.
        lines = URLSession(configuration: config, delegate: RecoveryRedirectGuard(), delegateQueue: nil)
        config.timeoutIntervalForResource = longestRequest
        session = URLSession(configuration: config, delegate: RecoveryRedirectGuard(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
        lines.invalidateAndCancel()
    }

    public func submitVerifierChallenge(genesisHash: String, challengeJSON: String, expected: LogHead) async throws -> RemoteVerifierReportMailbox {
        try validateVerifierChallenge(genesisHash: genesisHash, challengeJSON: challengeJSON, expected: expected)
        let (_, data) = try await perform(url: path(genesisHash, "verifier-reports"), method: "POST",
            body: Self.encode(["challenge": Self.object(challengeJSON), "expected": ["seq": expected.seq, "hash": expected.hash]]))
        return try RemoteVerifierReportMailbox.decode(data, challengeJSON: challengeJSON, expected: expected)
    }

    public func verifierReports(genesisHash: String, challengeJSON: String, expected: LogHead) async throws -> RemoteVerifierReportMailbox {
        let challenge = try validateVerifierChallenge(genesisHash: genesisHash, challengeJSON: challengeJSON, expected: expected)
        let (_, data) = try await perform(url: path(genesisHash, "verifier-reports").appendingPathComponent(challenge.nonce), method: "GET")
        return try RemoteVerifierReportMailbox.decode(data, challengeJSON: challengeJSON, expected: expected)
    }

    public func publishVerifierReport(genesisHash: String, challengeJSON: String, expected: LogHead, reportJSON: String) async throws -> RemoteVerifierReportMailbox {
        let challenge = try validateVerifierChallenge(genesisHash: genesisHash, challengeJSON: challengeJSON, expected: expected)
        guard reportJSON.utf8.count <= 16_384 else { throw RemoteChannelError.invalidInput }
        let (_, data) = try await perform(url: path(genesisHash, "verifier-reports").appendingPathComponent(challenge.nonce), method: "POST",
            body: Self.encode(["report": Self.object(reportJSON)]))
        return try RemoteVerifierReportMailbox.decode(data, challengeJSON: challengeJSON, expected: expected)
    }

    public func verifierChallenges(genesisHash: String, signer: String, slot: String, expected: LogHead) async throws -> [String] {
        let validation = try verifierReportChallenge(signer: signer, slot: slot, origin: stationOrigin,
            connection: 1, issuedAt: 1, expiresAt: 2)
        try validateVerifierChallenge(genesisHash: genesisHash, challengeJSON: validation, expected: expected)
        let (_, data) = try await perform(url: path(genesisHash, "verifier-requests"), method: "POST",
            body: Self.encode(["signer": signer, "slot": slot, "expected": ["seq": expected.seq, "hash": expected.hash]]))
        let object = try Self.dictionary(data)
        guard Set(object.keys) == ["challenges"], let values = object["challenges"] as? [[String: Any]], values.count <= 16 else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        var nonces = Set<String>()
        return try values.map { value in
            let json = try Self.json(value), challenge = try parseVerifierReportChallenge(challengeJson: json)
            guard challenge.signer == signer, challenge.slot == slot, challenge.origin == stationOrigin,
                  nonces.insert(challenge.nonce).inserted else { throw RemoteRecoveryTransportError.invalidResponse }
            return json
        }
    }

    @discardableResult
    private func validateVerifierChallenge(genesisHash: String, challengeJSON: String, expected: LogHead) throws -> VerifierReportChallenge {
        guard RemoteRecoveryKit.validHash(genesisHash), (1...9_007_199_254_740_991).contains(expected.seq),
              RemoteRecoveryKit.validHash(expected.hash) else { throw RemoteChannelError.invalidInput }
        let challenge = try parseVerifierReportChallenge(challengeJson: challengeJSON)
        guard challenge.origin == stationOrigin else { throw RemoteChannelError.invalidInput }
        return challenge
    }

    public func stationVerifiers(genesisHash: String) async throws -> RemoteStationVerifierSnapshot {
        guard RemoteRecoveryKit.validHash(genesisHash) else { throw RemoteChannelError.invalidInput }
        let startedAt = RemoteVerifierSigningGate.evidenceTimeMilliseconds()
        let (_, data) = try await perform(url: path(genesisHash, "verifiers"), method: "GET")
        return try RemoteStationVerifierSnapshot.decode(data, origin: stationOrigin, genesis: genesisHash, startedAt: startedAt)
    }

    public func entries(genesisHash: String, after: UInt64) async throws -> RemoteRecoveryLogPage {
        guard RemoteRecoveryKit.validHash(genesisHash), after <= 9_007_199_254_740_991 else { throw RemoteChannelError.invalidInput }
        var url = URLComponents(url: path(genesisHash, "entries"), resolvingAgainstBaseURL: false)!
        url.queryItems = [URLQueryItem(name: "after", value: String(after))]
        let (_, data) = try await perform(url: url.url!, method: "GET")
        return try Self.page(data)
    }

    public func offersHostMessagingEnrollment() async throws -> Bool { try await offers("host_messaging_enrollment") }

    /// Whether the Station's capabilities say so.
    private func offers(_ capability: String) async throws -> Bool {
        let url = URL(string: stationOrigin)!.appendingPathComponent("api/remote/v1/capabilities")
        let (_, data) = try await perform(url: url, method: "GET")
        let object = try Self.dictionary(data)
        guard object["api"] as? String == "atem-remote", let enabled = object[capability] as? NSNumber,
              CFGetTypeID(enabled) == CFBooleanGetTypeID() else { return false }
        return enabled.boolValue
    }

    public func listBinding(genesisHash: String) async throws -> RemoteStationListBinding {
        guard RemoteRecoveryKit.validHash(genesisHash) else { throw RemoteChannelError.invalidInput }
        let (_, data) = try await perform(url: path(genesisHash, "binding"), method: "GET")
        let object = try Self.dictionary(data)
        guard Set(object.keys) == ["binding", "version"], let state = object["binding"] as? String else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        let version: UInt64?
        switch object["version"] {
        case is NSNull: version = nil
        case let number as NSNumber where CFGetTypeID(number) != CFBooleanGetTypeID()
            && (1...9_007_199_254_740_991).contains(number.uint64Value) && number.stringValue == String(number.uint64Value):
            version = number.uint64Value
        default: throw RemoteRecoveryTransportError.invalidResponse
        }
        switch (state, version) {
        case ("bound", let version?): return .bound(version: version)
        case ("other_account", let version?): return .otherAccount(version: version)
        case ("unbound", let version?): return .unbound(version: version)
        case ("never_bound", nil): return .neverBound
        case ("not_required", nil): return .notRequired
        case ("unavailable", nil): return .unavailable
        case ("bound", _), ("other_account", _), ("unbound", _), ("never_bound", _), ("not_required", _), ("unavailable", _):
            throw RemoteRecoveryTransportError.invalidResponse
        default: return .unknown
        }
    }

    /// The atem_device_ids on `genesisHash`'s current head that a channel opened now would reach. Any reply but a
    /// 200 with exactly `{"connected":[...],"copies":[...]}`, each sorted and without duplicates, throws. `copies` are
    /// the hosts with a second copy connected.
    public func hostPresence(genesisHash: String) async throws -> (connected: Set<String>, copies: Set<String>) {
        guard RemoteRecoveryKit.validHash(genesisHash), let origin = URL(string: stationOrigin),
              var url = URLComponents(url: origin.appendingPathComponent("api/remote/v1/hosts/presence"),
                resolvingAgainstBaseURL: false) else { throw RemoteChannelError.invalidInput }
        url.queryItems = [URLQueryItem(name: "genesis", value: genesisHash)]
        guard let endpoint = url.url else { throw RemoteChannelError.invalidInput }
        let (_, data) = try await perform(url: endpoint, method: "GET")
        let object = try Self.dictionary(data)
        guard Set(object.keys) == ["connected", "copies"], let connected = Self.hostList(object["connected"]),
              let copies = Self.hostList(object["copies"]) else { throw RemoteRecoveryTransportError.invalidResponse }
        return (connected, copies)
    }

    /// What the Station's AI writes. A `RemoteStationRefusal` says why there is nothing.
    public func askAI(_ ask: RemoteAIAsk) async throws -> String {
        guard let text = try Self.dictionary(await aiAnswer(ask, timeout: 30))["text"] as? String, !text.isEmpty else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return text
    }

    /// What the Station's AI finds in a task, one that repeats with `everyHours`. It is sent without the check when there is
    /// no answer in time.
    public func checkTask(_ task: String, language: String, everyHours: Int? = nil) async throws -> RemoteTaskCheck {
        let answer = try await aiAnswer(RemoteAIAsk(.check, task, language: language, everyHours: everyHours), timeout: 10)
        guard let check = try? JSONDecoder().decode(RemoteTaskCheck.self, from: answer) else { throw RemoteRecoveryTransportError.invalidResponse }
        return check
    }

    private func aiAnswer(_ ask: RemoteAIAsk, timeout: TimeInterval) async throws -> Data {
        guard let origin = URL(string: stationOrigin) else { throw RemoteChannelError.invalidInput }
        return try await perform(url: origin.appendingPathComponent("api/remote/v1/message-ai"), method: "POST",
            body: Self.encode(JSONSerialization.jsonObject(with: JSONEncoder().encode(ask))), refusals: true, timeout: timeout).1
    }

    /// A real-time discussion's socket, not yet resumed.
    func talkSocket() async throws -> URLSessionWebSocketTask {
        guard var parts = URLComponents(string: stationOrigin) else { throw RemoteRecoveryTransportError.insecureURL }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"
        parts.percentEncodedPath += "/api/remote/v1/talk"
        guard let url = parts.url else { throw RemoteRecoveryTransportError.insecureURL }
        return lines.webSocketTask(with: try await signed(URLRequest(url: url)))
    }

    public func offersTalk() async throws -> Bool { try await offers("talk") }

    private static func hostList(_ value: Any?) -> Set<String>? {
        guard let rows = value as? [Any], let hosts = rows as? [String], hosts.count == rows.count,
              hosts.allSatisfy({ (1...128).contains($0.utf8.count) }),
              zip(hosts, hosts.dropFirst()).allSatisfy({ $0.utf8.lexicographicallyPrecedes($1.utf8) }) else { return nil }
        return Set(hosts)
    }

    /// Announcements are synchronization hints, never a trusted device-list head.
    public func controlHeads(genesisHash: String) async throws -> String {
        guard RemoteRecoveryKit.validHash(genesisHash) else { throw RemoteChannelError.invalidInput }
        let (_, data) = try await perform(url: path(genesisHash, "control"), method: "GET")
        let text = String(decoding: data, as: UTF8.self)
        guard case .heads(let feeds, _) = try relayDecodeToHost(message: text),
              feeds.count == 1, feeds[0].origin == stationOrigin else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return text
    }

    public func retainControlRecoveryCopies(context: RemoteControlRecoveryContext,
        copiesJSON: String) async throws -> RemoteControlRecoveryRetention {
        guard context.stationOrigin == stationOrigin else { throw RemoteChannelError.invalidInput }
        let ids = try RemoteControlRecoveryRetention.requestIDs(context: context, json: copiesJSON)
        let (_, data) = try await perform(url: path(context.genesisHash, "control/recovery/\(context.planID)/signatures"),
            method: "POST", body: Data(copiesJSON.utf8))
        return try RemoteControlRecoveryRetention.decode(data, context: context, recordIDs: ids)
    }

    struct ReviewReceipt: Equatable, Sendable {
        let context: RemoteControlRecoveryContext
        fileprivate init(_ context: RemoteControlRecoveryContext) { self.context = context }
    }

    public func controlRecoveryReview(accountID: String, genesisHash: String,
        expected: LogHead) async throws -> RemoteControlRecoveryPreparation {
        guard RemoteRecoveryKit.validID(accountID), RemoteRecoveryKit.validHash(genesisHash),
              expected.seq > 0, expected.seq <= 9_007_199_254_740_991,
              RemoteRecoveryKit.validHash(expected.hash) else { throw RemoteChannelError.invalidInput }
        let (_, data) = try await perform(url: path(genesisHash, "control/recovery"), method: "GET")
        var review = try RemoteControlRecoveryPreparation.decode(data, accountID: accountID, genesisHash: genesisHash,
            stationOrigin: stationOrigin, expected: expected)
        review.stationReceipt = ReviewReceipt(review.context)
        return review
    }

    public func controlRecoveryOriginals(for review: RemoteControlRecoveryPreparation) async throws -> [String] {
        let context = review.context
        try context.validate()
        guard context.stationOrigin == stationOrigin, RemoteRecoveryKit.validHash(review.reconstructionHash) else {
            throw RemoteChannelError.invalidInput
        }
        let endpoint = path(context.genesisHash, "control/recovery/\(context.planID)/originals")
        var records: [String] = []
        var lastID = ""
        var size = 0
        while true {
            var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)!
            url.queryItems = [URLQueryItem(name: "review", value: review.reconstructionHash),
                              URLQueryItem(name: "offset", value: String(records.count))]
            let (_, bytes) = try await perform(url: url.url!, method: "GET")
            let page = try Self.dictionary(bytes)
            guard Set(page.keys) == ["plan_id", "reconstruction_hash", "offset", "records", "more"],
                  page["plan_id"] as? String == context.planID,
                  page["reconstruction_hash"] as? String == review.reconstructionHash,
                  let offset = page["offset"] as? NSNumber, CFGetTypeID(offset) != CFBooleanGetTypeID(),
                  offset.stringValue == String(records.count),
                  let rows = page["records"] as? [[String: Any]], rows.count <= 64,
                  let more = page["more"] as? NSNumber, CFGetTypeID(more) == CFBooleanGetTypeID(),
                  records.count + rows.count <= 4096, !more.boolValue || (!rows.isEmpty && records.count + rows.count < 4096)
            else { throw RemoteRecoveryTransportError.invalidResponse }
            for row in rows {
                let json = try Self.json(row)
                let body = try parseControlRecord(recordJson: json)
                size += json.utf8.count
                guard size <= 16 * 1024 * 1024, RemoteControlRecoveryContext.validUUID(body.recordId),
                      body.recordId > lastID else { throw RemoteRecoveryTransportError.invalidResponse }
                lastID = body.recordId
                records.append(json)
            }
            if !more.boolValue { return records }
        }
    }

    func reserveRecoveryCopy(context: RemoteControlRecoveryContext, original: String,
        manager: String, issuedAt: UInt64?, after: UInt64) async throws -> UInt64 {
        try context.validate()
        let body = try parseControlRecord(recordJson: original)
        guard stationOrigin == context.stationOrigin, RemoteRecoveryKit.validID(manager),
              body.accountId == context.accountID, body.genesisHash == context.genesisHash,
              body.origin == stationOrigin else { throw RemoteChannelError.invalidInput }
        let hash = SHA256.hash(data: Data(try canonicalJson(json: original).utf8)).map { String(format: "%02x", $0) }.joined()
        var request: [String: Any] = ["manager":manager, "original_record_id":body.recordId, "original_hash":hash,
            "expected":["seq":context.membershipHead.seq, "hash":context.membershipHead.hash] as [String: Any],
            "recovery":["generation":String(context.generation), "plan_id":context.planID, "source_hash":context.sourceHash,
                        "candidate_feed_id":context.candidateFeedID, "evidence_hash":context.evidenceHash]]
        guard after <= 9_007_199_254_740_991, after == 0 || issuedAt == nil else { throw RemoteChannelError.invalidInput }
        if let issuedAt { request["issued_at"] = issuedAt }
        if after > 0 { request["after_issued_at"] = after }
        let (status, bytes) = try await perform(url: path(context.genesisHash, "control/recovery/copy-reservations"),
            method: "POST", body: Self.encode(request), allowConflict: true)
        if status == 409 {
            guard bytes.count <= 4096, try Self.json(Self.dictionary(bytes)) == #"{"error":{"code":"recovery_plan_changed"}}"# else {
                throw RemoteRecoveryTransportError.invalidResponse
            }
            throw RemoteRecoveryCopyReservationError.changed
        }
        guard bytes.count <= 4096 else { throw RemoteRecoveryTransportError.invalidResponse }
        let reply = try Self.dictionary(bytes)
        guard let number = reply["issued_at"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.stringValue == String(number.uint64Value), number.uint64Value <= 9_007_199_254_740_991,
              number.uint64Value > max(body.issuedAt, after), issuedAt == nil || issuedAt == number.uint64Value else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        request.removeValue(forKey: "after_issued_at")
        request["issued_at"] = number.uint64Value
        request["origin"] = stationOrigin
        request["account_id"] = context.accountID
        request["genesis_hash"] = context.genesisHash
        guard try Self.json(request) == Self.json(reply) else { throw RemoteRecoveryTransportError.invalidResponse }
        return number.uint64Value
    }

    public func planEnd(for held: RemoteControlRecoveryContext) async throws -> RemoteStationPlanEnd? {
        try held.validate()
        guard held.stationOrigin == stationOrigin else { throw RemoteChannelError.invalidInput }
        let (_, data) = try await perform(url: path(held.genesisHash, "control/recovery/" + held.planID + "/outcome"), method: "GET")
        guard data.count <= 4096 else { throw RemoteRecoveryTransportError.invalidResponse }
        let body = try Self.dictionary(data)
        guard Set(body.keys) == ["account_id", "genesis_hash", "origin", "generation", "plan_id", "candidate_feed_id", "source_hash", "outcome"],
              body["account_id"] as? String == held.accountID, body["genesis_hash"] as? String == held.genesisHash,
              body["origin"] as? String == stationOrigin, body["generation"] as? String == String(held.generation),
              body["plan_id"] as? String == held.planID, body["candidate_feed_id"] as? String == held.candidateFeedID,
              body["source_hash"] as? String == held.sourceHash else { throw RemoteRecoveryTransportError.invalidResponse }
        guard let raw = body["outcome"] as? String else { throw RemoteRecoveryTransportError.invalidResponse }
        if raw == "pending" { return nil }
        guard let outcome = RemoteStationPlanEnd.Outcome(rawValue: raw) else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return RemoteStationPlanEnd(context: held, outcome: outcome)
    }

    public func signerChallenge(for context: RemoteControlRecoveryContext, memberID: String, slot: String,
        nowMs: @Sendable () -> UInt64) async throws -> RemoteStationSignerChallenge {
        try context.validate()
        guard stationOrigin == context.stationOrigin, RemoteRecoveryKit.validID(memberID),
              RemoteRecoveryKit.validID(slot) else { throw RemoteChannelError.invalidInput }
        let signer = "member:" + memberID
        let recovery = ["generation": String(context.generation), "plan_id": context.planID,
            "candidate_feed_id": context.candidateFeedID, "source_hash": context.sourceHash, "evidence_hash": context.evidenceHash]
        let bytes = try JSONSerialization.data(withJSONObject: ["signer": signer, "slot": slot, "recovery": recovery,
            "expected": ["seq": context.membershipHead.seq, "hash": context.membershipHead.hash]] as [String: Any])
        let (_, data) = try await perform(url: path(context.genesisHash, "control/recovery/signer-challenges"),
            method: "POST", body: bytes)
        guard data.count <= 4096, let json = String(data: data, encoding: .utf8) else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        let challenge = try parseSignerReportChallenge(challengeJson: json)
        let now = nowMs()
        guard challenge.signer == signer, challenge.slot == slot, challenge.origin == stationOrigin,
              now < challenge.expiresAt,
              challenge.recovery == SignerReportRecovery(generation: String(context.generation), planId: context.planID,
                candidateFeedId: context.candidateFeedID, sourceHash: context.sourceHash, evidenceHash: context.evidenceHash)
        else { throw RemoteRecoveryTransportError.invalidResponse }
        return RemoteStationSignerChallenge(context: context, json: json, challenge: challenge)
    }

    static func submissionBytes(report: String, records: [String], processes: [String]) throws -> Data {
        let recordSize = records.reduce(report.utf8.count, { $0 + $1.utf8.count })
        guard processes.reduce(recordSize, { $0 + $1.utf8.count }) <= 262_144 else {
            throw RemoteControlPublicationError.full
        }
        let bytes = try Self.encode(["report": Self.object(report), "records": records.map { try Self.object($0) }, "processes": processes])
        guard bytes.count <= 262_144 else { throw RemoteControlPublicationError.full }
        return bytes
    }

    /// True only for a receipt for these exact bytes. A retired challenge may be renewed
    /// after a reviewed retry. A storage or network failure leaves the outcome unknown.
    public func retainSignerReport(_ submission: RemoteControlSigningJournal.Submission) async throws -> Bool {
        let context = submission.context
        try context.validate()
        guard context.stationOrigin == stationOrigin else { throw RemoteChannelError.invalidInput }
        let bytes = try Self.submissionBytes(report: submission.report, records: submission.records, processes: submission.processes)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let (status, reply) = try await perform(url: path(context.genesisHash, "control/recovery/signer-reports"),
            method: "POST", body: bytes, allowConflict: true)
        let body = try Self.dictionary(reply)
        if status == 409, let error = body["error"] as? [String: Any],
           error["code"] as? String == "recovery_plan_changed" { return false }
        guard status == 200, Set(body.keys) == ["plan_id", "retained_only", "submission_hash"],
              body["plan_id"] as? String == context.planID, body["submission_hash"] as? String == hash,
              let retained = body["retained_only"] as? NSNumber, CFGetTypeID(retained) == CFBooleanGetTypeID(),
              retained.boolValue else { throw RemoteRecoveryTransportError.invalidResponse }
        return true
    }

    public func controlSync(genesisHash: String, callJSON: String) async throws -> String {
        guard RemoteRecoveryKit.validHash(genesisHash),
              case .controlSync(_, let origin, _, _) = try relayDecodeToStation(message: callJSON),
              origin == stationOrigin else { throw RemoteChannelError.invalidInput }
        let (_, data) = try await perform(url: path(genesisHash, "control/sync"), method: "POST", body: Data(callJSON.utf8))
        let text = String(decoding: data, as: UTF8.self)
        if case .controlSyncRefused = try relayDecodeToHost(message: text) {
            throw RemoteRecoveryTransportError.accessDenied
        }
        guard try relayControlSyncAnswers(call: callJSON, result: text) == .answers else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return text
    }

    public func reserveControlTime(genesisHash: String, principal: String, managerID: String, expected: LogHead) async throws -> UInt64 {
        guard RemoteRecoveryKit.validHash(genesisHash), RemoteRecoveryKit.validID(managerID),
              expected.seq > 0, expected.seq <= 9_007_199_254_740_991, RemoteRecoveryKit.validHash(expected.hash),
              principal.hasPrefix("service:"), RemoteRecoveryKit.validID(String(principal.dropFirst(8))) else {
            throw RemoteChannelError.invalidInput
        }
        let (_, data) = try await perform(url: path(genesisHash, "control/reservations"), method: "POST",
            body: Self.encode(["principal": principal, "manager": managerID, "expected": ["seq": expected.seq, "hash": expected.hash]]))
        let reply = try Self.dictionary(data)
        guard Set(reply.keys) == ["issued_at"], let time = reply["issued_at"] as? NSNumber,
              CFGetTypeID(time) != CFBooleanGetTypeID(), time.uint64Value > 0,
              time.uint64Value <= 9_007_199_254_740_991, time.stringValue == String(time.uint64Value) else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return time.uint64Value
    }

    public func controlStatus(genesisHash: String, recordIDs: [String], expected: LogHead) async throws -> [String: RemoteControlApplicationState] {
        guard RemoteRecoveryKit.validHash(genesisHash), expected.seq > 0,
              expected.seq <= 9_007_199_254_740_991, RemoteRecoveryKit.validHash(expected.hash),
              !recordIDs.isEmpty, recordIDs.count <= 64, Set(recordIDs).count == recordIDs.count,
              recordIDs.allSatisfy({ id in
                  guard let value = UUID(uuidString: id) else { return false }
                  return value.uuidString.lowercased() == id && id[id.index(id.startIndex, offsetBy: 14)] == "4"
              }) else { throw RemoteChannelError.invalidInput }
        let (_, data) = try await perform(url: path(genesisHash, "control/status"), method: "POST",
            body: Self.encode(["record_ids": recordIDs, "expected": ["seq": expected.seq, "hash": expected.hash]]))
        let reply = try Self.dictionary(data)
        guard Set(reply.keys) == ["head", "records"],
              let head = reply["head"] as? [String: Any], Set(head.keys) == ["seq", "hash"],
              let seq = head["seq"] as? NSNumber, CFGetTypeID(seq) != CFBooleanGetTypeID(),
              seq.stringValue == String(expected.seq), head["hash"] as? String == expected.hash,
              let records = reply["records"] as? [[String: Any]], records.count == recordIDs.count else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        var result: [String: RemoteControlApplicationState] = [:]
        for (index, record) in records.enumerated() {
            guard Set(record.keys) == ["record_id", "state"], record["record_id"] as? String == recordIDs[index],
                  let raw = record["state"] as? String, let state = RemoteControlApplicationState(rawValue: raw) else {
                throw RemoteRecoveryTransportError.invalidResponse
            }
            result[recordIDs[index]] = state
        }
        return result
    }

    /// Only delivers an already-signed, independently verified manager record.
    /// The native publisher owns confirmation and durable signing/delivery state.
    @MainActor
    public func publishControl(log: MembershipLog, recordJSON: String) async throws -> Bool {
        let log = log.snapshot()
        let body = try parseControlRecord(recordJson: recordJSON)
        guard log.frozen() == nil, body.genesisHash == log.genesisHash(), body.accountId == log.accountId(),
              body.origin == stationOrigin,
              body.signer.hasPrefix("member:"), ["revoke", "interrupt_running"].contains(body.action),
              case .valid = try verifyControlRecord(log: log, recordJson: recordJSON) else {
            throw RemoteChannelError.invalidInput
        }
        let head = log.head()
        let (_, data) = try await perform(url: path(log.genesisHash(), "control/records"), method: "POST",
            body: Self.encode(["record": Self.object(recordJSON), "expected": ["seq": head.seq, "hash": head.hash]]))
        let reply = try Self.dictionary(data)
        guard Set(reply.keys) == ["record_id", "appended"], reply["record_id"] as? String == body.recordId,
              let appended = reply["appended"] as? NSNumber, CFGetTypeID(appended) == CFBooleanGetTypeID() else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return appended.boolValue
    }

    public func append(genesisHash: String, request: AppendRequest) async throws -> RemoteRecoveryAppendReply {
        guard RemoteRecoveryKit.validHash(genesisHash) else { throw RemoteChannelError.invalidInput }
        let entry = try Self.object(request.entryJson)
        let body = try Self.encode(["entry": entry, "expected": ["seq": request.expected.seq, "hash": request.expected.hash]])
        let (status, data) = try await perform(url: path(genesisHash, "entries"), method: "POST", body: body, allowConflict: true)
        if status == 409 {
            switch (try Self.dictionary(data)["error"] as? [String: Any])?["code"] as? String {
            case "account_has_device_list": throw RemoteRecoveryTransportError.accountHasDeviceList
            case "device_list_ended": throw RemoteRecoveryTransportError.deviceListEnded
            default: return .conflict(try Self.page(data))
            }
        }
        let reply = try Self.dictionary(data)
        guard let stored = reply["entry"], try signedObjectInfo(json: Self.json(stored)).entryHash == request.entryHash else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return .stored
    }

    /// The entry is the already signed backup intent; this upload never commits that entry.
    public func uploadBackup(genesisHash: String, envelopeJSON: String, signedEntryJSON: String) async throws -> UInt64? {
        let info = try parseKBackup(envelopeJson: envelopeJSON)
        guard RemoteRecoveryKit.validHash(genesisHash), try Self.dictionary(Data(envelopeJSON.utf8))["genesis_hash"] as? String == genesisHash else {
            throw RemoteChannelError.invalidInput
        }
        let authorization = RemoteRecoveryKit.base64URL(Data(signedEntryJSON.utf8))
        guard authorization.utf8.count <= 16_384 else { throw RemoteChannelError.invalidInput }
        let (status, data) = try await perform(url: path(genesisHash, "backups/\(info.blobVersion)"), method: "PUT",
            body: Data(envelopeJSON.utf8), headers: ["X-Astation-Backup-Entry": authorization], allowConflict: true)
        if status == 200 { return nil }
        let body = try Self.dictionary(data)
        guard let value = body["max_occupied"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.uint64Value >= info.blobVersion, value.uint64Value <= 9_007_199_254_740_991,
              value.stringValue == String(value.uint64Value) else { throw RemoteRecoveryTransportError.invalidResponse }
        return value.uint64Value
    }

    public func backup(log: MembershipLog) async throws -> String {
        guard let expected = log.kBackup() else { throw RemoteChannelError.notReady }
        let (_, bytes) = try await perform(url: path(log.genesisHash(), "backups/\(expected.blobVersion)"), method: "GET")
        guard let text = String(data: bytes, encoding: .utf8) else { throw RemoteRecoveryTransportError.invalidResponse }
        let actual = try parseKBackup(envelopeJson: text)
        guard actual == expected else { throw RemoteRecoveryTransportError.invalidResponse }
        return text
    }

    public func hostAccept(genesisHash: String, hostID: String, initFrame: Data) async throws -> Data {
        guard RemoteRecoveryKit.validHash(genesisHash), RemoteRecoveryKit.validID(hostID), initFrame.count <= 65_536 else {
            throw RemoteChannelError.invalidInput
        }
        var url = URLComponents(url: path(genesisHash, "probes"), resolvingAgainstBaseURL: false)!
        url.percentEncodedPath += "/" + hostID.utf8.map { String(format: "%%%02X", $0) }.joined()
        let (_, bytes) = try await perform(url: url.url!, method: "POST", body: initFrame)
        guard bytes.count <= 65_536 else { throw RemoteRecoveryTransportError.invalidResponse }
        _ = try Self.dictionary(bytes)
        return bytes
    }

    public func createEnrollment(_ invitation: RemoteDeviceEnrollmentInvitation, now: UInt64) async throws -> RemoteDeviceEnrollmentMailbox {
        try invitation.validate(issuer: invitation.issuer, owner: invitation.owner, station: stationOrigin, now: Self.enrollmentClock(now))
        let (_, bytes) = try await perform(url: enrollmentPath(invitation), method: "PUT",
            body: Self.encode(["expires": invitation.expires]), enrollmentErrors: true)
        return try enrollmentMailbox(bytes, invitation: invitation, now: now)
    }

    public func readEnrollment(_ invitation: RemoteDeviceEnrollmentInvitation, now: UInt64) async throws -> RemoteDeviceEnrollmentMailbox {
        try invitation.validate(issuer: invitation.issuer, owner: invitation.owner, station: stationOrigin, now: Self.enrollmentClock(now))
        let (_, bytes) = try await perform(url: enrollmentPath(invitation), method: "GET", enrollmentErrors: true)
        return try enrollmentMailbox(bytes, invitation: invitation, now: now)
    }

    public func submitEnrollment(_ request: RemoteDeviceEnrollmentRequest, invitation: RemoteDeviceEnrollmentInvitation,
        now: UInt64) async throws -> RemoteDeviceEnrollmentMailbox {
        try request.validate(invitation: invitation, now: Self.enrollmentClock(now))
        let (_, bytes) = try await perform(url: enrollmentPath(invitation), method: "POST",
            body: Self.encode(["stage": "request", "message": Self.object(request.json())]), enrollmentErrors: true)
        let mailbox = try enrollmentMailbox(bytes, invitation: invitation, now: now)
        guard mailbox.request == request else { throw RemoteRecoveryTransportError.invalidResponse }
        return mailbox
    }

    public func publishEnrollment(_ response: RemoteDeviceEnrollmentHandoff, request: RemoteDeviceEnrollmentRequest,
        invitation: RemoteDeviceEnrollmentInvitation, now: UInt64) async throws -> RemoteDeviceEnrollmentMailbox {
        _ = try RemoteDeviceEnrollmentHandoff(json: response.json(), invitation: invitation, request: request, now: Self.enrollmentClock(now))
        let (_, bytes) = try await perform(url: enrollmentPath(invitation), method: "POST",
            body: Self.encode(["stage": "response", "message": Self.object(response.json())]), enrollmentErrors: true)
        let mailbox = try enrollmentMailbox(bytes, invitation: invitation, now: now)
        guard mailbox.request == request, mailbox.response == response else { throw RemoteRecoveryTransportError.invalidResponse }
        return mailbox
    }

    public func cancelEnrollment(_ invitation: RemoteDeviceEnrollmentInvitation) async throws {
        do {
            let (_, bytes) = try await perform(url: enrollmentPath(invitation), method: "DELETE", enrollmentErrors: true)
            guard try Self.dictionary(bytes)["closed"] as? Bool == true else { throw RemoteRecoveryTransportError.invalidResponse }
        } catch RemoteDeviceEnrollmentTransportError.closed { return }
    }

    private func enrollmentPath(_ invitation: RemoteDeviceEnrollmentInvitation) throws -> URL {
        guard RemoteRecoveryKit.validHash(invitation.genesis),
              let id = RemoteRecoveryKit.decodeBase64URL(invitation.id, count: 32),
              RemoteRecoveryKit.base64URL(id) == invitation.id,
              // An invitation cannot redirect an existing account token.
              stationOrigin == invitation.station else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        return path(invitation.genesis, "device-enrollments/" + invitation.id)
    }

    private func enrollmentMailbox(_ bytes: Data, invitation: RemoteDeviceEnrollmentInvitation, now: UInt64) throws -> RemoteDeviceEnrollmentMailbox {
        let body = try Self.dictionary(bytes)
        guard Set(body.keys) == Set(["expires", "request", "response"]),
              let expires = body["expires"] as? NSNumber, CFGetTypeID(expires) != CFBooleanGetTypeID(),
              expires.stringValue == String(invitation.expires) else { throw RemoteRecoveryTransportError.invalidResponse }
        try invitation.validate(issuer: invitation.issuer, owner: invitation.owner, station: invitation.station, now: Self.enrollmentClock(now))
        let request = try body["request"].flatMap { $0 is NSNull ? nil : try RemoteDeviceEnrollmentRequest(json: Self.json($0), invitation: invitation, now: Self.enrollmentClock(now)) }
        let response: RemoteDeviceEnrollmentHandoff?
        if let object = body["response"], !(object is NSNull) {
            guard let request else { throw RemoteRecoveryTransportError.invalidResponse }
            response = try RemoteDeviceEnrollmentHandoff(json: Self.json(object), invitation: invitation, request: request, now: Self.enrollmentClock(now))
        } else { response = nil }
        return RemoteDeviceEnrollmentMailbox(expires: invitation.expires, request: request, response: response)
    }

    private static func enrollmentClock(_ wall: UInt64) -> HostClock { HostClock(wallMs: wall, monoMs: 0, bootId: "enrollment-http") }

    private func managerRequestURL(genesis: String, id: String? = nil) throws -> URL {
        guard RemoteRecoveryKit.validHash(genesis) else { throw RemoteRecoveryError.requiresReview }
        let collection = path(genesis, "manager-requests")
        guard let id else { return collection }
        guard RemoteRecoveryKit.decodeBase64URL(id, count: 32) != nil else { throw RemoteRecoveryError.requiresReview }
        return collection.appendingPathComponent(id)
    }

    func managerAccess(_ pending: RemoteManagerAccessRequest, method: String,
        cancellation: RemoteManagerAccessRequest.Decision? = nil) async throws -> Data {
        let request = pending.request.body
        guard request.station == stationOrigin else { throw RemoteRecoveryError.requiresReview }
        let url = try managerRequestURL(genesis: request.genesis, id: request.id)
        let body: Data?
        switch (method, cancellation) {
        case ("GET", nil): body = nil
        case ("PUT", nil): body = try JSONEncoder().encode(pending.request)
        case ("POST", let answer?): body = try JSONEncoder().encode(answer)
        default: throw RemoteRecoveryError.requiresReview
        }
        return try await perform(url: url, method: method, body: body, enrollmentErrors: true).1
    }

    /// Open requests verified against `log`, with times judged on Station's clock from the same reply. A row that isn't
    /// a signed request or fails verification is left out rather than hiding the others. A request made at a list head
    /// `log` doesn't have throws `requiresReview`, so the caller refreshes the list and asks again.
    @MainActor public func managerAccessInbox(log: MembershipLog, manager: String,
        check: () throws -> Void) async throws -> RemoteManagerInbox {
        struct Listing: Decodable {
            struct Notify: Decodable { let desktop: UInt64?; let mobile: UInt64? }
            struct Item: Decodable { let id: String; let notify: Notify }
            let now: UInt64
            let requests: [Item]
            let recently_expired: Bool?
        }
        try check()
        let genesis = log.genesisHash()
        let (_, data) = try await perform(url: managerRequestURL(genesis: genesis), method: "GET")
        try check()
        let listing = try JSONDecoder().decode(Listing.self, from: data)
        let ids = listing.requests.map(\.id)
        var recentlyExpired = listing.recently_expired == true
        guard ids.count <= 32, Set(ids).count == ids.count else { throw RemoteRecoveryTransportError.invalidResponse }
        var reviews = [RemoteManagerAccessReview]()
        // Inbox names are discovery hints. Only display a device after verifying its own signature.
        for id in ids {
            try check()
            guard let url = try? managerRequestURL(genesis: genesis, id: id) else { continue }
            let bytes: Data
            do { bytes = try await perform(url: url, method: "GET", enrollmentErrors: true).1 }
            catch RemoteDeviceEnrollmentTransportError.closed { recentlyExpired = true; continue }
            catch RemoteDeviceEnrollmentTransportError.conflict { continue }
            catch RemoteDeviceEnrollmentTransportError.notFound { continue }
            try check()
            guard let record = try? RemoteManagerAccessRequest.Record(bytes) else { continue }
            let body = record.request.body
            // A head this list never had may be newer. One it has passed belongs to a request that closed then.
            if body.account == log.accountId(), body.genesis == genesis, body.head != log.head().hash,
               !log.entries().contains(where: { (try? signedObjectInfo(json: $0).entryHash) == body.head }) {
                throw RemoteRecoveryError.requiresReview
            }
            do {
                if try record.resolution(in: log) != nil { continue }
                reviews.append(try RemoteManagerAccessReview(request: record.request, id: id, station: stationOrigin,
                    manager: manager, log: log, now: listing.now))
            } catch RemoteDeviceEnrollmentTransportError.closed { recentlyExpired = true }
              catch {}
        }
        let schedule = Dictionary(uniqueKeysWithValues: listing.requests.map {
            ($0.id, RemoteManagerNoticeSchedule(desktop: $0.notify.desktop, mobile: $0.notify.mobile))
        })
        return RemoteManagerInbox(now: listing.now, requests: reviews.sorted { ($0.expires, $0.id) < ($1.expires, $1.id) },
            recentlyExpired: recentlyExpired, schedule: schedule)
    }

    /// A desktop manager's presence: `active` while its user session is unlocked and awake. Answers the
    /// Station time it lasts until. A report Station already has a newer one for is not an error.
    @MainActor @discardableResult
    public func reportManagerPresence(log: MembershipLog, device: String, active: Bool, at: UInt64,
        sign: (Data) throws -> Data) async throws -> UInt64? {
        guard RemoteManagerHandoff.isManager(device, in: log), let key = log.member(deviceId: device)?.authKey else {
            throw RemoteRecoveryError.requiresReview
        }
        let body = RemoteManagerReport.presence(station: stationOrigin, log: log, device: device, at: at, active: active)
        let signed = try RemoteManagerReport.signed(body, label: RemoteManagerReport.presenceLabel, key: key, sign: sign)
        let url = path(log.genesisHash(), "manager-presence")
        let (status, data) = try await perform(url: url, method: "POST", body: JSONEncoder().encode(signed), allowConflict: true)
        guard status == 200 else { return nil }
        return try Self.dictionary(data)["until"] as? UInt64
    }

    /// Reports that this manager showed `review` to its active user. A request already decided or expired is not
    /// an error: its notices close anyway.
    @MainActor public func reportManagerSeen(_ review: RemoteManagerAccessReview, log: MembershipLog, at: UInt64,
        sign: (Data) throws -> Data) async throws {
        guard review.station == stationOrigin, let key = log.member(deviceId: review.manager)?.authKey,
              RemoteManagerHandoff.isManager(review.manager, in: log) else { throw RemoteRecoveryError.requiresReview }
        let body = try RemoteManagerReport.seen(review, log: log, at: at)
        let signed = try RemoteManagerReport.signed(body, label: RemoteManagerReport.seenLabel, key: key, sign: sign)
        let url = try managerRequestURL(genesis: log.genesisHash(), id: review.id).appendingPathComponent("seen")
        do { _ = try await perform(url: url, method: "POST", body: JSONEncoder().encode(signed), enrollmentErrors: true) }
        catch RemoteDeviceEnrollmentTransportError.conflict { return }
        catch RemoteDeviceEnrollmentTransportError.closed { return }
    }

    private func readManagerRecord(genesis: String, id: String) async throws -> RemoteManagerAccessRequest.Record {
        let url = try managerRequestURL(genesis: genesis, id: id)
        return try await RemoteManagerAccessRequest.Record(perform(url: url, method: "GET", enrollmentErrors: true).1)
    }

    @MainActor public func managerAccessResult(for review: RemoteManagerAccessReview, log: MembershipLog) async throws -> RemoteManagerAccessState? {
        guard review.station == stationOrigin else { throw RemoteRecoveryError.requiresReview }
        let record = try await readManagerRecord(genesis: log.genesisHash(), id: review.id)
        guard record.request == review.envelope else { throw RemoteRecoveryError.requiresReview }
        return try record.resolution(in: log)
    }

    @MainActor public func submitManagerDecision(_ decision: RemoteManagerAccessReview.Decision, for review: RemoteManagerAccessReview,
        signature: Data, log: MembershipLog) async throws -> RemoteManagerAccessState {
        guard review.station == stationOrigin else { throw RemoteRecoveryError.requiresReview }
        let url = try managerRequestURL(genesis: log.genesisHash(), id: review.id)
        let signed = try review.signed(decision, signature: signature, log: log)
        let bytes: Data
        do { bytes = try await perform(url: url, method: "POST", body: JSONEncoder().encode(signed), enrollmentErrors: true).1 }
        catch {
            try Task.checkCancellation()
            // POST may have committed before the reply was lost, or another manager may have won.
            if let winner = try await managerAccessResult(for: review, log: log) { return winner }
            throw error
        }
        let record = try RemoteManagerAccessRequest.Record(bytes)
        guard record.request == review.envelope, let resolution = try record.resolution(in: log) else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return resolution
    }

    private func managerHandoffURL(genesis: String, target: String) throws -> URL {
        guard RemoteRecoveryKit.validHash(genesis), RemoteRecoveryKit.validID(target) else { throw RemoteRecoveryError.requiresReview }
        return path(genesis, "manager-handoffs").appendingPathComponent(target)
    }

    /// The latest sealed handoff Station holds for `target`, or nil when there is none.
    @MainActor public func managerHandoff(log: MembershipLog, target: String) async throws -> RemoteManagerHandoff? {
        let url = try managerHandoffURL(genesis: log.genesisHash(), target: target)
        let data: Data
        do {
            data = try await perform(url: url, method: "GET", enrollmentErrors: true,
                maximumResponse: RemoteManagerHandoff.maximumBytes).1
        } catch RemoteDeviceEnrollmentTransportError.notFound { return nil }
        let handoff = try RemoteManagerHandoff(json: String(decoding: data, as: UTF8.self))
        guard handoff.target == target else { throw RemoteRecoveryTransportError.invalidResponse }
        return handoff
    }

    /// Exact retries are idempotent. A newer handoff from any manager wins over an older head.
    @MainActor public func publishManagerHandoff(_ handoff: RemoteManagerHandoff, log: MembershipLog) async throws {
        let url = try managerHandoffURL(genesis: log.genesisHash(), target: handoff.target)
        let data = try await perform(url: url, method: "PUT", body: Data(handoff.json().utf8), enrollmentErrors: true,
            maximumResponse: RemoteManagerHandoff.maximumBytes).1
        guard try RemoteManagerHandoff(json: String(decoding: data, as: UTF8.self)) == handoff else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
    }

    func send(url: URL, method: String, body: Data? = nil, enrollmentErrors: Bool = false) async throws -> (Int, Data) {
        try await perform(url: url, method: method, body: body, enrollmentErrors: enrollmentErrors)
    }

    private func path(_ genesis: String, _ suffix: String) -> URL {
        baseURL.appendingPathComponent(genesis, isDirectory: true).appendingPathComponent(suffix)
    }

    private func signed(_ request: URLRequest) async throws -> URLRequest {
        var request = request
        let token = try await accessToken()
        try Task.checkCancellation()
        guard !token.isEmpty, token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw RemoteRecoveryTransportError.authenticationRequired
        }
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        return request
    }

    private func perform(url: URL, method: String, body: Data? = nil, headers: [String: String] = [:],
        allowConflict: Bool = false, enrollmentErrors: Bool = false, refusals: Bool = false, timeout: TimeInterval? = nil,
        maximumResponse: Int = 262_144) async throws -> (Int, Data) {
        var request = URLRequest(url: url)
        if let timeout { request.timeoutInterval = timeout }
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request = try await signed(request)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (stream, response) = try await session.bytes(for: request)
        defer { stream.task.cancel() }
        guard let response = response as? HTTPURLResponse else { throw RemoteRecoveryTransportError.invalidResponse }
        if response.statusCode == 401 { throw RemoteRecoveryTransportError.authenticationRequired }
        if enrollmentErrors && [404, 409, 410, 429].contains(response.statusCode) {
            var data = Data()
            for try await byte in stream {
                guard data.count < 16_384 else { throw RemoteRecoveryTransportError.invalidResponse }
                data.append(byte)
            }
            let body = try Self.dictionary(data)
            let code = (body["error"] as? [String: Any])?["code"] as? String
            switch (response.statusCode, code) {
            case (404, "manager_request_not_found"), (404, "device_enrollment_not_found"), (404, "manager_handoff_not_found"),
                 (404, "manager_offer_not_found"), (404, "account_state_not_found"):
                throw RemoteDeviceEnrollmentTransportError.notFound
            case (404, "recovery_record_not_found"): throw RemoteRecoveryTransportError.recordNotFound
            case (409, "device_enrollment_conflict"), (409, "device_enrollment_request_required"): throw RemoteDeviceEnrollmentTransportError.conflict
            case (409, "manager_request_changed"), (409, "manager_handoff_changed"), (409, "manager_handoff_superseded"),
                 (409, "manager_offer_changed"), (409, "account_state_changed"):
                throw RemoteDeviceEnrollmentTransportError.conflict
            case (409, "account_state_superseded"): throw RemoteDeviceEnrollmentTransportError.superseded
            case (409, "manager_request_open"): throw RemoteManagerOfferError.requestOpen
            case (409, "manager_offer_open"): throw RemoteManagerOfferError.offerOpen
            case (410, "manager_request_expired"), (410, "device_enrollment_closed"), (410, "manager_offer_expired"):
                throw RemoteDeviceEnrollmentTransportError.closed
            case (429, "manager_request_limit"), (429, "device_enrollment_limit"), (429, "manager_offer_limit"):
                throw RemoteDeviceEnrollmentTransportError.limit
            default: throw RemoteRecoveryTransportError.invalidResponse
            }
        }
        if refusals && response.statusCode != 200 {
            var data = Data()
            for try await byte in stream where data.count < 16_384 { data.append(byte) }
            let error = (try? Self.dictionary(data))?["error"] as? [String: Any]
            throw RemoteStationRefusal(code: error?["code"] as? String ?? "unavailable")
        }
        if response.statusCode == 403 || response.statusCode == 404 {
            var data = Data()
            for try await byte in stream {
                guard data.count < 16_384 else { throw RemoteRecoveryTransportError.invalidResponse }
                data.append(byte)
            }
            let code = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? [String: Any]
            if response.statusCode == 404 {
                guard code?["code"] as? String == "recovery_record_not_found" else {
                    throw RemoteRecoveryTransportError.unavailable
                }
                throw RemoteRecoveryTransportError.recordNotFound
            }
            switch code?["code"] as? String {
            case "recovery_creator_not_registered": throw RemoteRecoveryTransportError.registrationRequired
            case "insufficient_scope": throw RemoteRecoveryTransportError.permissionRequired
            default: throw RemoteRecoveryTransportError.accessDenied
            }
        }
        guard response.statusCode == 200 || (allowConflict && response.statusCode == 409) else { throw RemoteRecoveryTransportError.unavailable }
        var data = Data()
        for try await byte in stream {
            guard data.count < maximumResponse else { throw RemoteRecoveryTransportError.invalidResponse }
            data.append(byte)
        }
        return (response.statusCode, data)
    }

    private static func page(_ bytes: Data) throws -> RemoteRecoveryLogPage {
        let object = try dictionary(bytes)
        guard let head = object["head"] as? [String: Any], let sequence = head["seq"] as? NSNumber,
              CFGetTypeID(sequence) != CFBooleanGetTypeID(), sequence.uint64Value <= 9_007_199_254_740_991,
              sequence.stringValue == String(sequence.uint64Value), let hash = head["hash"] as? String,
              RemoteRecoveryKit.validHash(hash), let entries = object["entries"] as? [Any], entries.count <= 64,
              object["more"] == nil || (object["more"] as? NSNumber).map({ CFGetTypeID($0) == CFBooleanGetTypeID() }) == true else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return try RemoteRecoveryLogPage(head: LogHead(seq: sequence.uint64Value, hash: hash), entries: entries.map(json),
            more: object["more"] as? Bool ?? false)
    }

    private static func dictionary(_ bytes: Data) throws -> [String: Any] {
        guard let text = String(data: bytes, encoding: .utf8), let value = try object(text) as? [String: Any] else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return value
    }
    private static func object(_ text: String) throws -> Any {
        try JSONSerialization.jsonObject(with: Data(canonicalJson(json: text).utf8))
    }
    private static func encode(_ object: Any) throws -> Data { Data(try json(object).utf8) }
    private static func json(_ object: Any) throws -> String {
        try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self))
    }
}
