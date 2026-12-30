import AtemClient
import Foundation

/// A phone's custody keys: `enc` opens the copies sealed to it, and the auth key signs reads (routine), grants (only
/// with the owner's approval of an unlock) and host lock statements.
public protocol RemotePhoneCustodyKeys: AppKeyProvider {
    var keyID: String { get }
    var approval: RemoteUnlockGrantApproval { get }
    func signRead(_ input: Data) throws -> Data
    /// `confirmed`: the owner has just confirmed this statement, as a fresh request needs.
    func signLock(_ request: SignRequest, confirmed: Bool) throws -> Data
}

public final class RemotePhoneCustodyKeyProvider: RemotePhoneCustodyKeys, @unchecked Sendable {
    public static let encKeyID = "enc"
    public let keyID: String
    public let approval = RemoteUnlockGrantApproval()
    private let identity: RemoteAppleDeviceIdentity
    private let signing: Data
    private let encryption: Data

    @MainActor public init(identity: RemoteAppleDeviceIdentity, keyID: String? = nil) {
        self.identity = identity
        self.keyID = keyID ?? identity.publicIdentity.deviceID
        signing = identity.publicIdentity.authKey.raw
        encryption = identity.publicIdentity.encryptionKey.raw
    }

    /// The core calls back on the thread that called it; the identity lives on the main actor.
    private func onMain<T>(_ work: @MainActor () throws -> T) throws -> T {
        if Thread.isMainThread { return try MainActor.assumeIsolated(work) }
        return try DispatchQueue.main.sync { try MainActor.assumeIsolated(work) }
    }

    public func publicKey(keyId: String) throws -> PublicKeyData {
        switch keyId {
        case keyID: return PublicKeyData(alg: .p256, raw: signing)
        case Self.encKeyID: return PublicKeyData(alg: .x25519, raw: encryption)
        default: throw ProviderError.UnknownKey
        }
    }

    public func sign(request: SignRequest) throws -> Data {
        guard request.keyId == keyID else { throw ProviderError.UnknownKey }
        do {
            return try RemoteP256Signature.normalize(onMain { try identity.signUnlockGrant(request, approval: approval) })
        } catch { throw ProviderError.Failed(reason: error.localizedDescription) }
    }

    public func signRead(_ input: Data) throws -> Data { try onMain { try identity.signCustodyRead(input) } }

    public func signLock(_ request: SignRequest, confirmed: Bool) throws -> Data {
        try onMain { try identity.signHostLock(request, keyID: keyID, confirmed: confirmed) }
    }

    public func x25519(keyId: String, peer: Data) throws -> Data { throw ProviderError.UnknownKey }

    public func hpkeOpen(keyId: String, enc: Data, ct: Data, info: Data, aad: Data) throws -> Data {
        guard keyId == Self.encKeyID else { throw ProviderError.UnknownKey }
        do { return try onMain { try identity.openCustody(enc: enc, ct: ct, info: info, aad: aad) } }
        catch ProviderError.OpenFailed { throw ProviderError.OpenFailed }
        catch { throw ProviderError.Failed(reason: error.localizedDescription) }
    }
}

/// The `ask` beside an `unlockRequest` on an Astation link. Its machine proof isn't read: what comes over a link always
/// asks a person.
public struct RemoteLinkUnlockAsk: Decodable, Equatable, Sendable {
    public let ask: UnlockAsk

    private enum CodingKeys: String, CodingKey {
        case by
        case session = "session_id"
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        let by: UnlockAskedBy
        switch (try fields.decode(String.self, forKey: .by), try fields.decodeIfPresent(String.self, forKey: .session)) {
        case ("auto", nil): by = .auto
        case ("person", nil): by = .person
        case ("session", let id?) where RemoteRecoveryKit.validID(id): by = .session(sessionId: id)
        default: throw DecodingError.dataCorruptedError(forKey: .by, in: fields, debugDescription: "by")
        }
        ask = UnlockAsk(by: by, machine: nil)
    }
}

/// The custody messages on a host's home link (Atem `websocket_client.rs`): a request names its
/// `unlock_id`, and every answer echoes it.
public enum RemoteCustodyLink {
    public struct Request: Equatable, Sendable {
        public let statement: Data
        public let signature: Data
        public let unlockID: String
        public let ask: UnlockAsk
    }

    /// A request under `unlock_id`; fields that don't read reach the custodian empty, to be refused `bad_request`.
    public static func request(_ data: Data) -> Request? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = object["unlock_id"] as? String else { return nil }
        func bytes(_ key: String) -> Data? {
            guard let text = object[key] as? String, let value = Data(base64Encoded: text),
                  value.base64EncodedString() == text else { return nil }
            return value
        }
        struct Asked: Decodable { let ask: RemoteLinkUnlockAsk }
        guard let statement = bytes("request"), let signature = bytes("signature"),
              let ask = (try? JSONDecoder().decode(Asked.self, from: data))?.ask.ask else {
            return Request(statement: Data(), signature: Data(), unlockID: id, ask: UnlockAsk(by: .person, machine: nil))
        }
        return Request(statement: statement, signature: signature, unlockID: id, ask: ask)
    }

    public static func code(_ code: UnlockDeniedCode) -> String {
        switch code {
        case .notACustodian: return "not_a_custodian"
        case .badRequest: return "bad_request"
        case .noCustody: return "no_custody"
        case .storageKidNotCurrent: return "storage_kid_not_current"
        case .time: return "time"
        case .copyTooOld: return "copy_too_old"
        case .ownerDenied: return "owner_denied"
        }
    }

    /// `unlockGrant` or `unlockDenied`, with the request's `unlock_id`.
    public static func answer(_ body: UnlockAnswerBody, unlockID: String) throws -> Data {
        var data: [String: Any] = ["unlock_id": unlockID]
        let type: String
        switch body {
        case .grant(let wire):
            type = "unlockGrant"
            data["grant"] = ["statement": wire.statement.base64EncodedString(), "signature": wire.signature.base64EncodedString()]
            data["encapped_key"] = wire.encappedKey.base64EncodedString()
            data["ciphertext"] = wire.ciphertext.base64EncodedString()
        case .denied(let denied):
            type = "unlockDenied"
            data["reason"] = denied.reason
            data["code"] = code(denied.code)
            if denied.revoked == true { data["revoked"] = true }
            if let held = denied.held { data["held"] = ["storage_kid": held.storageKid, "epoch": held.epoch] }
        }
        return try JSONSerialization.data(withJSONObject: ["type": type, "data": data], options: [.sortedKeys])
    }
}

/// A channel the phone opened for an unlock (`host.unlock`), a key need (`host.keys`) or an agent's request (`host.creds`).
@MainActor
public protocol RemotePhoneUnlockChannel: RemoteUnlockChannel {
    func sendKeys(_ operation: RemoteAgentOperation) -> String?
    /// Every other operation: its id.
    func perform(_ operation: RemoteAgentOperation) throws -> String
    /// The host's sessions, once `list` is answered.
    var sessions: [SessionInfo] { get }
}

extension RemotePhoneUnlockChannel {
    public func sendKeys(_ operation: RemoteAgentOperation) -> String? { nil }
    public func perform(_ operation: RemoteAgentOperation) throws -> String { throw RemoteChannelError.notReady }
    public var sessions: [SessionInfo] { [] }
}

extension RemoteRelayClient: RemotePhoneUnlockChannel {
    public func close() { disconnect() }
}

/// The phone as an unlock and key custodian (e2e-encryption.md "Unlock custody (#234)", "K rotation v2"). Unlock
/// requests arrive on a
/// paired host's home link (`unlockRequest` with `unlock_id`) and, from the Station's hints polled while
/// the app is in front, through `unlock_get` on this phone's channel to the host, or on one it opens by itself for the
/// unlock alone (`RemoteUnlockChannels`). The host's pages show each, and lock and unlock a host here.
@MainActor
public final class RemotePhoneCustody {
    public struct Scope: Equatable, Sendable {
        public let account: String
        public let genesis: String
        public let device: String
        public let station: String
        public init(account: String, genesis: String, device: String, station: String) {
            self.account = account; self.genesis = genesis; self.device = device; self.station = station
        }
    }

