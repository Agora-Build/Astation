import AtemClient
import Foundation

public struct RemoteStationBindingReceipt: Codable, Equatable, Sendable {
    public let account: String
    public let accountId: String
    public let genesisHash: String
    public let bindingId: String
    public let version: UInt64
    public let bindingState: String

    func json() throws -> String {
        try canonicalJson(json: String(decoding: JSONEncoder().encode(self), as: UTF8.self))
    }

    static func read(_ text: String, accountID: String, genesis: String) throws -> Self {
        guard text.utf8.count <= 4096 else { throw AccountLoginError.invalidResponse }
        let canonical = try canonicalJson(json: text)
        let receipt = try JSONDecoder().decode(Self.self, from: Data(canonical.utf8))
        guard try receipt.json() == canonical,
              receipt.accountId == accountID, receipt.genesisHash == genesis,
              RemoteRecoveryKit.validID(receipt.bindingId), (1...256).contains(receipt.account.utf8.count),
              receipt.account.utf8.allSatisfy({ (0x21...0x7e).contains($0) }),
              (1...9_007_199_254_740_991).contains(receipt.version),
              receipt.bindingState == "bound" else { throw AccountLoginError.invalidResponse }
        return receipt
    }
}

public enum RemoteStationBindingError: LocalizedError, Equatable {
    case expiredWithoutCommit, awaitingReceipt, otherOwner
    case featureUnavailable, requestRefused, stationBusy, stationUnavailable
    public var errorDescription: String? {
        switch self {
        case .expiredWithoutCommit: return "Station didn’t record this in time. Try again."
        case .awaitingReceipt: return "Station hasn’t confirmed this yet. Astation checks again by itself."
        case .otherOwner: return "One of your hosts still belongs to another Agora.Build account at this Station."
        case .featureUnavailable: return "This Station can’t record who owns your hosts yet."
        case .requestRefused: return "Station didn’t record this account as your hosts’ owner. Try again."
        case .stationBusy: return "Station is busy. Try again shortly."
        case .stationUnavailable: return "The selected Station is unavailable. Try again when it is reachable."
        }
    }
}

/// Records at Station which Agora.Build account owns a device list's hosts, once for each list. The account session
/// comes from the caller before the request, so the Station's challenge can't choose it.
@MainActor
public struct RemoteStationBindingApproval {
    /// Only the confirmed flow can hand this request to the manager key.
    @MainActor
    public final class ApprovedKeyRequest {
        private var request: SignRequest?
        fileprivate init(_ request: SignRequest) { self.request = request }

        public func consume() throws -> SignRequest {
            guard let request else { throw RemoteRecoveryError.confirmationRequired }
            self.request = nil
            return request
        }

        fileprivate func invalidate() { request = nil }
    }

    private let origin: String
    private let http: AccountOIDCHTTP

    /// The Stations that keep owners.
    public nonisolated static func serves(_ origin: String) -> Bool {
        ["https://station-dev.agora.build", "https://station.agora.build"].contains(origin)
    }

    public init(origin: String, http: AccountOIDCHTTP = AccountURLSessionHTTP(maximumResponseBytes: 8192)) throws {
        guard Self.serves(origin) else { throw AccountLoginError.configuration }
        self.origin = origin
        self.http = http
    }

    private func accepts(_ config: AccountOIDCConfiguration) -> Bool {
        config.resource == origin && config.apiScopes.contains("astation.remote") &&
            (config.clientID == "astation" || config.mobileRedirectURI != nil)
    }

    /// The signed record that `session`'s account owns the list, for `submit`.
    public func prove(session: AccountLoginSession, managerID: String, membership: () throws -> MembershipLog,
        now: () -> UInt64, current: () -> Bool, confirm: () async throws -> Bool,
        sign: (ApprovedKeyRequest, PublicKeyData) throws -> Data) async throws -> String {
        let manager = "member:" + managerID
        let config = session.configuration
        guard session.expiresAt.timeIntervalSince1970 * 1000 > Double(now()),
              accepts(config),
              !session.accessToken.isEmpty, let seconds = session.authenticatedAt, seconds >= 0 else {
            throw AccountLoginError.freshProofUnavailable
        }
        guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
        let log = try membership()
        let anchor = try RemoteVerifierReportAnchor(log: log)
        let head = log.head()
        let claims = AuthClaims(issuer: config.issuer, subject: session.subject, authTime: UInt64(seconds))
        let url = URL(string: origin + "/agora-build/v1/logs/" + anchor.genesisHash + "/binding/challenge")!
        var call = URLRequest(url: url)
        call.httpMethod = "POST"
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        call.setValue("Bearer " + session.accessToken, forHTTPHeaderField: "Authorization")
        call.httpBody = try JSONSerialization.data(withJSONObject: ["action": "bind",
            "account_id": anchor.accountID, "head": ["seq": head.seq, "hash": head.hash] as [String: Any],
            "signer": manager, "expected_binding": ["state": "never_bound"]])
        let (bytes, status) = try await http.send(call)
        guard status == 200 else { throw Self.error(for: status, body: bytes) }
        guard bytes.count <= 4096, let wire = String(data: bytes, encoding: .utf8) else {
            throw AccountLoginError.invalidResponse
        }
        let challenge = try parseStationBindingChallenge(challengeJson: wire)
        guard challenge.action == .bind, challenge.expectedBinding == .neverBound, challenge.head == head else {
            throw AccountLoginError.changed
        }
        func checkedRequest() throws -> (StationBindingRequest, MembershipLog, PublicKeyData) {
            let clock = now()
            // Not before `issuedAt`: the reply can arrive earlier than that on a clock slightly behind the Station's.
            guard current(), !Task.isCancelled, clock < challenge.expiresAt,
                  session.expiresAt.timeIntervalSince1970 * 1000 > Double(clock) else { throw AccountLoginError.changed }
            let latest = try membership()
            try anchor.require(latest)
            guard latest.head() == head, let key = latest.member(deviceId: managerID)?.authKey else {
                throw AccountLoginError.changed
            }
            return (try StationBindingRequest(log: latest, challengeJson: wire, signer: manager, origin: origin,
                expected: claims, keyId: managerID, nowMs: clock), latest, key)
        }
        let (held, _, key) = try checkedRequest()
        guard try await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        let (checked, _, currentKey) = try checkedRequest()
        guard key == currentKey, checked.signRequest() == held.signRequest() else { throw AccountLoginError.changed }
        let approved = ApprovedKeyRequest(held.signRequest())
        defer { approved.invalidate() }
        let signature = try sign(approved, key)
        let proof = try held.finish(signature: signature)
        let (_, latest, _) = try checkedRequest()
        guard try verifyStationBinding(log: latest, proofJson: proof, expectedChallengeJson: wire, nowMs: now()).atHead else {
            throw AccountLoginError.changed
        }
        return proof
    }

