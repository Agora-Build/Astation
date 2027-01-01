import AtemClient
import AstationRemote
import Foundation

enum StationHostChannelsError: LocalizedError, Equatable {
    /// The owner confirmed, and then Astation wasn't in front or this Mac was locked.
    case notInFront

    var errorDescription: String? {
        "Another app came in front of Astation right after you confirmed, so this didn’t finish. Try again."
    }
}

/// r9 channels this Mac opens through Station to listed hosts it holds no other channel to, such as hosts
/// paired from a phone (#334). Station only routes; each host authorizes this Mac by its signed device list.
@MainActor
final class StationHostChannels {
    /// A socket factory for one signed list's genesis, authorized once for every host it opens.
    typealias Connector = @MainActor (_ genesis: String, _ current: @escaping () -> Bool) async throws
        -> (_ host: String) throws -> IdentityRelaySocket

    struct Held: Equatable {
        let account: String
        let head: LogHead?
    }

    struct Plan: Equatable {
        var open: [String] = []
        var close: [String] = []
    }

    /// Listed hosts with no channel of this Mac get one; a held channel closes once its account or list
    /// moved on, its host left the list, or this Mac holds its own channel to that host.
    static func plan(listed: [String], logAccount: String, account: String, head: LogHead,
                     linked: Set<String>, held: [String: Held]) -> Plan {
        let listed = Set(listed)
        var plan = Plan()
        plan.close = held.filter { host, channel in
            channel.account != account || channel.account != logAccount || channel.head != head
                || !listed.contains(host) || linked.contains(host)
        }.keys.sorted()
        guard logAccount == account else { return plan }
        plan.open = listed.filter { !linked.contains($0) && (held[$0] == nil || plan.close.contains($0)) }.sorted()
        return plan
    }

    private struct Channel {
        let connection: AstationR9Connection
        let socket: StationChannelSocket
        var welcomed = false
    }

    private let connector: Connector
    private let signer: () throws -> AstationChannelSigner
    private let identity: () -> ClientIdentity
    private var channels: [String: Channel] = [:]
    private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var leases = 0

    init(connector: @escaping Connector, signer: @escaping () throws -> AstationChannelSigner,
         identity: @escaping () -> ClientIdentity) {
        self.connector = connector
        self.signer = signer
        self.identity = identity
    }

    var hosts: [String] { channels.keys.sorted() }

    /// How long a change waits for a host's welcome.
    nonisolated static let patience: Duration = .seconds(15)

    /// Channels stay open while any signing holds a lease.
    func retain() { leases += 1 }

    func release() {
        leases = max(0, leases - 1)
        if leases == 0 { closeAll() }
    }

    /// Opens a channel to each of `hosts` on `log` that this Mac has no channel to, then waits until each is
    /// welcomed or closed; `deviceCheck` remembers the welcomes. `confirm` asks the owner in place of the signer's
    /// own prompt, and declining throws `CancellationError`. `live` bounds the channels themselves; `current` bounds this call.
    func open(_ hosts: Set<String>, in log: MembershipLog, account: String, linked: Set<String>, deviceCheck: RemoteDeviceCheck,
              confirm: (() async -> Bool)? = nil, live: @escaping () -> Bool,
              current: @escaping () -> Bool, timeout: Duration = patience) async throws {
        guard leases > 0 else { return }
        let held = channels.mapValues { Held(account: $0.connection.context.account, head: $0.connection.membershipHead) }
        var plan = Self.plan(listed: try RemotePhoneEnrollment.hosts(in: log).map(\.atem_device_id),
            logAccount: log.accountId(), account: account, head: log.head(), linked: linked, held: held)
        plan.close.forEach(close)
        plan.open.removeAll { !hosts.contains($0) }
        guard !plan.open.isEmpty else { return }
        let active = { current() && live() }
        // Station drops a channel socket that doesn't open within 10 s, so the owner confirms first.
        let signer = try await confirmed(confirm, current: active)
        guard active(), leases > 0 else { throw AccountLoginError.changed }
        let makeSocket = try await connector(log.genesisHash(), active)
        guard active(), leases > 0 else { throw AccountLoginError.changed }
        for host in plan.open where channels[host] == nil {
            do { try start(host, log: log, socket: makeSocket, signer: signer, deviceCheck: deviceCheck, live: live) }
            catch { Log.warn("[R9] No Station channel to \(host): \(error.localizedDescription)") }
        }
        await settle(timeout: timeout, current: active) { plan.open.allSatisfy { self.channels[$0]?.welcomed != false } }
    }

