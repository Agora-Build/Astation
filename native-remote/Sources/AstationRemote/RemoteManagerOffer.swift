import AtemClient
import Foundation

/// A current manager's offer of manager access to one enrolled device (designs/manager-offers.md). Only that
/// device's signed acceptance answers yes; the offering manager then publishes the role it signed with the offer.
public struct RemoteManagerOffer: Codable, Equatable, Sendable {
    public struct Body: Codable, Equatable, Sendable {
        public let station, account, genesis, head, id, manager, target, name: String
        public let created, expires: UInt64
    }

    struct Answer: Codable, Equatable, Sendable {
        let action: String
    }

    struct Decision: Codable, Equatable, Sendable {
        struct Body: Codable, Equatable, Sendable {
            let offer, signer: String
            let answer: Answer
        }
        let body: Body
        let sig: String
    }

    /// The signed offer and Station's first valid answer, if any.
    struct Record: Equatable {
        let offer: RemoteManagerOffer
        let decision: Decision?

        init(offer: RemoteManagerOffer, decision: Decision?) {
            self.offer = offer
            self.decision = decision
        }

        init(_ data: Data) throws {
            guard data.count <= 65_536, let text = String(data: data, encoding: .utf8),
                  let row = try JSONSerialization.jsonObject(with: Data(canonicalJson(json: text).utf8)) as? [String: Any],
                  Set(row.keys) == ["offer", "decision"], let signed = row["offer"] as? [String: Any],
                  let answer = row["decision"] else { throw RemoteDeviceEnrollmentError.invalidMessage }
            offer = try RemoteEnrollmentCoding.parse(RemoteManagerOffer.self, Self.canonical(signed))
            if answer is NSNull { decision = nil }
            else if let object = answer as? [String: Any] {
                decision = try RemoteEnrollmentCoding.parse(Decision.self, Self.canonical(object))
            } else { throw RemoteDeviceEnrollmentError.invalidMessage }
        }