    private static func error(for status: Int, body: Data) -> Error {
        if status == 401 { return AccountLoginError.signInRequired }
        let reply = body.count <= 4096 ? try? canonicalJson(json: String(decoding: body, as: UTF8.self)) : nil
        switch (status, reply) {
        case (503, #"{"error":{"code":"host_work_not_verified"}}"#): return RemoteStationBindingError.featureUnavailable
        case (409, #"{"error":{"code":"binding_unavailable"}}"#): return RemoteStationBindingError.requestRefused
        case (429, #"{"error":{"code":"binding_busy"}}"#): return RemoteStationBindingError.stationBusy
        default: return RemoteStationBindingError.stationUnavailable
        }
    }

    /// Sends a proof. `retry` sends one whose answer was lost: Station returns its receipt even after the challenge
    /// expired when the first request was recorded, and `expiredWithoutCommit` when it wasn't.
    public func submit(proof: String, session: AccountLoginSession, accountID: String, genesisHash: String, retry: Bool,
                       now: () -> UInt64, current: () -> Bool) async throws -> RemoteStationBindingReceipt {
        guard proof.utf8.count <= 16_384, current(), !Task.isCancelled,
              accepts(session.configuration), !session.accessToken.isEmpty,
              session.expiresAt.timeIntervalSince1970 * 1000 > Double(now()) else { throw AccountLoginError.changed }
        let object = try JSONSerialization.jsonObject(with: Data(canonicalJson(json: proof).utf8)) as? [String: Any]
        guard let body = object?["body"] as? [String: Any] else { throw AccountLoginError.invalidResponse }
        let bytes = try JSONSerialization.data(withJSONObject: body)
        let challenge = try parseStationBindingChallenge(challengeJson: String(decoding: bytes, as: UTF8.self))
        guard challenge.origin == origin, challenge.issuer == session.configuration.issuer,
              challenge.subject == session.subject, challenge.action == .bind, challenge.expectedBinding == .neverBound,
              challenge.accountId == accountID, challenge.genesisHash == genesisHash else { throw AccountLoginError.changed }
        let base = URL(string: origin + "/agora-build/v1/logs/" + genesisHash + "/binding/")!
        var call = URLRequest(url: base.appendingPathComponent(retry ? "receipt" : "commit"))
        call.httpMethod = "POST"
        call.setValue("application/json", forHTTPHeaderField: "Content-Type")
        call.setValue("Bearer " + session.accessToken, forHTTPHeaderField: "Authorization")
        call.httpBody = Data(proof.utf8)
        func originalSession() -> Bool {
            guard let authTime = session.authenticatedAt else { return false }
            return UInt64(exactly: authTime) == challenge.authTime
        }
        guard retry || originalSession() else { throw AccountLoginError.changed }
        var inspecting = retry
        let data: Data
        while true {
            let clock = now()
            guard current(), !Task.isCancelled, session.expiresAt.timeIntervalSince1970 * 1000 > Double(clock) else {
                throw AccountLoginError.changed
            }
            if clock >= challenge.expiresAt { inspecting = true }
            call.url = base.appendingPathComponent(inspecting ? "receipt" : "commit")
            let (reply, status) = try await http.send(call)
            guard current(), !Task.isCancelled else { throw AccountLoginError.changed }
            if status == 200 { data = reply; break }
            if inspecting && status == 410 && (try? canonicalJson(json: String(decoding: reply, as: UTF8.self))) == #"{"error":{"code":"binding_proof_expired"}}"# {
                throw RemoteStationBindingError.expiredWithoutCommit
            }
            guard status == 202 else { throw Self.error(for: status, body: reply) }
            let response = try canonicalJson(json: String(decoding: reply, as: UTF8.self))
            guard inspecting else {
                guard response == #"{"awaiting_consent":true}"# else { throw AccountLoginError.invalidResponse }
                throw RemoteStationBindingError.otherOwner
            }
            guard response == #"{"pending":true}"#, originalSession() else { throw AccountLoginError.changed }
            guard now() < challenge.expiresAt else { throw RemoteStationBindingError.awaitingReceipt }
            inspecting = false
        }
        guard data.count <= 4096, let text = String(data: data, encoding: .utf8) else {
            throw AccountLoginError.invalidResponse
        }
        let receipt = try RemoteStationBindingReceipt.read(text, accountID: accountID, genesis: genesisHash)
        guard receipt.account == session.subject, receipt.version == 1 else { throw AccountLoginError.invalidResponse }
        return receipt
    }
}