    public struct Environment {
        public var scope: @MainActor () -> Scope?
        public var log: @MainActor () throws -> MembershipLog
        public var refreshLog: @MainActor () async throws -> MembershipLog
        public var station: @MainActor (Scope) throws -> RemoteHostLockStation
        public var keys: @MainActor (Scope) throws -> RemotePhoneCustodyKeys
        public var store: @MainActor (Scope) throws -> (read: () throws -> Data?, write: (Data) throws -> Void)
        /// Sends an answer on the home link it arrived on; false once that link is gone.
        public var sendLink: @MainActor (_ link: String, _ unlockID: String, UnlockAnswerBody) -> Bool
        /// Opens this phone's own channel to `host` for what the owner asked for (a routine owner confirmation signs it).
        public var connect: @MainActor (_ host: String, _ events: @escaping @MainActor (RemoteAgentChannel.Event) -> Void)
            async throws -> RemotePhoneUnlockChannel
        /// The same channel only when the routine confirmation is still live: it never asks the owner. A key need
        /// is silent.
        public var connectQuietly: @MainActor (_ host: String, _ events: @escaping @MainActor (RemoteAgentChannel.Event) -> Void)
            async throws -> RemotePhoneUnlockChannel
        /// A channel that only answers an unlock, opened with nobody asked.
        public var connectForUnlock: RemoteUnlockChannels.Open
        /// K rotation v2: the account keys this phone holds by kid, its key book's store, its routine key signer and
        /// the Station's copies of the managers' states.
        public var accountKeys: @MainActor (Scope) throws -> [String: Data]
        public var keyBook: @MainActor (Scope) throws -> (read: () throws -> Data?, write: (Data) throws -> Void)
        public var keySigner: @MainActor (Scope) throws -> RemoteKeySigner
        public var keyStation: @MainActor (Scope) throws -> RemoteKeyStation
        /// `RemoteKeyController.Environment.reseal`.
        public var reseal: (@MainActor (Scope, MembershipLog, _ kid: String, _ retired: Set<String>, _ deleting: Int) async throws -> Int)?
        /// Each foreground poll: a rotation that is due runs, by rule and silently.
        public var rotateIfDue: @MainActor () -> Void
        public var hostName: @MainActor (_ host: String) -> String?
        /// A promoted manager's handed-on copies (`RemotePhoneEnrollment.custodyBridge`), until `bridgeTaken`.
        public var bridge: @MainActor (MembershipLog) throws -> (handing: String, bridges: [RemoteCustodyBridge])?
        public var bridgeTaken: @MainActor (MembershipLog) throws -> Void
        /// The owner's Face ID, Touch ID or passcode for one unlock.
        public var authenticate: @MainActor (_ reason: String) async -> Bool
        /// The separate confirmation of a key copy older than 7 days.
        public var releaseOldKey: @MainActor (_ host: String, UnlockStaleKey) async -> Bool
        /// Nothing about a host's lock is signed while the app isn't in front.
        public var inFront: @MainActor () -> Bool
        /// `host_lock` over the agent channel, when that is open to `host`.
        public var sendLock: @MainActor (_ host: String, RemoteCredentialSigned) -> Void
        /// Agents' requests: `items` and `agents` are the agent channel's, and `changed` is this object's own.
        public var requests: RemoteAgentRequests.Environment
        /// Publishes `remove_host` after its own confirmation: true once the list no longer holds the host,
        /// false when it was paired again.
        public var revoke: @MainActor (_ host: String, _ generation: UInt64) async throws -> Bool
        /// A removal a failure left signed and saved.
        public var pendingRemoval: @MainActor () -> (host: String, generation: UInt64)?
        public var cancelRemoval: @MainActor (_ host: String) throws -> Void
        public var changed: @MainActor () -> Void
        /// A verified, opened hint about one of this phone's own tasks.
        public var taskHinted: @MainActor (RemoteTaskHint) -> Void
        public var after: @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void
        /// The wait between polls.
        public var pause: (TimeInterval) async -> Void
        public var wall: () -> UInt64