        static func canonical(_ value: Any) throws -> String {
            try canonicalJson(json: String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self))
        }
    }

    public enum Outcome: String, Codable, Sendable {
        case accepted, declined, withdrawn
    }

    public let body: Body
    let sig: String

    static let label = "astation-manager-offer-v1"
    static let decisionLabel = "astation-manager-offer-decision-v1"
    static let lifetime: UInt64 = 300_000
    private static let maximumTime: UInt64 = 9_007_199_254_740_991

    public var id: String { body.id }
    public var target: String { body.target }
    public var expires: UInt64 { body.expires }
    public var digest: String {
        get throws { hashFields(fields: [Data(Self.label.utf8), Data(try RemoteEnrollmentCoding.json(body).utf8)]) }
    }

    static func input<T: Encodable>(_ label: String, _ body: T) throws -> Data {
        encodeFields(fields: [Data(label.utf8), Data(try RemoteEnrollmentCoding.json(body).utf8)])
    }

    /// 1 to 80 UTF-8 bytes, trimmed, with no control or format characters (Station's rule).
    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.utf8.count <= 80 && name.trimmingCharacters(in: .whitespacesAndNewlines) == name &&
            !name.unicodeScalars.contains { $0.properties.generalCategory == .control || $0.properties.generalCategory == .format }
    }

    private static func isManager(_ id: String, in log: MembershipLog) -> Bool {
        guard let member = log.member(deviceId: id) else { return false }
        return member.kind == "native" && member.status == .active && member.roles.contains("manage")
    }

    /// An active native member that doesn't manage and has keys a handoff can reach.
    static func canBecomeManager(_ id: String, in log: MembershipLog) -> Bool {
        guard let member = log.member(deviceId: id) else { return false }
        return member.kind == "native" && member.status == .active && !member.roles.contains("manage") &&
            member.authKey.alg == .p256 && member.encKey?.alg == .x25519
    }

    /// The devices a manager of `log` can offer manager access to.
    public static func candidates(in log: MembershipLog, manager: String) -> [String] {
        guard log.frozen() == nil, isManager(manager, in: log) else { return [] }
        return log.members().map(\.deviceId).filter { $0 != manager && canBecomeManager($0, in: log) }.sorted()
    }

    /// The offering manager's body for `target` at `log`'s head.
    public static func draft(station: String, log: MembershipLog, manager: String, target: String, name: String,
        now: UInt64) throws -> Body {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PortalIntegrationRecord.validOrigin(station), validName(name), now <= maximumTime - lifetime,
              candidates(in: log, manager: manager).contains(target) else { throw RemoteRecoveryError.requiresReview }
        return Body(station: station, account: log.accountId(), genesis: log.genesisHash(), head: log.head().hash,
            id: RemoteEnrollmentCoding.text(RemoteEnrollmentCoding.random()), manager: manager, target: target, name: name,
            created: now, expires: now + lifetime)
    }

    public static func signingInput(_ body: Body) throws -> Data { try input(label, body) }

    /// Wraps the manager's signature after checking it against the manager's listed key.
    public static func signed(_ body: Body, signature: Data, log: MembershipLog) throws -> Self {
        guard let manager = log.member(deviceId: body.manager) else { throw RemoteRecoveryError.requiresReview }
        let sig = RemoteEnrollmentCoding.text(signature)
        try RemoteManagerAccessRequest.verify(key: manager.authKey, sig: sig, input: signingInput(body))
        return Self(body: body, sig: sig)
    }

    /// Checks an offer against `log` as Station does, judging the deadline by Station's `now`. A closed offer
    /// throws `closed`; one made at another head, or that no longer fits the list, `requiresReview`.
    func verify(station: String, log: MembershipLog, now: UInt64) throws {
        let b = body
        guard b.station == station, PortalIntegrationRecord.validOrigin(station),
              RemoteRecoveryKit.decodeBase64URL(b.id, count: 32) != nil, Self.validName(b.name),
              b.created < b.expires, b.expires - b.created <= Self.lifetime, b.expires <= Self.maximumTime else {
            throw RemoteDeviceEnrollmentError.invalidMessage
        }
        guard now < b.expires else { throw RemoteDeviceEnrollmentTransportError.closed }
        guard b.account == log.accountId(), b.genesis == log.genesisHash(), b.head == log.head().hash, log.frozen() == nil,
              b.manager != b.target, Self.isManager(b.manager, in: log), Self.canBecomeManager(b.target, in: log),
              let manager = log.member(deviceId: b.manager) else { throw RemoteRecoveryError.requiresReview }
        try RemoteManagerAccessRequest.verify(key: manager.authKey, sig: sig, input: Self.signingInput(b))
    }

    /// The target's answer, before signing.
    func answer(_ action: Outcome) throws -> Decision.Body {
        guard action != .withdrawn else { throw RemoteRecoveryError.requiresReview }
        return .init(offer: try digest, signer: body.target, answer: .init(action: action == .accepted ? "accept" : "decline"))
    }

    /// A manager's withdrawal, before signing.
    func withdrawal(by manager: String) throws -> Decision.Body {
        .init(offer: try digest, signer: manager, answer: .init(action: "cancel"))
    }

    static func decisionInput(_ body: Decision.Body) throws -> Data { try input(decisionLabel, body) }

    /// Verifies Station's winning answer against `log`. The target's key never changes, so this holds after the role
    /// is published too.
    func outcome(of decision: Decision, in log: MembershipLog) throws -> Outcome {
        let d = decision.body
        guard try d.offer == digest, let signer = log.member(deviceId: d.signer), signer.kind == "native" else {
            throw RemoteDeviceEnrollmentError.invalidProof
        }
        let outcome: Outcome
        switch d.answer.action {
        case "accept" where d.signer == body.target: outcome = .accepted
        case "decline" where d.signer == body.target: outcome = .declined
        case "cancel" where signer.roles.contains("manage") || d.signer == body.manager: outcome = .withdrawn
        default: throw RemoteDeviceEnrollmentError.invalidProof
        }
        try RemoteManagerAccessRequest.verify(key: signer.authKey, sig: decision.sig, input: Self.decisionInput(d))
        return outcome
    }
}