    /// Waits until a host just paired welcomes the link this Mac opens to it itself, for as long as `open` waits.
    /// `confirm` covers that link too when it hasn't asked the owner yet.
    func firstWelcome(_ welcomed: @escaping () -> Bool, confirm: @escaping () async -> Bool, current: @escaping () -> Bool,
                      timeout: Duration = patience) async throws {
        _ = try await confirmed(confirm, current: current)
        await settle(timeout: timeout, current: current, until: welcomed)
    }

    /// One of this Mac's own links was welcomed.
    func linkWelcomed() { changed() }

    private func confirmed(_ confirm: (() async -> Bool)?, current: @escaping () -> Bool) async throws -> AstationChannelSigner {
        let signer = try self.signer()
        do { try await signer.prepare(isCurrent: current, confirm: confirm) }
        catch let error as RemoteOwnerAuthenticationError {
            switch error {
            case .denied where confirm != nil: throw CancellationError()
            case .denied, .cancelled, .expired: throw RemoteRecoveryError.confirmationRequired
            case .notForeground, .invalidated: throw StationHostChannelsError.notInFront
            case .staleContext: throw AccountLoginError.changed
            }
        }
        return signer
    }

    func membershipCommitted(_ head: LogHead) {
        for (host, channel) in channels where channel.connection.membershipHead != head { close(host) }
    }

    func closeAll() {
        for host in channels.keys { close(host) }
    }

    /// `refusals`: how often in a row the host answered `busy` so far.
    private func start(_ host: String, log: MembershipLog, socket makeSocket: @escaping (_ host: String) throws -> IdentityRelaySocket,
                       signer: AstationChannelSigner, deviceCheck: RemoteDeviceCheck, live: @escaping () -> Bool, refusals: Int = 0) throws {
        let generation = UUID()
        let context = AtemSessionContext(route: RemoteTerminalConnection(clientId: StationHostSessions.clientID(host),
            connectionId: generation.uuidString), account: log.accountId(), device: host, pairingSession: "")
        let transport = StationChannelSocket(try makeSocket(host), receive: { [weak self] bytes in
            guard let channel = self?.channels[host], channel.connection.generation == generation else { return }
            channel.connection.receive(bytes)
        }, closed: { [weak self] _ in
            guard self?.channels[host]?.connection.generation == generation else { return }
            self?.close(host)
        })
        let connection = AstationR9Connection(context: context,
            current: { [weak self] in live() && self?.channels[host]?.connection.generation == generation },
            write: { bytes, completion in transport.send(bytes, completion: completion) },
            welcomed: { [weak self] _ in self?.welcomed(host, generation: generation) },
            receive: { _ in },
            failed: { [weak self] message, kind in
                guard let self, kind == .busy, channels[host]?.welcomed == false, refusals + 1 < RemoteHostBusy.limit else {
                    self?.failed(host, generation: generation, message: message); return
                }
                // It stays in `channels`, so `open` still waits for it.
                channels[host]?.socket.cancel()
                Task {
                    try? await Task.sleep(for: .seconds(RemoteHostBusy.pause()))
                    guard self.channels[host]?.connection.generation == generation else { return }
                    do {
                        try self.start(host, log: log, socket: makeSocket, signer: signer, deviceCheck: deviceCheck, live: live,
                            refusals: refusals + 1)
                    } catch { self.failed(host, generation: generation, message: error.localizedDescription) }
                }
            },
            refreshMembership: { _ in }, generation: generation)
        channels[host] = Channel(connection: connection, socket: transport)
        do { try connection.start(identity: identity(), log: log, signer: signer, deviceCheck: deviceCheck, quietly: refusals > 0) }
        catch { close(host); throw error }
    }