        public init(scope: @escaping @MainActor () -> Scope?, log: @escaping @MainActor () throws -> MembershipLog,
            refreshLog: @escaping @MainActor () async throws -> MembershipLog,
            station: @escaping @MainActor (Scope) throws -> RemoteHostLockStation,
            keys: @escaping @MainActor (Scope) throws -> RemotePhoneCustodyKeys,
            store: @escaping @MainActor (Scope) throws -> (read: () throws -> Data?, write: (Data) throws -> Void),
            sendLink: @escaping @MainActor (String, String, UnlockAnswerBody) -> Bool,
            connect: @escaping @MainActor (String, @escaping @MainActor (RemoteAgentChannel.Event) -> Void) async throws -> RemotePhoneUnlockChannel,
            connectQuietly: @escaping @MainActor (String, @escaping @MainActor (RemoteAgentChannel.Event) -> Void) async throws
                -> RemotePhoneUnlockChannel = { _, _ in throw RemoteOwnerAuthenticationError.expired },
            connectForUnlock: @escaping RemoteUnlockChannels.Open = { _, _ in throw RemoteOwnerAuthenticationError.notForeground },
            accountKeys: @escaping @MainActor (Scope) throws -> [String: Data] = { _ in [:] },
            keyBook: @escaping @MainActor (Scope) throws -> (read: () throws -> Data?, write: (Data) throws -> Void) = { _ in
                throw RemoteChannelError.staleLink
            },
            keySigner: @escaping @MainActor (Scope) throws -> RemoteKeySigner = { _ in throw RemoteChannelError.staleLink },
            keyStation: @escaping @MainActor (Scope) throws -> RemoteKeyStation = { _ in throw RemoteChannelError.staleLink },
            reseal: (@MainActor (Scope, MembershipLog, _ kid: String, _ retired: Set<String>, _ deleting: Int) async throws -> Int)? = nil,
            rotateIfDue: @escaping @MainActor () -> Void = {},
            hostName: @escaping @MainActor (String) -> String? = { _ in nil },
            bridge: @escaping @MainActor (MembershipLog) throws -> (handing: String, bridges: [RemoteCustodyBridge])? = { _ in nil },
            bridgeTaken: @escaping @MainActor (MembershipLog) throws -> Void = { _ in },
            authenticate: @escaping @MainActor (String) async -> Bool,
            releaseOldKey: @escaping @MainActor (String, UnlockStaleKey) async -> Bool,
            inFront: @escaping @MainActor () -> Bool = { true },
            sendLock: @escaping @MainActor (String, RemoteCredentialSigned) -> Void = { _, _ in },
            requests: RemoteAgentRequests.Environment = .none,
            revoke: @escaping @MainActor (String, UInt64) async throws -> Bool,
            pendingRemoval: @escaping @MainActor () -> (host: String, generation: UInt64)? = { nil },
            cancelRemoval: @escaping @MainActor (String) throws -> Void = { _ in },
            changed: @escaping @MainActor () -> Void = {},
            taskHinted: @escaping @MainActor (RemoteTaskHint) -> Void = { _ in },
            after: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, work in
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated(work) }
            },
            pause: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
            wall: @escaping () -> UInt64 = { UInt64(max(0, Date().timeIntervalSince1970 * 1000)) }) {
            self.scope = scope; self.log = log; self.refreshLog = refreshLog; self.station = station; self.keys = keys
            self.store = store; self.sendLink = sendLink; self.connect = connect; self.connectQuietly = connectQuietly
            self.connectForUnlock = connectForUnlock
            self.accountKeys = accountKeys; self.keyBook = keyBook; self.keySigner = keySigner; self.keyStation = keyStation
            self.reseal = reseal; self.rotateIfDue = rotateIfDue; self.hostName = hostName
            self.bridge = bridge; self.bridgeTaken = bridgeTaken
            self.authenticate = authenticate; self.releaseOldKey = releaseOldKey; self.inFront = inFront
            self.sendLock = sendLock; self.requests = requests; self.revoke = revoke; self.pendingRemoval = pendingRemoval
            self.cancelRemoval = cancelRemoval; self.changed = changed; self.taskHinted = taskHinted
            self.after = after; self.pause = pause; self.wall = wall
        }
    }

    /// A call of a host's page that did nothing, in the page's words.
    public enum LockRefused: String, LocalizedError {
        case requestEnded = "request_ended"

        public var errorDescription: String? { "This request has ended." }
    }

    public struct Removal: Equatable, Sendable {
        public let host: String
        public let generation: UInt64
        public let reason: String
        /// A signed removal is saved: Cancel Removal drops it.
        public let canCancel: Bool
    }

    public struct Notice: Equatable, Sendable {
        public let id: String
        public let title: String
        public let text: String
    }

    /// One unlock waiting for the owner.
    private final class Entry {
        let prompt: RemoteUnlockCustodian.Prompt
        let decide: @MainActor (RemoteUnlockCustodian.Decision) -> Void
        init(prompt: RemoteUnlockCustodian.Prompt, decide: @escaping @MainActor (RemoteUnlockCustodian.Decision) -> Void) {
            self.prompt = prompt; self.decide = decide
        }
    }

    @MainActor
    private final class Channel {
        let generation = UUID()
        var channel: RemotePhoneUnlockChannel?
        var ready = false
        /// The host lists `host.keys`.
        var keys = false
        var name: String?
        /// Unlocks already fetched on this channel, with their `unlock_get`'s id.
        var asked: [String: String] = [:]
        /// Unlocks answered here whose `unlock_result` hasn't come.
        var answering: Set<String> = []
        /// The host answered an `unlock_get` here: a close after that isn't backed off.
        var answered = false
        /// After an `error` answer: refused `unlock_get`s in a row, and when to ask again.
        var refusals = 0
        var retryAt: UInt64 = 0
        /// `host.creds`, `host.messages` and `host.activity` on this channel.
        var items: RemoteHostItems?
        /// Something the owner asked for uses it, so it isn't closed as idle.
        var uses = 0
        /// Those waiting for it to be ready.
        var waiting: [CheckedContinuation<Void, Error>] = []

        func opened(_ result: Result<Void, Error>) {
            let waiting = waiting
            self.waiting = []
            for waiter in waiting { waiter.resume(with: result) }
        }

        func ended(_ error: Error = RemoteChannelError.notReady) {
            items?.disconnected()
            items = nil
            opened(.failure(error))
        }
    }

    @MainActor
    private final class Session {
        let scope: Scope
        let keys: RemotePhoneCustodyKeys
        let custodian: RemoteCustodian
        let station: RemoteHostLockStation
        let hints: RemoteUnlockHints
        let tasks: RemoteTaskHints
        let messages: RemoteAstationMessages
        let asked: RemoteCredRequestHints
        var flow: RemoteUnlockCustodian!
        var locks: RemoteHostLocks!
        var requests: RemoteAgentRequests!
        /// What each host last reported of its lock.
        var creds: [String: CredState] = [:]
        /// The agents each host last listed on a channel of this object's own.
        var agents: [String: [String: RemoteAgentRequests.Agent]] = [:]
        /// Home links with an unlock on them, by link key.
        var links: [String: String] = [:]
        /// The channels opened for the owner, or for a key need under a live confirmation.
        var channels: [String: Channel] = [:]
        /// Those opened for a waiting unlock with nobody asked. Nothing else uses them.
        var unlocks: RemoteUnlockChannels!
        /// When a host's channel may be tried again after it failed to open.
        var channelRetry: [String: (failures: Int, at: UInt64)] = [:]
        /// Hinted unlocks to fetch with `unlock_get`, by host, until their hint expires.
        var waiting: [String: [String: (hinted: UnlockPlain, expires: UInt64)]] = [:]
        /// Hints for this phone whose sealed part didn't open, by `unlock_id`: failures in a row.
        var unopened: [String: Int] = [:]
        /// The handed-on copies are still to be taken.
        var bridgePending = true

        init(scope: Scope, keys: RemotePhoneCustodyKeys, custodian: RemoteCustodian, station: RemoteHostLockStation) {
            self.scope = scope; self.keys = keys; self.custodian = custodian; self.station = station
            hints = RemoteUnlockHints(device: scope.device, encKeyID: RemotePhoneCustodyKeyProvider.encKeyID, provider: keys)
            tasks = RemoteTaskHints(device: scope.device, encKeyID: RemotePhoneCustodyKeyProvider.encKeyID, provider: keys)
            messages = RemoteAstationMessages(device: scope.device, encKeyID: RemotePhoneCustodyKeyProvider.encKeyID, provider: keys)
            asked = RemoteCredRequestHints(device: scope.device, encKeyID: RemotePhoneCustodyKeyProvider.encKeyID, provider: keys)
        }
    }

    public static let pollInterval: TimeInterval = 5
    public static let maximumPollInterval: TimeInterval = 60
    public static let maximumNotices = 8
    /// What the Flutter model accepts of the removals; the first in line is shown.
    public static let maximumPresented = 64
    private let env: Environment
    private var session: Session?
    /// The scope the listed removals and notices belong to.
    private var offered: Scope?
    private var polling: Task<Void, Never>?
    /// Changes when the app leaves the front, so a poll still in flight opens nothing.
    private var front = UUID()
    private var pollFailures = 0
    private var queue: [Entry] = []
    /// Moves when a host's lock, or an unlock that waits, may read differently: the pages read them again.
    private var lockRevision = 0
    public private(set) var removals: [Removal] = []
    public private(set) var notices: [Notice] = []
    private var bridgeRefusalsShown: Set<String> = []
    /// This phone as a key custodian, over the same channels.
    public private(set) lazy var keys = RemoteKeyController(environment: keyEnvironment())

    public init(environment: Environment) { env = environment }

    public var requests: [RemoteUnlockCustodian.Prompt] { queue.map(\.prompt) }

    // MARK: The home link

    /// An `unlockRequest` with `unlock_id` on `host`'s authenticated home link `link`.
    public func linkRequest(host: String, link: String, _ request: RemoteCustodyLink.Request) {
        guard let session = current() else { return }
        session.links[link] = host
        session.flow.request(unlockID: request.unlockID, statement: request.statement, signature: request.signature,
            ask: request.ask, via: .link(link))
    }

    public func linkLost(host: String, link: String) {
        guard let session, session.links.removeValue(forKey: link) != nil else { return }
        session.flow.pathLost(.link(link))
    }

    // MARK: Hints

    /// A signed `unlock_requested` hint from the Station's list.
    public func receiveHint(_ json: String) {
        guard let session = current(), let log = try? env.log() else { return }
        let event: RemoteUnlockHints.Event?
        do { event = try session.hints.receive(json, log: log, now: env.wall()) }
        catch let failed as RemoteUnlockHints.OpenFailed {
            // Opened again on the hint's next copy; a lasting failure is shown once.
            let failures = (session.unopened[failed.unlock.unlockId] ?? 0) + 1
            if session.unopened.count >= 128 { session.unopened.removeAll() }
            session.unopened[failed.unlock.unlockId] = failures
            if failures == RemoteUnlockCustodian.failuresBeforeNotice {
                notify(.checkFailing(host: failed.unlock.hostId, reason: failed.underlying.localizedDescription))
            }
            return
        } catch { return }
        switch event {
        case .open(let unlock, let hinted, let expires)?:
            session.unopened[unlock.unlockId] = nil
            session.waiting[unlock.hostId, default: [:]][unlock.unlockId] = (hinted, expires)
            fetch(host: unlock.hostId, session: session)
        case .resolved(let unlock)?:
            session.unopened[unlock.unlockId] = nil
            session.waiting[unlock.hostId]?[unlock.unlockId] = nil
            session.flow.resolved(unlockID: unlock.unlockId)
            fetch(host: unlock.hostId, session: session)
        case nil:
            break
        }
    }

    /// Polls the Station's hint list while the app is in front (designs/custody-station.md), backing off
    /// while it fails.
    public func startPolling() {
        guard polling == nil else { return }
        pollFailures = 0
        let pause = env.pause
        polling = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.poll() else { return }
                await pause(delay)
            }
        }
    }

    /// The app left the front: polling stops and the phone's channels close. Prompts stay until their unlock ends.
    public func stopPolling() {
        polling?.cancel()
        polling = nil
        front = UUID()
        guard let session else { return }
        // Removed first: a channel this phone closes isn't a host that failed to answer.
        let channels = session.channels
        session.channels.removeAll()
        for (host, entry) in channels {
            entry.channel?.close()
            entry.ended()
            keys.channelClosed(host: host)
        }
        session.unlocks.closeAll()
        // The prompts of unlocks read over a channel close too, and those are read again.
        for host in Set(channels.keys).union(session.waiting.keys) { session.flow.pathLost(.channel(host)) }
    }

    /// One poll; returns the delay before the next. Failures double it up to a minute.
    @discardableResult
    public func poll() async -> TimeInterval {
        guard let session = current() else { return Self.pollInterval }
        takeBridge(session)
        guard let log = try? env.log() else { return Self.pollInterval }
        let front = self.front
        await readTaskHints(session, log: log, front: front)
        await readMessageHints(session, log: log, front: front)
        guard self.session === session, self.front == front,
              custodyStanding(log: log, deviceId: session.scope.device) == .custodian else { return Self.pollInterval }
        do {
            let hints = try await session.station.unlockHints(genesis: session.scope.genesis, device: session.scope.device)
            pollFailures = 0
            guard self.session === session, self.front == front else { return Self.pollInterval }
            for hint in hints { receiveHint(hint) }
            for host in Set(session.waiting.keys).union(session.unlocks.hosts) { fetch(host: host, session: session) }
            await readRequestHints(session, log: log, front: front)
            await readKeyHints(session, front: front)
            return Self.pollInterval
        } catch {
            pollFailures += 1
            return Self.pollDelay(failures: pollFailures)
        }
    }

    /// A sender's task hints ride the same poll; a failure here leaves the unlock poll as it is.
    private func readTaskHints(_ session: Session, log: MembershipLog, front: UUID) async {
        guard let member = log.member(deviceId: session.scope.device), member.status == .active,
              member.roles.contains("control"),
              let hints = try? await session.station.taskHints(genesis: session.scope.genesis, device: session.scope.device),
              self.session === session, self.front == front else { return }
        for json in hints {
            if let hint = try? session.tasks.receive(json, log: log, now: env.wall()) { env.taskHinted(hint) }
        }
    }

    /// A manager's message hints ride the same poll; a failure here leaves the unlock poll as it is.
    private func readMessageHints(_ session: Session, log: MembershipLog, front: UUID) async {
        guard let member = log.member(deviceId: session.scope.device), member.status == .active,
              member.roles.contains("manage"),
              let hints = try? await session.station.messageHints(genesis: session.scope.genesis, device: session.scope.device),
              self.session === session, self.front == front else { return }
        for json in hints {
            if let hint = try? session.messages.receive(json, log: log, now: env.wall()) { session.requests.hinted(hint) }
        }
    }

    /// The hints of agents' requests ride the same poll; a failure here leaves the unlock poll as it is.
    private func readRequestHints(_ session: Session, log: MembershipLog, front: UUID) async {
        guard let hints = try? await session.station.credRequestHints(genesis: session.scope.genesis, device: session.scope.device),
              self.session === session, self.front == front else { return }
        for json in hints {
            if let hint = try? session.asked.receive(json, log: log, now: env.wall()) { session.requests.hinted(hint) }
        }
    }

    /// Key hints ride the same poll and are answered at once, with no notification; a failure here leaves the
    /// unlock poll as it is. A host still in need with no channel is reached again; idle channels close.
    private func readKeyHints(_ session: Session, front: UUID) async {
        let hints = (try? await session.station.keyHints(genesis: session.scope.genesis, device: session.scope.device)) ?? []
        guard self.session === session, self.front == front else { return }
        for entry in session.channels.values { entry.items?.tick() }
        keys.poll(hints: hints)
        for host in keys.needed where session.channels[host] == nil { reach(host, session: session) }
        for host in Array(session.channels.keys) { closeIdleChannel(host, session: session) }
        env.rotateIfDue()
    }

    static func pollDelay(failures: Int) -> TimeInterval {
        min(pollInterval * pow(2, Double(min(failures, 8))), maximumPollInterval)
    }

    /// The account, list or device changed, or the phone signed out: every prompt closes unanswered.
    public func reset() { end(keepOffers: false) }

    /// Ends the session: its prompts close unanswered. A rebuild in the same scope keeps the removals and notices.
    private func end(keepOffers: Bool) {
        let ended = session
        session = nil
        if !keepOffers { keys.reset() }
        ended?.flow.closeAll()
        ended?.unlocks.closeAll()
        for entry in ended.map({ Array($0.channels.values) }) ?? [] {
            entry.channel?.close()
            entry.ended()
        }
        let dropped = !keepOffers && (!removals.isEmpty || !notices.isEmpty)
        if !keepOffers { offered = nil }
        guard ended != nil || dropped else { return }
        if !keepOffers {
            removals.removeAll()
            notices.removeAll()
        }
        env.changed()
    }

    private func present(_ prompt: RemoteUnlockCustodian.Prompt,
        decide: @escaping @MainActor (RemoteUnlockCustodian.Decision) -> Void) -> (() -> Void) {
        let entry = Entry(prompt: prompt, decide: decide)
        queue.append(entry)
        lockChanged()
        return { [weak self, weak entry] in
            guard let self, let entry else { return }
            self.remove(entry)
        }
    }

    private func remove(_ entry: Entry) {
        guard let index = queue.firstIndex(where: { $0 === entry }) else { return }
        queue.remove(at: index)
        lockChanged()
    }

    private func prompt(_ host: String) -> RemoteUnlockCustodian.Prompt? { queue.first { $0.prompt.hostID == host }?.prompt }

    private func lockChanged() {
        lockRevision += 1
        env.changed()
    }

    // MARK: A host's lock, on its page

    private func lockSession() throws -> Session {
        guard let session = current() else { throw RemoteChannelError.staleLink }
        return session
    }

    /// What the page shows, as Dart's `HostLock.fromJson` reads it. A Station that can't be read still leaves the host's
    /// own report and the unlock that waits.
    public func hostLock(_ host: String) async throws -> [String: Any] {
        let session = try lockSession()
        let read = try? await session.locks.read(host)
        guard self.session === session else { throw RemoteChannelError.staleLink }
        var page: [String: Any] = [:]
        func agent(_ id: String) -> [String: Any] {
            let agent = agents(host, session: session)?[id]
            var row: [String: Any] = ["id": id, "name": agent?.name ?? "An agent"]
            row["group"] = agent?.group
            return row
        }
        if let cred = session.creds[host] {
            var state: [String: Any] = ["state": Self.name(cred.state), "since": cred.since, "cause": Self.name(cred.cause),
                "sessions": cred.sessions.map(agent)]
            state["by"] = cred.by
            page["state"] = state
        }
        if session.locks.isCopied(host) { page["copied"] = true }
        if let held = read ?? session.locks.statement(host), held.counter > 0 { page["automatic"] = held.auto }
        if let prompt = prompt(host) {
            var request: [String: Any] = ["id": prompt.unlockID]
            switch prompt.ask.by {
            case .auto:
                request["by"] = "auto"
                request["change"] = (prompt.change ?? .unchecked).rawValue
            case .person: request["by"] = "person"
            case .session(let id):
                request["by"] = "session"
                request["session"] = agent(id)
            }
            page["request"] = request
        }
        return page
    }

    /// Atem's own words for a host's lock.
    private static func name(_ state: LockState) -> String {
        switch state {
        case .locked: return "locked"
        case .unlocked: return "unlocked"
        case .session: return "session"
        }
    }

    private static func name(_ cause: CredCause) -> String {
        switch cause {
        case .start: return "start"
        case .command: return "command"
        case .manager: return "manager"
        case .sessionEnd: return "session_end"
        case .removed: return "removed"
        case .grant: return "grant"
        }
    }

    private func agents(_ host: String, session: Session) -> [String: RemoteAgentRequests.Agent]? {
        env.requests.agents(host) ?? session.agents[host]
    }

    /// An offline host locks when it is back.
    public func lockHost(_ host: String) async throws { try await lockSession().locks.lock(host) }

    /// `confirm` is the owner's fresh confirmation, asked only when the core needs it: to switch it on, or off once the
    /// lock's last signer is gone.
    public func setAutomaticUnlock(_ host: String, _ on: Bool, confirm: @MainActor () async -> Bool) async throws {
        try await lockSession().locks.setAutomatic(host, on) {
            guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
        }
    }

    /// Approves the host's request for `id`'s session, or unlocks the whole host: the request open for that, else one
    /// this phone asks the host for. `reason` is the page's. A copy older than W then asks for Release Old Key.
    public func unlockHost(_ host: String, session id: String? = nil, reason: String) async throws {
        let session = try lockSession()
        let confirm: @MainActor (RemoteUnlockCustodian.Prompt) async throws -> [UnlockConfirmation] = { prompt in
            guard await self.env.authenticate(reason) else { throw RemoteRecoveryError.confirmationRequired }
            if let stale = prompt.staleKey, !(await self.env.releaseOldKey(self.label(host), stale)) {
                throw RemoteRecoveryError.confirmationRequired
            }
            return prompt.confirmations
        }
        let entry = queue.first { entry in
            guard entry.prompt.hostID == host else { return false }
            if case .session(let asking) = entry.prompt.ask.by { return asking == id }
            return id == nil
        }
        guard let entry else {
            guard id == nil else { throw LockRefused.requestEnded }
            return try await using(host, session: session) { channel, _ in
                try await session.flow.unlock(host, begin: { try channel.perform(.unlockBegin) }, confirm: confirm)
            }
        }
        do {
            try await answering(entry.prompt, session: session) {
                try await session.flow.approve(entry.prompt.unlockID) { try await confirm(entry.prompt) }
            }
        } catch {
            guard queue.contains(where: { $0 === entry }) else { throw LockRefused.requestEnded }
            throw error
        }
    }

    public func denyHostUnlock(_ host: String, _ unlockID: String) async throws {
        let session = try lockSession()
        guard let entry = queue.first(where: { $0.prompt.hostID == host && $0.prompt.unlockID == unlockID }) else {
            throw LockRefused.requestEnded
        }
        try await answering(entry.prompt, session: session) {
            guard session.flow.isPrompting(unlockID) else { throw LockRefused.requestEnded }
            remove(entry)
            entry.decide(.deny)
        }
    }

    /// The channel that read the unlock with nobody asked is closed by now: the owner's answer goes over another.
    private func answering(_ prompt: RemoteUnlockCustodian.Prompt, session: Session, _ answer: @MainActor () async throws -> Void) async throws {
        guard session.flow.answersOverChannel(prompt.unlockID) else { return try await answer() }
        try await using(prompt.hostID, session: session) { _, _ in try await answer() }
    }

    /// `host`'s welcome or `cred_changed` on this phone's agent channel.
    public func credReported(_ cred: CredState?, host: String) {
        if let session = current() { credReported(cred, host: host, session: session) }
    }

    private func credReported(_ cred: CredState?, host: String, session: Session) {
        if session.creds[host] != cred {
            session.creds[host] = cred
            lockChanged()
        }
        if let cred { session.locks.reported(cred, host: host) }
    }

    /// The defaults that hosts set for themselves, for the Connections page's Flutter bridge.
    public var hostDefaults: [[String: Any]] {
        (current()?.creds ?? [:]).flatMap { host, cred in
            cred.pageDefaults.map { row in
                var out: [String: Any] = ["host": host, "ref": row.reference]
                out["group"] = row.group
                return out
            }
        }
    }

    /// Which saved agent tools each host read last, by the row's version, and the programs of theirs it lacks, for the
    /// Agent Tools page's Flutter bridge. A host that said neither isn't there.
    public var hostTools: [String: Any] {
        (current()?.creds ?? [:]).compactMapValues { cred in
            cred.tools.map { ["version": Int(clamping: $0.version), "missing": $0.missing] as [String: Any] }
        }
    }

    // MARK: Agents' requests

    /// This phone's agent channel to `host` is ready.
    public func channelReady(_ host: String) { current()?.requests.channelReady(host) }
    /// `host`'s list of agents changed on the agent channel.
    public func agentsChanged(_ host: String) { current()?.requests.agentsChanged(host) }
    /// An entry of `host`'s activity list on the agent channel.
    public func activity(_ entry: ActivityEntry, host: String) { current()?.requests.take(entry, host: host) }

    /// The open requests, as Dart's `AgentRequest.fromJson` reads them.
    public var agentRequests: [[String: Any]] {
        guard let session = current() else { return [] }
        return session.requests.open.map { request in
            var row: [String: Any] = ["id": request.id, "kind": request.kind.rawValue, "why": request.why, "host": request.host]
            row["ref"] = request.reference
            row["session"] = request.session
            row["agent"] = request.session.flatMap { agents(request.host, session: session)?[$0]?.name }
            row["group"] = request.group
            row["repo"] = request.repo
            row["expiresAt"] = request.expiresAt
            return row
        }
    }

    /// The owner's answer, by Dart's names: "recorded", or "ended" when the request had ended.
    public func answerAgentRequest(_ id: String, _ answer: String) async throws -> String {
        guard let answer = Self.answers[answer] else { throw RemoteChannelError.invalidInput }
        let session = try lockSession()
        guard let request = session.requests.open.first(where: { $0.id == id }) else { return "ended" }
        let outcome = try await withItems(request.host, session: session) { try await session.requests.answer(id, answer, over: $0) }
        return outcome == .recorded ? "recorded" : "ended"
    }

    private static let answers: [String: CredAnswer] = ["session": .session, "repo": .repo, "group": .group, "host": .host,
        "global": .global, "denied": .denied]

    public func replyToAgentRequest(_ id: String, _ text: String) async throws {
        let session = try lockSession()
        guard let request = session.requests.open.first(where: { $0.id == id }) else { throw LockRefused.requestEnded }
        try await withItems(request.host, session: session) { try await session.requests.reply(id, text, over: $0) }
    }

    /// What agents have for one session, as Dart's `SessionAccess.fromJson` reads it.
    public func sessionAccesses() async throws -> [[String: Any]] {
        let session = try lockSession()
        return try await env.requests.store().sessions().map { access in
            var row: [String: Any] = ["id": access.id, "name": access.reference, "host": access.host]
            row["agent"] = agents(access.host, session: session)?[access.session]?.name
            return row
        }
    }

    public func removeSessionAccess(_ id: String) async throws {
        let store = try await env.requests.store()
        try await store.end(store.sessions().filter { $0.id == id })
    }

    /// Why an answer, a reply or a removal didn't go, for the Flutter bridge: the page shows the message.
    public static func requestFailure(_ error: Error, replying: Bool = false) -> (code: String, message: String) {
        switch error {
        case let refused as LockRefused: return (refused.rawValue, refused.localizedDescription)
        case is RemoteAgentRequests.Failure: return ("request_unavailable", error.localizedDescription)
        case is RemoteHostReadError, is RemoteChannelError, is RemoteOwnerAuthenticationError:
            return ("request_unavailable", replying ? "The reply wasn’t sent. Try again." : "The answer wasn’t sent. Try again.")
        default: return RemotePhoneConnectionPage.failure(error)
        }
    }

    // MARK: A group's Activity

    /// A page of what `host` lists for the group.
    public func groupActivity(host: String, group: String, after: UInt64) async throws -> ActivityPage {
        try await withItems(host, session: lockSession()) { try await $0.list(group: group, after: after) }
    }

    /// The owner's decision on an item, by the request's name.
    public func sendWorkRequest(_ request: String, id: String, host: String) async throws {
        _ = try await withItems(host, session: lockSession()) { try await $0.decide(request, id: id) }
    }

    /// Why a page or a decision didn't come through, for the Flutter bridge. After `owner_declined` the page asks for
    /// no further host.
    public static func activityFailure(_ error: Error) -> (code: String, message: String) {
        if case RemoteOwnerAuthenticationError.denied = error { return ("owner_declined", "This phone didn’t connect to the host.") }
        return RemoteHostItems.failure(error as? RemoteHostReadError ?? .unavailable)
    }

    /// The agent channel's items, else those of a channel of this phone's own.
    private func withItems<T>(_ host: String, session: Session, _ work: @MainActor (RemoteHostItems) async throws -> T) async throws -> T {
        if let items = env.requests.items(host) { return try await work(items) }
        return try await using(host, session: session) { _, items in try await work(items) }
    }

    /// The hosts of `genesis`'s list the Station sees a second copy of, while this phone is one of its custodians.
    public func secondCopies(_ hosts: Set<String>, genesis: String) async {
        guard let session = current(), session.scope.genesis == genesis, let log = try? env.log(),
              custodyStanding(log: log, deviceId: session.scope.device) == .custodian else { return }
        for host in await session.locks.secondCopies(hosts) where self.session === session {
            // It doesn't say the host is locked: only the host's own report does.
            post(title: label(host), text: "Another computer says it is this host.")
        }
    }

    /// The owner has just approved `host`'s pairing with this list.
    func paired(_ host: String, account: String, genesis: String) {
        guard let session = current(), session.scope.account == account, session.scope.genesis == genesis else { return }
        session.creds[host] = nil
        lockChanged()
        Task { await session.locks.paired(host) }
    }

    // MARK: Removals

    /// `remove_host` asks its own confirmation. A removal that doesn't finish leaves the host on the list, where other
    /// custodians still release its key: the owner retries it, or cancels the draft it saved.
    private func removeHost(_ host: String, generation: UInt64) {
        let scope = env.scope()
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let removed = try await self.env.revoke(host, generation)
                guard self.env.scope() == scope else { return }
                self.removals.removeAll { $0.host == host }
                if !removed {
                    self.post(title: "\(self.label(host)) Stays", text: "It was paired again since.")
                }
                self.env.changed()
            } catch {
                guard self.env.scope() == scope else { return }
                self.offerRemoval(host, generation: generation, reason: Self.removalReason(error))
            }
        }
    }

    private func offerRemoval(_ host: String, generation: UInt64, reason: String) {
        let saved = env.pendingRemoval()
        var reason = reason
        if let saved, saved.host != host || saved.generation != generation {
            // One signed removal is saved at a time: that one is finished or cancelled first.
            if !removals.contains(where: { $0.host == saved.host }) {
                removals.append(Removal(host: saved.host, generation: saved.generation, reason: "Removing it didn't finish.",
                    canCancel: true))
            }
            reason = "Removing \(label(saved.host)) is still waiting: retry or cancel that first."
        }
        removals.removeAll { $0.host == host }
        removals.append(Removal(host: host, generation: generation, reason: reason,
            canCancel: saved?.host == host && saved?.generation == generation))
        env.changed()
    }

    public func retryRemoval(_ host: String) {
        guard let removal = removals.first(where: { $0.host == host }) else { return }
        removals.removeAll { $0.host == host }
        env.changed()
        removeHost(host, generation: removal.generation)
    }

    public func cancelRemoval(_ host: String) {
        guard let removal = removals.first(where: { $0.host == host }), removal.canCancel else { return }
        do {
            try env.cancelRemoval(host)
            removals.removeAll { $0.host == host }
        } catch {
            post(title: "Couldn't Cancel the Removal", text: error.localizedDescription)
        }
        env.changed()
    }

    /// Later: the saved removal is offered again when custody next starts.
    public func dismissRemoval(_ host: String) {
        removals.removeAll { $0.host == host }
        env.changed()
    }

    static func removalReason(_ error: Error) -> String {
        switch error as? RemoteRecoveryError {
        case .confirmationRequired?: return "The removal wasn't confirmed."
        case .busy?: return "Another account change is in progress."
        case .requiresReview?: return "Another account change is waiting, or the account's list needs review."
        default: return error.localizedDescription
        }
    }

    // MARK: The bridge

    /// After `activateManager`: the handoff it saved may carry copies handed on to this phone.
    public func receiveBridge() {
        guard let session = current() else { return }
        session.bridgePending = true
        takeBridge(session)
    }

    /// Takes a promoted manager's handed-on copies once per handoff; until that works, each poll tries again.
    private func takeBridge(_ session: Session) {
        guard session.bridgePending else { return }
        do {
            let log = try env.log()
            if let bridge = try env.bridge(log) {
                let receipt = try session.custodian.receive(bridge.bridges, from: bridge.handing, log: log)
                for alarm in receipt.alarms { notify(.releaseAlarm(alarm)) }
                // A list behind the copy is taken again once the list catches up.
                guard !receipt.refused.contains(where: { $0.code == "list_behind" }) else { return }
                for refusal in receipt.refused where !Self.overtaken.contains(refusal.code)
                    && bridgeRefusalsShown.insert(refusal.host + " " + refusal.code).inserted {
                    post(title: "\(label(refusal.host))'s Handed-On Key Copy Was Refused",
                        text: "The copy of this host's storage key another manager handed to this phone didn't check ("
                            + refusal.code + "). This phone answers its unlocks once it has a copy of its own.")
                }
                // Taken again only if this fails, when the copies already taken read as overtaken.
                try? env.bridgeTaken(log)
            }
            session.bridgePending = false
        } catch {}
    }

    /// This phone's copies for the manager handoffs it seals at `log`'s head, read now (see `RemoteCustodian.handover`),
    /// or nil when custody isn't running for that list here or this phone isn't one of its custodians.
    public func handover(log: MembershipLog) async throws -> RemoteCustodyHandover? {
        guard let session = current(), session.scope.genesis == log.genesisHash(),
              custodyStanding(log: log, deviceId: session.scope.device) == .custodian else { return nil }
        let scope = session.scope
        return try await session.custodian.handover(log: log, fetch: { host in
            try await RemoteCustodyRead.copy(station: session.station, genesis: scope.genesis, host: host,
                device: scope.device, sign: session.keys.signRead)
        }, notify: notify)
    }

    /// Refusals of a copy that is no longer current (a newer copy, or the host or this phone's standing changed):
    /// nothing to show.
    static let overtaken: Set<String> = ["stale", "host_not_current", "host_trust_gen_not_current", "not_a_custodian"]

    // MARK: Notices

    public func dismissNotice(_ id: String) {
        notices.removeAll { $0.id == id }
        env.changed()
    }

    private func post(title: String, text: String) {
        guard !notices.contains(where: { $0.title == title }) else { return }
        notices.append(Notice(id: UUID().uuidString, title: title, text: text))
        if notices.count > Self.maximumNotices { notices.removeFirst(notices.count - Self.maximumNotices) }
        env.changed()
    }

    private func notify(_ notice: RemoteUnlockCustodian.Notice) {
        switch notice {
        case .releaseAlarm(let alarm):
            post(title: "Reset \(label(alarm.host))", text: alarm.text)
        case .hostCopyUnreadable(let host, _):
            post(title: "\(label(host))'s Key Copy Doesn't Open",
                text: "The copy of this host's storage key kept for this phone doesn't open. Reset the host and rotate its key.")
        case .grantRefused(let host):
            post(title: "\(label(host)) Refused the Unlock",
                text: "The host couldn't open its storage with the key this phone released. Its key may have changed; try the unlock again.")
        case .checkFailing(let host, let reason):
            post(title: "Can't Check \(label(host))'s Unlock", text: reason + " Astation keeps trying until the request expires.")
        case .failed(let host, let reason):
            post(title: "\(label(host))'s Unlock Didn't Complete", text: reason)
        }
    }

    private func label(_ host: String) -> String {
        guard !host.isEmpty else { return "A Host" }
        return HostDisplayName.label(name: hostName(host), atemID: host)
    }

    private func hostName(_ host: String) -> String? {
        HostDisplayName.read(session?.channels[host]?.name) ?? HostDisplayName.read(env.hostName(host))
    }

    // MARK: Channels

    private func fetch(host: String, session: Session) {
        let now = env.wall()
        session.waiting[host] = session.waiting[host]?.filter { $0.value.expires > now }
        if session.waiting[host]?.isEmpty == true { session.waiting[host] = nil }
        session.unlocks.update(host)
        guard let waiting = session.waiting[host] else { return closeIdleChannel(host, session: session) }
        guard let entry = session.channels[host], entry.ready, let channel = entry.channel, entry.retryAt <= now else { return }
        for (unlockID, value) in waiting where session.flow.needsChannel(unlockID) && entry.asked[unlockID] == nil {
            entry.asked[unlockID] = channel.sendUnlock(.unlockGet(unlockID: unlockID, hinted: value.hinted))
        }
    }

    /// Runs what the owner asked for over a ready channel to `host`, opening one when there is none.
    private func using<T>(_ host: String, session: Session,
        _ work: @MainActor (RemotePhoneUnlockChannel, RemoteHostItems) async throws -> T) async throws -> T {
        if let entry = session.channels[host], !entry.ready || entry.channel == nil {
            // One is being opened for a key need, with nobody asked. If that can't be, the owner is asked here.
            try? await opened(entry)
        }
        guard self.session === session else { throw RemoteChannelError.staleLink }
        if session.channels[host] == nil { open(host: host, session: session) }
        guard let entry = session.channels[host] else { throw RemoteChannelError.notReady }
        entry.uses += 1
        defer {
            entry.uses -= 1
            if session.channels[host] === entry { closeIdleChannel(host, session: session) }
        }
        try await opened(entry)
        guard let channel = entry.channel, let items = entry.items else { throw RemoteChannelError.notReady }
        return try await work(channel, items)
    }

    private func opened(_ entry: Channel) async throws {
        guard !entry.ready || entry.channel == nil else { return }
        try await withCheckedThrowingContinuation { entry.waiting.append($0) }
    }

    /// Without a routine confirmation that still counts this asks the owner.
    private func open(host: String, session: Session) {
        let entry = Channel()
        session.channels[host] = entry
        Task { @MainActor [weak self, weak session] in
            guard let self, let session else { return }
            do {
                let channel = try await self.env.connect(host) { [weak self, weak session] event in
                    guard let self, let session else { return }
                    self.channelEvent(host: host, generation: entry.generation, event: event, session: session)
                }
                guard self.session === session, session.channels[host] === entry else {
                    entry.ended()
                    return channel.close()
                }
                entry.channel = channel
                if entry.ready { self.channelReady(host: host, session: session) }
            } catch {
                entry.ended(error)
                guard session.channels[host] === entry else { return }
                session.channels[host] = nil
                if !(error is RemoteOwnerAuthenticationError) { self.backOff(host, session: session) }
            }
        }
    }

    private func channelEvent(host: String, generation: UUID, event: RemoteAgentChannel.Event, session: Session) {
        guard self.session === session, let entry = session.channels[host], entry.generation == generation else { return }
        switch event {
        case .ready(let info):
            entry.name = info.displayName
            credReported(info.cred, host: host, session: session)
            entry.keys = keysAllowed(features: info.features)
            guard unlockAllowed(features: info.features) || entry.keys else {
                entry.channel?.close()
                entry.ended()
                session.channels[host] = nil
                session.waiting[host] = nil
                return
            }
            if info.features.contains("host.creds") {
                let items = RemoteHostItems(host: RemoteWorkHost(account: info.accountId, device: info.atemDeviceId,
                    trust: info.hostTrustGen)) { [weak entry] operation in
                    guard let channel = entry?.channel else { throw RemoteChannelError.notReady }
                    return try channel.perform(operation)
                }
                items.onChanged = { [weak self, weak session] in
                    guard let self, let session, self.session === session else { return }
                    session.requests.take($0, host: host)
                }
                entry.items = items
            }
            entry.ready = true
            if entry.channel != nil { channelReady(host: host, session: session) }
        case .update(let update) where (try? RemoteKeyCustodian.Reply.read(update)) != nil:
            guard let reply = try? RemoteKeyCustodian.Reply.read(update) else { return }
            keys.channelReply(host: host, reply)
            closeIdleChannel(host, session: session)
        case .update(.family("session", let op?, let json)) where op == "unlock_pending":
            guard let pending = try? unlockPendingRead(messageJson: json) else { return }
            let isHinted = (session.waiting[host]?[pending.unlockId]?.hinted).map {
                (try? unlockPendingMatches(pending: pending, hinted: $0)) == true
            } ?? false
            guard isHinted || session.flow.isBeginning(pending.re) else { return }
            entry.answered = true
            entry.refusals = 0
            session.channelRetry[host] = nil
            session.flow.pending(pending, host: host)
        case .update(.credChanged(let cred)):
            credReported(cred, host: host, session: session)
        case .update(.registry):
            session.agents[host] = entry.channel.map { RemoteAgentRequests.Agent.all($0.sessions) }
            session.requests.agentsChanged(host)
        case .update(let update) where entry.items?.receive(update) == true:
            closeIdleChannel(host, session: session)
        case .update(.error(let code, let re?, _, _)) where session.flow.refused(re, code: code): break
        case .update(.error(let code, let re?, _, _)) where keys.channelRefused(host: host, re: re, code: code):
            closeIdleChannel(host, session: session)
        case .update(.error(_, let re?, _, _)):
            // A refused `unlock_get` (`busy`, say) is asked again after a backoff.
            guard let unlockID = entry.asked.first(where: { $0.value == re })?.key else { return }
            entry.asked[unlockID] = nil
            entry.refusals += 1
            entry.retryAt = env.wall() + UInt64(Self.pollDelay(failures: entry.refusals) * 1000)
        case .update(.family("session", let op?, let json)) where op == "unlock_result":
            guard let result = try? unlockResultRead(messageJson: json) else { return }
            entry.answered = true
            entry.answering.remove(result.unlockId)
            unlockResult(result, host: host, session: session)
            closeIdleChannel(host, session: session)
        case .closed(let error):
            entry.ended(error ?? RemoteChannelError.notReady)
            session.channels[host] = nil
            if !session.unlocks.isReady(host) { session.flow.pathLost(.channel(host)) }
            keys.channelClosed(host: host)
            // Closed (or refused by the Station) before the host answered: the next try waits its turn.
            if !entry.answered, session.waiting[host]?.isEmpty == false { backOff(host, session: session) }
        default:
            break
        }
    }

    /// A ready channel fetches every hinted unlock again; a resend after the answer gets the same answer.
    private func channelReady(host: String, session: Session) {
        guard let entry = session.channels[host], let channel = entry.channel else { return }
        if entry.keys { keys.channelReady(host: host) }
        let now = env.wall()
        for (unlockID, value) in session.waiting[host] ?? [:] where value.expires > now {
            entry.asked[unlockID] = channel.sendUnlock(.unlockGet(unlockID: unlockID, hinted: value.hinted))
        }
        if entry.items != nil {
            // The agents' names come with the list.
            _ = try? channel.perform(.list)
            session.requests.channelReady(host)
        }
        entry.opened(.success(()))
    }

    private func backOff(_ host: String, session: Session) {
        let failures = (session.channelRetry[host]?.failures ?? 0) + 1
        session.channelRetry[host] = (failures, env.wall() + UInt64(Self.pollDelay(failures: failures) * 1000))
    }

    private func closeIdleChannel(_ host: String, session: Session) {
        guard let entry = session.channels[host], entry.channel != nil, entry.uses == 0, entry.answering.isEmpty,
              entry.items?.isWaiting != true,
              session.waiting[host]?.isEmpty != false,
              !keys.busy(host), !keys.needed.contains(host) else { return }
        session.channels[host] = nil
        entry.channel?.close()
        entry.ended()
    }

    private func sendChannel(_ host: String, _ operation: RemoteAgentOperation, session: Session) -> Bool {
        session.channels[host]?.channel?.sendUnlock(operation) != nil
    }

    /// A key need with no channel: one is opened only if that asks the owner nothing.
    private func reach(_ host: String, session: Session) {
        guard session.channels[host] == nil, (try? env.log())?.host(hostId: host) != nil else { return }
        if let retry = session.channelRetry[host], retry.at > env.wall() { return }
        let entry = Channel()
        session.channels[host] = entry
        Task { @MainActor [weak self, weak session] in
            guard let self, let session else { return }
            do {
                let channel = try await self.env.connectQuietly(host) { [weak self, weak session] event in
                    guard let self, let session else { return }
                    self.channelEvent(host: host, generation: entry.generation, event: event, session: session)
                }
                guard self.session === session, session.channels[host] === entry else {
                    entry.ended()
                    return channel.close()
                }
                entry.channel = channel
                if entry.ready { self.channelReady(host: host, session: session) }
            } catch {
                entry.ended(error)
                guard session.channels[host] === entry else { return }
                session.channels[host] = nil
                // Without a live confirmation the host waits for a channel the owner opens; tried again later.
                self.backOff(host, session: session)
            }
        }
    }

    func keyEnvironment() -> RemoteKeyController.Environment {
        RemoteKeyController.Environment(
            scope: { [weak self] in self?.env.scope() },
            log: { [weak self] in
                guard let self else { throw RemoteChannelError.staleLink }
                return try self.env.log()
            },
            keys: { [weak self] scope in
                guard let self else { throw RemoteChannelError.staleLink }
                return try self.env.accountKeys(scope)
            },
            readBook: { [weak self] scope in
                guard let self, let bytes = try self.env.keyBook(scope).read() else { return nil }
                return try PropertyListDecoder().decode(RemoteKeyBook.self, from: bytes)
            },
            writeBook: { [weak self] scope, book in
                guard let self else { throw RemoteChannelError.staleLink }
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                try self.env.keyBook(scope).write(encoder.encode(book))
            },
            signer: { [weak self] scope in
                guard let self else { throw RemoteChannelError.staleLink }
                return try self.env.keySigner(scope)
            },
            station: { [weak self] scope in
                guard let self else { throw RemoteChannelError.staleLink }
                return try self.env.keyStation(scope)
            },
            hintKeys: { [weak self] scope in
                guard let self else { throw RemoteChannelError.staleLink }
                return try self.env.keys(scope)
            },
            encKeyID: RemotePhoneCustodyKeyProvider.encKeyID,
            send: { [weak self] host, operation in
                guard let entry = self?.session?.channels[host], entry.ready, entry.keys else { return nil }
                return entry.channel?.sendKeys(operation)
            },
            ready: { [weak self] in
                (self?.session?.channels ?? [:]).filter { $0.value.ready && $0.value.keys && $0.value.channel != nil }.map(\.key)
            },
            reach: { [weak self] host in
                guard let self, let session = self.session else { return }
                self.reach(host, session: session)
            },
            changed: { [weak self] in self?.env.changed() }, reseal: env.reseal,
            wall: env.wall)
    }

    // MARK: Session

    private func current() -> Session? {
        guard let scope = env.scope() else { reset(); return nil }
        if let session, session.scope == scope, !session.custodian.storageUncertain { return session }
        // A custodian whose write failed is read again from its store; its prompts close, and hosts resend.
        end(keepOffers: offered == scope)
        do {
            let keys = try env.keys(scope)
            let store = try env.store(scope)
            let custodian = try RemoteCustodian(account: scope.account, genesis: scope.genesis, device: scope.device,
                encKeyID: RemotePhoneCustodyKeyProvider.encKeyID, provider: keys, checkpoint: store.read(),
                persist: store.write, wall: env.wall)
            let made = Session(scope: scope, keys: keys, custodian: custodian, station: try env.station(scope))
            made.locks = RemoteHostLocks(custodian: custodian, environment: locksEnvironment(made))
            made.flow = RemoteUnlockCustodian(custodian: custodian, environment: flowEnvironment(made))
            made.unlocks = RemoteUnlockChannels(environment: unlocksEnvironment(made))
            made.requests = RemoteAgentRequests(device: scope.device, environment: requestsEnvironment(made))
            session = made
            if offered != scope {
                offered = scope
                lockChanged()
            }
            takeBridge(made)
            for host in (try? env.log()).map(RemoteCredentialHostCheck.hosts) ?? [] { made.requests.channelReady(host) }
            if let pending = env.pendingRemoval(), !removals.contains(where: { $0.host == pending.host }) {
                offerRemoval(pending.host, generation: pending.generation, reason: "Removing it didn't finish.")
            }
            return made
        } catch {
            return nil
        }
    }

    private func flowEnvironment(_ session: Session) -> RemoteUnlockCustodian.Environment {
        let env = self.env
        let scope = session.scope
        return RemoteUnlockCustodian.Environment(
            log: { try env.log() },
            refreshLog: { try await env.refreshLog() },
            fetchCopy: { [weak session] host, _ in
                guard let session else { throw RemoteChannelError.staleLink }
                return try await RemoteCustodyRead.copy(station: session.station, genesis: scope.genesis, host: host,
                    device: scope.device, sign: session.keys.signRead)
            },
            keyID: session.keys.keyID,
            sign: { [weak session] request, confirmed, log in
                guard let session else { throw RemoteChannelError.staleLink }
                guard env.inFront() else { throw RemoteOwnerAuthenticationError.notForeground }
                // The decision that calls this came from the owner's authentication: approve exactly this grant. An
                // automatic unlock's is routine.
                if request.signRequest().freshConfirmation { try session.keys.approval.approve(request.signRequest()) }
                defer { session.keys.approval.withdraw() }
                return try signUnlockGrant(provider: session.keys, request: request, confirmed: confirmed, log: log,
                    clock: session.custodian)
            },
            present: { [weak self, weak session] prompt, decide in
                // It needs a person now, so the channel that read it with nobody asked closes.
                Task { @MainActor in session?.unlocks.release(prompt.hostID) }
                return self?.present(prompt, decide: decide) ?? {}
            },
            send: { [weak self, weak session] path, unlockID, body in
                guard let self, let session, self.session === session else { return }
                switch path {
                case .link(let link): _ = env.sendLink(link, unlockID, body)
                case .channel(let host):
                    if self.sendChannel(host, .unlockAnswer(unlockID: unlockID, body: body), session: session) {
                        session.channels[host]?.answering.insert(unlockID)
                    } else { _ = session.unlocks.answer(host, unlockID: unlockID, body) }
                }
            },
            revoke: { [weak self] host, generation in self?.removeHost(host, generation: generation) },
            notify: { [weak self] notice in self?.notify(notice) },
            after: env.after,
            locks: session.locks)
    }

    private func unlocksEnvironment(_ session: Session) -> RemoteUnlockChannels.Environment {
        RemoteUnlockChannels.Environment(
            open: env.connectForUnlock,
            waiting: { [weak session] host in
                guard let session else { return [:] }
                return (session.waiting[host] ?? [:]).filter { session.flow.needsChannel($0.key) }.mapValues(\.hinted)
            },
            hasChannel: { [weak session] host in session?.channels[host] != nil },
            pending: { [weak session] pending, host in session?.flow.pending(pending, host: host) },
            result: { [weak self, weak session] result, host in
                guard let self, let session else { return }
                self.unlockResult(result, host: host, session: session)
            },
            lost: { [weak session] host in
                guard let session, session.channels[host]?.ready != true else { return }
                session.flow.pathLost(.channel(host))
            },
            wall: env.wall)
    }

    private func unlockResult(_ result: UnlockResultInfo, host: String, session: Session) {
        session.flow.result(unlockID: result.unlockId, outcome: result.outcome, host: host)
        if result.outcome != .refused { session.waiting[host]?[result.unlockId] = nil }
    }

    /// The agent channel to a host stands before one of this object's own.
    private func requestsEnvironment(_ session: Session) -> RemoteAgentRequests.Environment {
        var requests = env.requests
        let shared = env.requests
        requests.items = { [weak session] host in
            shared.items(host) ?? session?.channels[host].flatMap { $0.ready && $0.channel != nil ? $0.items : nil }
        }
        requests.agents = { [weak self, weak session] host in
            guard let self, let session else { return nil }
            return self.agents(host, session: session)
        }
        // The pages read what they show again when this moves.
        requests.changed = { [weak self] in self?.lockChanged() }
        requests.now = env.wall
        return requests
    }

    private func locksEnvironment(_ session: Session) -> RemoteHostLocks.Environment {
        let env = self.env
        // Nothing is signed or sent for a session that ended.
        let current: @MainActor () throws -> Void = { [weak self, weak session] in
            guard let self, let session, self.session === session else { throw RemoteChannelError.staleLink }
        }
        let front: @MainActor () throws -> Void = {
            try current()
            guard env.inFront() else { throw RemoteOwnerAuthenticationError.notForeground }
        }
        return RemoteHostLocks.Environment(
            log: { try current(); return try env.log() },
            refreshLog: { try current(); return try await env.refreshLog() },
            station: session.station, genesis: session.scope.genesis, keyID: session.keys.keyID,
            sign: { [keys = session.keys] request, confirmed in
                try front()
                return try keys.signLock(request, confirmed: confirmed)
            },
            signReport: { [keys = session.keys] input in
                try front()
                return try keys.signRead(input)
            },
            send: { [weak session] host, lock in
                if (try? session?.channels[host]?.channel?.perform(.hostLock(lock))) == nil { env.sendLock(host, lock) }
            },
            cred: { [weak session] host in session?.creds[host] },
            unlocking: { [weak session] host in
                guard let session else { return false }
                // A hinted unlock counts before its request is here: the channel's welcome comes first.
                return session.flow.isOpen(host: host) || session.waiting[host]?.keys.contains { !session.flow.knows($0) } == true
            },
            changed: { [weak self] _ in self?.lockChanged() })
    }

    // MARK: Presentation

    /// The custody part of the app's state, for the Flutter bridge.
    public func presentation() -> [String: Any] {
        let removals: [[String: Any]] = removals.prefix(Self.maximumPresented).map { removal in
            var row: [String: Any] = ["host": removal.host, "generation": removal.generation, "reason": removal.reason,
                "canCancel": removal.canCancel]
            if let name = hostName(removal.host) { row["hostName"] = name }
            return row
        }
        // Titles hold only checked names (in their bidi isolates) and atem_ids.
        let notices: [[String: Any]] = notices.map { ["id": $0.id, "title": $0.title, "text": Self.display($0.text, limit: 1000)] }
        return ["lockRevision": lockRevision, "hostRemovals": removals, "custodyNotices": notices]
    }

    nonisolated static func display(_ value: String, limit: Int = 200) -> String {
        String(String.UnicodeScalarView(value.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }).prefix(limit))
    }
}