/// What the offered device shows.
public enum RemoteManagerOfferState: Equatable, Sendable {
    case none
    case open(id: String, manager: String, name: String, expires: UInt64)
    case accepted(name: String)
    case declined, withdrawn, expired, changed
}

public enum RemoteManagerOfferAction: Equatable, Sendable {
    case refresh, accept(id: String), decline(id: String)
}

/// The offered device's side: find its open offer, answer it after the owner's confirmation, and reconcile a lost
/// reply from the saved signed answer.
enum RemoteManagerOfferAnswer {
    enum Journal: Codable {
        /// Saved before the POST, so a lost reply is read back or sent again unchanged.
        case answered(RemoteManagerOffer, RemoteManagerOffer.Decision)
        case resolved(head: String, name: String, outcome: String)
    }

    @MainActor
    static func update(_ action: RemoteManagerOfferAction, station: String, identity: RemoteAppleDeviceIdentity,
        log: MembershipLog, transport: RemoteRecoveryHTTP, store: RemoteRecoveryStore, now: () -> UInt64,
        check: () throws -> Void, confirm: (String) async -> Bool) async throws -> RemoteManagerOfferState {
        let device = identity.publicIdentity.deviceID
        func save(_ journal: Journal) throws {
            try check()
            try store.write(PropertyListEncoder().encode(journal))
        }
        func finish(_ offer: RemoteManagerOffer, _ state: RemoteManagerOfferState) throws -> RemoteManagerOfferState {
            let outcome: String
            switch state {
            case .accepted: outcome = "accepted"
            case .declined: outcome = "declined"
            case .withdrawn: outcome = "withdrawn"
            case .expired: outcome = "expired"
            case .changed: outcome = "changed"
            case .none, .open: return state
            }
            try save(.resolved(head: log.head().hash, name: offer.body.name, outcome: outcome))
            return state
        }
        func resolved(_ offer: RemoteManagerOffer, _ record: RemoteManagerOffer.Record) throws -> RemoteManagerOfferState? {
            guard record.offer == offer else { throw RemoteRecoveryTransportError.invalidResponse }
            guard let decision = record.decision else { return nil }
            switch try offer.outcome(of: decision, in: log) {
            case .accepted: return .accepted(name: offer.body.name)
            case .declined: return .declined
            case .withdrawn: return .withdrawn
            }
        }
        /// Sends the saved answer, or reads the winner when Station already has one.
        func send(_ offer: RemoteManagerOffer, _ decision: RemoteManagerOffer.Decision) async throws -> RemoteManagerOfferState {
            do {
                var record = try await transport.managerOfferRecord(offer)
                try check()
                if record.decision == nil {
                    do { record = try await transport.answerManagerOffer(offer, decision: decision) }
                    catch RemoteDeviceEnrollmentTransportError.conflict {
                        // Another answer won between the read and this one.
                        record = try await transport.managerOfferRecord(offer)
                    }
                    try check()
                }
                guard let state = try resolved(offer, record) else { throw RemoteRecoveryTransportError.invalidResponse }
                return try finish(offer, state)
            } catch RemoteDeviceEnrollmentTransportError.closed { return try finish(offer, .expired) }
              catch RemoteDeviceEnrollmentTransportError.notFound { return try finish(offer, .expired) }
              catch RemoteDeviceEnrollmentTransportError.conflict { return try finish(offer, .changed) }
        }

        try check()
        if let bytes = try store.read() {
            switch try PropertyListDecoder().decode(Journal.self, from: bytes) {
            case .answered(let offer, let decision):
                guard offer.body.target == device, offer.body.station == station, offer.body.genesis == log.genesisHash()
                else { throw RemoteRecoveryError.invalidCheckpoint }
                let state = try await send(offer, decision)
                switch action {
                case .refresh: return state
                case .accept(let id), .decline(let id): if id == offer.id { return state }
                }
            case .resolved(let head, let name, let outcome):
                // An acceptance stands until the role is on the list or the list moves on.
                if outcome == "accepted", head == log.head().hash, action == .refresh { return .accepted(name: name) }
            }
        }
        let (stationNow, offers) = try await transport.managerOffers(log: log)
        try check()
        let mine = offers.filter { $0.body.target == device }.compactMap { offer -> RemoteManagerOffer? in
            (try? offer.verify(station: station, log: log, now: stationNow)) == nil ? nil : offer
        }
        switch action {
        case .refresh:
            guard let offer = mine.first else { return .none }
            return .open(id: offer.id, manager: offer.body.manager, name: offer.body.name, expires: offer.expires)
        case .accept(let id), .decline(let id):
            guard let offer = mine.first(where: { $0.id == id }) else {
                // Closed since it was shown: read how.
                do {
                    let record = try await transport.managerOfferRecord(genesis: log.genesisHash(), id: id)
                    try check()
                    guard record.offer.body.target == device, let state = try resolved(record.offer, record) else {
                        return .changed
                    }
                    return state
                } catch RemoteDeviceEnrollmentTransportError.closed { return .expired }
                  catch RemoteDeviceEnrollmentTransportError.notFound { return .expired }
                  catch RemoteDeviceEnrollmentTransportError.conflict { return .changed }
            }
            var answer = RemoteManagerOffer.Outcome.declined
            if case .accept = action {
                answer = .accepted
                guard await confirm(offer.body.name) else { throw RemoteOwnerAuthenticationError.denied }
                try check()
                guard now() < offer.expires else { return .expired }
            }
            let decision = try identity.answerManagerOffer(offer, answer, log: log)
            try save(.answered(offer, decision))
            return try await send(offer, decision)
        }
    }
}