    private func welcomed(_ host: String, generation: UUID) {
        guard channels[host]?.connection.generation == generation else { return }
        channels[host]?.welcomed = true
        Log.info("[R9] Station channel to \(host) ready")
        changed()
    }

    private func failed(_ host: String, generation: UUID, message: String) {
        guard let channel = channels[host], channel.connection.generation == generation else { return }
        channels[host] = nil
        channel.socket.cancel()
        Log.warn("[R9] Station channel to \(host) closed: \(message)")
        changed()
    }

    private func close(_ host: String) {
        guard let channel = channels.removeValue(forKey: host) else { return }
        channel.connection.disconnect()
        channel.socket.cancel()
        changed()
    }

    private func changed() {
        for waiter in waiters.values { waiter.yield() }
    }

    private func settle(timeout: Duration, current: @escaping () -> Bool, until done: () -> Bool) async {
        let id = UUID()
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        waiters[id] = continuation
        let timer = Task {
            try? await Task.sleep(for: timeout)
            continuation.finish()
        }
        defer {
            timer.cancel()
            waiters[id] = nil
            continuation.finish()
        }
        continuation.yield()
        for await _ in events {
            guard !Task.isCancelled, current() else { return }
            if done() { return }
        }
    }
}

/// One r9 channel's socket through Station. It reads until the socket fails, then reports why, once.
@MainActor
final class StationChannelSocket {
    private let socket: IdentityRelaySocket
    private var receive: ((Data) -> Void)?
    private var closed: ((String?) -> Void)?

    init(_ socket: IdentityRelaySocket, receive: @escaping (Data) -> Void, closed: @escaping (String?) -> Void) {
        self.socket = socket
        self.receive = receive
        self.closed = closed
        socket.resume()
        read()
    }

    func send(_ bytes: Data, completion: @escaping (Error?) -> Void) {
        guard closed != nil, let text = String(data: bytes, encoding: .utf8) else {
            completion(RemoteChannelError.staleLink); return
        }
        socket.send(.string(text)) { [weak self] error in
            Task { @MainActor in
                // The refusal is reported before the link hears of the failed write, so its reason wins.
                if error != nil { self?.fail() }
                completion(error)
            }
        }
    }

    func cancel() {
        guard closed != nil else { return }
        receive = nil
        closed = nil
        socket.cancel(with: .goingAway, reason: nil)
    }

    private func read() {
        socket.receive { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self, let receive = self.receive else { return }
                switch result {
                case .success(.string(let text)): receive(Data(text.utf8))
                case .success(.data(let data)): receive(data)
                default: self.fail(); return
                }
                guard self.receive != nil else { return }
                self.read()
            }
        }
    }

    private func fail() {
        guard let closed else { return }
        let status = ((socket as? URLSessionTask)?.response as? HTTPURLResponse)?.statusCode
        cancel()
        closed(Self.refusal(status: status))
    }

    static let notConnected = "This host isn't connected to Station right now. Try again in a moment. If that doesn't help, check that Atem is running on it (atem status)."

    /// Why Station refused the channel's upgrade; nil when it never answered or the channel had opened.
    static func refusal(status: Int?) -> String? {
        switch status {
        case nil, 101?: return nil
        case 503?: return notConnected
        case 404?: return "Station doesn't have this host on your device list yet. Retry once the list has synced."
        case 401?, 403?: return "Station didn't accept this Mac's sign-in. Sign in again, then retry."
        case 429?: return "Station is busy. Retry in a moment."
        case let code?: return "Station declined the connection (HTTP \(code))."
        }
    }
}