extension RemoteRecoveryHTTP {
    private func managerOfferURL(genesis: String, id: String? = nil) throws -> URL {
        guard RemoteRecoveryKit.validHash(genesis) else { throw RemoteRecoveryError.requiresReview }
        let collection = baseURL.appendingPathComponent(genesis, isDirectory: true).appendingPathComponent("manager-offers")
        guard let id else { return collection }
        guard RemoteRecoveryKit.decodeBase64URL(id, count: 32) != nil else { throw RemoteRecoveryError.requiresReview }
        return collection.appendingPathComponent(id)
    }

    /// Station's clock and its open offers. Rows that don't parse are left out; callers verify the rest.
    @MainActor func managerOffers(log: MembershipLog) async throws -> (now: UInt64, offers: [RemoteManagerOffer]) {
        let (_, data) = try await send(url: managerOfferURL(genesis: log.genesisHash()), method: "GET")
        guard let row = try JSONSerialization.jsonObject(with: Data(canonicalJson(json: String(decoding: data, as: UTF8.self)).utf8))
                as? [String: Any], let now = row["now"] as? NSNumber, CFGetTypeID(now) != CFBooleanGetTypeID(),
              let rows = row["offers"] as? [Any], rows.count <= 32 else { throw RemoteRecoveryTransportError.invalidResponse }
        let offers = rows.compactMap { try? RemoteEnrollmentCoding.parse(RemoteManagerOffer.self, RemoteManagerOffer.Record.canonical($0)) }
        return (now.uint64Value, offers)
    }

    @MainActor func managerOfferRecord(_ offer: RemoteManagerOffer) async throws -> RemoteManagerOffer.Record {
        guard offer.body.station == controlStationOrigin else { throw RemoteRecoveryError.requiresReview }
        let record = try await managerOfferRecord(genesis: offer.body.genesis, id: offer.id)
        guard record.offer == offer else { throw RemoteRecoveryTransportError.invalidResponse }
        return record
    }

    @MainActor func managerOfferRecord(genesis: String, id: String) async throws -> RemoteManagerOffer.Record {
        let url = try managerOfferURL(genesis: genesis, id: id)
        let record = try RemoteManagerOffer.Record(await send(url: url, method: "GET", enrollmentErrors: true).1)
        guard record.offer.id == id, record.offer.body.genesis == genesis, record.offer.body.station == controlStationOrigin else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        return record
    }

    /// The verified answer that won, or nil while the offer is open. `notFound`, `closed` and `conflict` mean Station no
    /// longer has it, it expired unanswered, or the list moved on.
    @MainActor public func managerOfferOutcome(_ offer: RemoteManagerOffer, log: MembershipLog) async throws
        -> RemoteManagerOffer.Outcome? {
        try await managerOfferRecord(offer).decision.map { try offer.outcome(of: $0, in: log) }
    }

    /// Creates the offer, or after a lost reply finds the same one. Answers what has already won, if anything.
    @MainActor @discardableResult
    public func publishManagerOffer(_ offer: RemoteManagerOffer, log: MembershipLog) async throws -> RemoteManagerOffer.Outcome? {
        try await createManagerOffer(offer).decision.map { try offer.outcome(of: $0, in: log) }
    }

    /// A manager's withdrawal, signed by `sign`. When another answer won first, that answer is returned.
    @MainActor public func withdrawManagerOffer(_ offer: RemoteManagerOffer, manager: String, log: MembershipLog,
        sign: (Data) throws -> Data) async throws -> RemoteManagerOffer.Outcome {
        let body = try offer.withdrawal(by: manager)
        let decision = RemoteManagerOffer.Decision(body: body,
            sig: RemoteEnrollmentCoding.text(try sign(RemoteManagerOffer.decisionInput(body))))
        let record: RemoteManagerOffer.Record
        do { record = try await answerManagerOffer(offer, decision: decision) }
        catch RemoteDeviceEnrollmentTransportError.conflict { record = try await managerOfferRecord(offer) }
        guard let winner = record.decision else { throw RemoteRecoveryTransportError.invalidResponse }
        return try offer.outcome(of: winner, in: log)
    }

    /// An exact retry gets the same receipt.
    @MainActor func createManagerOffer(_ offer: RemoteManagerOffer) async throws -> RemoteManagerOffer.Record {
        guard offer.body.station == controlStationOrigin else { throw RemoteRecoveryError.requiresReview }
        let url = try managerOfferURL(genesis: offer.body.genesis, id: offer.id)
        let record = try RemoteManagerOffer.Record(await send(url: url, method: "PUT", body: JSONEncoder().encode(offer),
            enrollmentErrors: true).1)
        guard record.offer == offer else { throw RemoteRecoveryTransportError.invalidResponse }
        return record
    }

    @MainActor func answerManagerOffer(_ offer: RemoteManagerOffer, decision: RemoteManagerOffer.Decision) async throws
        -> RemoteManagerOffer.Record {
        guard offer.body.station == controlStationOrigin else { throw RemoteRecoveryError.requiresReview }
        let url = try managerOfferURL(genesis: offer.body.genesis, id: offer.id)
        let record = try RemoteManagerOffer.Record(await send(url: url, method: "POST", body: JSONEncoder().encode(decision),
            enrollmentErrors: true).1)
        guard record.offer == offer else { throw RemoteRecoveryTransportError.invalidResponse }
        return record
    }
}

extension RemoteAppleDeviceIdentity {
    /// The offered device's own answer, signed only for an offer naming it while its listed keys are its own.
    func answerManagerOffer(_ offer: RemoteManagerOffer, _ answer: RemoteManagerOffer.Outcome, log: MembershipLog) throws
        -> RemoteManagerOffer.Decision {
        let device = publicIdentity
        guard offer.body.target == device.deviceID, let member = log.member(deviceId: device.deviceID),
              member.authKey == device.authKey, member.encKey == device.encryptionKey else {
            throw RemoteDeviceIdentityError.invalidIdentity
        }
        let body = try offer.answer(answer)
        return .init(body: body, sig: try signManagerOfferAnswer(body))
    }
}

public enum RemoteManagerOfferError: LocalizedError, Equatable {
    /// The device asked for manager access itself; review its request instead.
    case requestOpen
    /// A manager offered this device manager access; answer the offer instead.
    case offerOpen
    /// This phone's own offer is still open, so it signs no other list change.
    case offerWaiting

    public var errorDescription: String? {
        switch self {
        case .requestOpen: return "This device asked for manager access. Review its request in Review Manager Requests instead."
        case .offerOpen: return "A manager offered this device manager access. Check again to answer the offer."
        case .offerWaiting:
            return "You offered manager access to a device. Withdraw the offer or wait for it to end, then try again."
        }
    }
}
