import AtemClient
import CryptoKit
import Foundation
import Security

/// The applicant retains its signed request across disconnects and commits the verified
/// device and account keys together before reporting enrollment.
@MainActor
public final class RemotePhoneEnrollment {
    public enum SetupState: String { case notEnrolled, pending, enrolled }

    private enum Checkpoint: Codable {
        case pending(RemoteDeviceEnrollmentInvitation, RemoteDeviceEnrollmentRequest)
        case enrolled(Data)
        case home(Home)
    }

    private struct Home: Codable {
        let account: String
        let bootstrap: Data
        var membership: String?
        var kitSaved: Bool
    }

    private let issuer: String
    private let owner: String
    private let station: String
    private let identity: RemoteAppleDeviceIdentity
    private let read: () throws -> Data?
    private let write: (Data) throws -> Void
    private let now: () -> HostClock
    private let transport: RemoteRecoveryHTTP
    private var busy = false
    private weak var activeHostPairing: RemotePhonePairing?

    public convenience init(issuer: String, owner: String, station: String, transport: RemoteRecoveryHTTP) throws {
        guard PortalIntegrationRecord.validOrigin(issuer), PortalIntegrationRecord.validOrigin(station),
              RemoteRecoveryKit.validID(owner), transport.controlStationOrigin == station else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let store = try Self.store(issuer: issuer, owner: owner, station: station)
        let identity = try RemoteAppleDeviceIdentity(issuer: issuer, accountID: owner)
        self.init(issuer: issuer, owner: owner, station: station, transport: transport, identity: identity,
            read: store.read, write: store.write, now: RemoteSystemClock.now)
    }

    init(issuer: String, owner: String, station: String, transport: RemoteRecoveryHTTP,
        identity: RemoteAppleDeviceIdentity, read: @escaping () throws -> Data?, write: @escaping (Data) throws -> Void,
        now: @escaping () -> HostClock) {
        self.issuer = issuer
        self.owner = owner
        self.station = station
        self.transport = transport
        self.identity = identity
        self.read = read
        self.write = write
        self.now = now
    }

    private static func store(issuer: String, owner: String, station: String) throws -> RemoteRecoveryStore {
        let namespace = try JSONEncoder().encode([issuer, owner, station])
        let scope = SHA256.hash(data: namespace).map { String(format: "%02x", $0) }.joined()
        return try RemoteRecoveryStore(accountID: scope, operation: "phone-enrollment-v1")
    }

    // Presentation only. Opening a host still checks the current signed membership.
    public static func setupState(issuer: String, owner: String, station: String) throws -> SetupState {
        let store = try store(issuer: issuer, owner: owner, station: station)
        let checkpoint = try store.read().map { try PropertyListDecoder().decode(Checkpoint.self, from: $0) }
        return setupState(checkpoint, now: RemoteSystemClock.now())
    }

    public func setupState() throws -> SetupState { Self.setupState(try saved(), now: now()) }

    private static func setupState(_ checkpoint: Checkpoint?, now: HostClock) -> SetupState {
        switch checkpoint {
        case .enrolled: return .enrolled
        case .home(let home): return home.kitSaved ? .enrolled : .pending
        case .pending(let invitation, _) where now.wallMs < invitation.expires: return .pending
        default: return .notEnrolled
        }
    }

    private func saved() throws -> Checkpoint? {
        guard let bytes = try read() else { return nil }
        return try PropertyListDecoder().decode(Checkpoint.self, from: bytes)
    }

    private func save(_ checkpoint: Checkpoint) throws {
        try write(PropertyListEncoder().encode(checkpoint))
    }

    public func invitation(scannedJSON: String) throws -> RemoteDeviceEnrollmentInvitation {
        try RemoteDeviceEnrollmentInvitation(scannedJSON: scannedJSON, issuer: issuer, owner: owner,
            station: station, now: now())
    }

    public func pendingCode() throws -> String? {
        guard case .pending(let invitation, let request) = try saved() else { return nil }
        guard now().wallMs < invitation.expires else { return nil }
        try validate(invitation, request)
        return try request.safetyCode
    }

    public func enrolledDevice() throws -> RemoteEnrolledDevice? {
        guard case .enrolled(let bytes) = try saved() else { return nil }
        return try RemoteEnrolledDevice(checkpoint: bytes, issuer: issuer, owner: owner, station: station,
            identity: identity.publicIdentity, now: now())
    }

    public func hasEnrollmentCheckpoint() throws -> Bool {
        try setupState() == .enrolled
    }

    public func hasHomeSetup() throws -> Bool {
        if case .home = try saved() { return true }
        return false
    }

    private func homeBootstrap(_ home: Home, savingKit: Bool = false) throws -> RemoteRecoveryBootstrap {
        try RemoteRecoveryBootstrap(checkpoint: home.bootstrap, accountID: home.account, now: now()) { bytes in
            try self.save(.home(Home(account: home.account, bootstrap: bytes,
                membership: home.membership, kitSaved: savingKit || home.kitSaved)))
        }
    }

    /// Explicitly creates a separate signed device list, or resumes this phone's exact saved genesis.
    public func prepareHomeManager(name: String, current: @escaping () -> Bool,
        confirm: () async -> Bool) async throws -> RemoteRecoveryKit {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        try check()
        let previous = try saved()
        switch previous {
        case .enrolled: throw RemoteDeviceEnrollmentError.alreadyUsed
        case .pending(let invitation, _) where now().wallMs < invitation.expires: throw RemoteDeviceEnrollmentError.alreadyUsed
        default: break
        }
        let account = try await transport.registerManager(identity, label: name, check: check)
        try check()
        let operation: RemoteRecoveryBootstrap
        if case .home(let home) = previous {
            guard home.account == account else { throw RemoteDeviceEnrollmentError.wrongContext }
            operation = try homeBootstrap(home)
        } else {
            let device = identity.publicIdentity
            var secret = Data(count: 32)
            let status = secret.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, 32, $0.baseAddress!) }
            guard status == errSecSuccess else { throw RemoteDeviceIdentityError.invalidIdentity }
            operation = try RemoteRecoveryBootstrap(accountID: account, managerID: device.deviceID, keyID: device.deviceID,
                authKey: device.authKey, encryptionKey: device.encryptionKey, recoverySecret: secret, relayURL: station,
                signedAt: now().wallMs) { bytes in
                    try self.save(.home(Home(account: account, bootstrap: bytes, membership: nil, kitSaved: false)))
                }
        }
        // Even a resumed append or export reveals the recovery secret, so require presence again.
        if (try? operation.committedLog(now: now())) == nil {
            let request: AppendRequest
            if let outstanding = try operation.outstanding() {
                guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
                try check()
                request = outstanding
            } else {
                request = try await identity.confirmGenesis(operation, dataAccount: account, now: now,
                    current: current, confirm: confirm)
            }
            let reply = try await transport.append(genesisHash: operation.genesisHash, request: request)
            try check()
            guard case .stored = reply else { throw RemoteRecoveryError.requiresReview }
            try operation.relayStored(now: now())
        } else {
            guard await confirm() else { throw RemoteRecoveryError.confirmationRequired }
            try check()
        }
        guard case .home(let home) = try saved() else { throw RemoteRecoveryError.notCommitted }
        let log = try await refreshHome(home, check: check)
        let kit = try operation.kit(now: now())
        guard log.recoveryKey() == kit.recoveryKey else { throw RemoteRecoveryError.kitNotCurrent }
        return kit
    }

    public func confirmHomeKitSaved(_ kit: RemoteRecoveryKit) throws {
        guard !busy, case .home(let home) = try saved(), let membership = home.membership else {
            throw RemoteRecoveryError.notCommitted
        }
        let operation = try homeBootstrap(home, savingKit: true)
        let log = try MembershipLog.fromStored(accountId: home.account, genesisHash: operation.genesisHash,
            storedJson: membership, now: now())
        try requireHomeManager(in: log)
        guard log.recoveryKey() == kit.recoveryKey else { throw RemoteRecoveryError.kitNotCurrent }
        try operation.markKitSaved(kit, now: now())
    }

    private func requireHomeManager(in log: MembershipLog) throws {
        let device = identity.publicIdentity
        guard log.frozen() == nil, let member = log.member(deviceId: device.deviceID),
              member.kind == "native", member.status == .active, member.roles.contains("manage"),
              member.authKey == device.authKey, member.encKey == device.encryptionKey else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
    }

    private func refreshHome(_ home: Home, check: () throws -> Void) async throws -> MembershipLog {
        let operation = try homeBootstrap(home)
        let log: MembershipLog
        if let saved = home.membership {
            log = try MembershipLog.fromStored(accountId: home.account, genesisHash: operation.genesisHash,
                storedJson: saved, now: now())
        } else { log = try operation.committedLog(now: now()) }
        var updated = home
        try await RemoteMembershipCheckpoint.refresh(log, from: transport, now: now, check: check) { log in
            let state = try log.storedJson()
            if state != updated.membership {
                updated.membership = state
                try self.save(.home(updated))
            }
        }
        try requireHomeManager(in: log)
        return log
    }

    func currentMembership(current: () -> Bool) async throws -> MembershipLog {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        let checkpoint = try saved()
        if case .home(let home) = checkpoint, home.kitSaved {
            return try await refreshHome(home) {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }
        }
        guard case .enrolled(let bytes) = checkpoint else { throw RemoteRecoveryError.notCommitted }
        return try await RemoteEnrolledDevice.refresh(checkpoint: bytes, issuer: issuer, owner: owner,
            station: station, identity: identity.publicIdentity, transport: transport, now: now, check: {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }, persist: { try self.save(.enrolled($0)) })
    }

    public func enrolledHosts(current: () -> Bool) async throws -> [RemoteWorkHost] {
        let log = try await currentMembership(current: current)
        return try RemoteMembershipCheckpoint.hosts(in: log).map {
            RemoteWorkHost(account: log.accountId(), device: $0.hostId, trust: $0.hostTrustGen)
        }
    }

    public func beginHostPairing(code: String, label: String, current: @escaping () -> Bool,
        observe: @escaping (NativePairingState) -> Void, review: @escaping (RemotePhonePairing.Request) -> Void
    ) throws -> RemotePhonePairing {
        guard current() else { throw AccountLoginError.changed }
        let pinned = try localMembership()
        try requireHomeManager(in: pinned)
        activeHostPairing?.cancel()
        let context = NativePairingContext(accountGeneration: UUID(), account: pinned.accountId(),
            station: station, astationID: identity.publicIdentity.deviceID)
        let pairing = RemotePhonePairing(context: context, transport: transport, register: { [self] in
            let log = try await currentMembership(current: current)
            try requireHomeManager(in: log)
            guard current(), log.accountId() == context.account, log.genesisHash() == pinned.genesisHash() else {
                throw RemoteDeviceEnrollmentError.wrongContext
            }
            let (account, socket) = try await transport.openManagerRoom(identity, label: label) {
                try Task.checkCancellation()
                guard current() else { throw AccountLoginError.changed }
            }
            guard account == context.account else {
                socket.cancel(with: .goingAway, reason: nil)
                throw RemoteDeviceEnrollmentError.wrongContext
            }
            return socket
        }, current: current, observe: observe, review: review)
        activeHostPairing = pairing
        pairing.start(code: code)
        return pairing
    }

    /// Open the phone's own Station socket after checking the selected host against the current signed list.
    public func connect(to host: RemoteWorkHost, current: @escaping () -> Bool, confirm: @escaping () async -> Bool,
        observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        try Task.checkCancellation()
        let pinned = try localMembership()
        guard current(), pinned.accountId() == host.account_id,
              pinned.host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let signer = identity.channelSigner(now: RemoteVerifierSigningGate.evidenceTimeMilliseconds,
            active: current, confirm: confirm)
        try await signer.prepare(isCurrent: current)
        let log = try await currentMembership(current: current)
        guard log.accountId() == host.account_id, log.host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
        let relay = try await transport.memberRelay(genesis: log.genesisHash(), host: host.atem_device_id, observe: observe)
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        let id = identity.publicIdentity.deviceID
        try relay.connect(identity: ClientIdentity(kind: .native, deviceId: id, keyId: id, grantJson: nil), log: log) { request in
            try await signer.sign(request, isCurrent: current)
        }
        return relay
    }

    public var deviceID: String { identity.publicIdentity.deviceID }

    public func localMembership() throws -> MembershipLog {
        if case .home(let home) = try saved(), home.kitSaved, let membership = home.membership {
            let operation = try homeBootstrap(home)
            guard operation.recoveryIsSaved else { throw RemoteRecoveryError.notCommitted }
            let log = try MembershipLog.fromStored(accountId: home.account, genesisHash: operation.genesisHash,
                storedJson: membership, now: now())
            try requireHomeManager(in: log)
            return log
        }
        guard let device = try enrolledDevice() else { throw RemoteRecoveryError.notCommitted }
        return try device.membership(now: now())
    }

    private func validate(_ invitation: RemoteDeviceEnrollmentInvitation, _ request: RemoteDeviceEnrollmentRequest) throws {
        let now = now()
        try invitation.validate(issuer: issuer, owner: owner, station: station, now: now)
        try request.validate(invitation: invitation, now: now)
        guard request.deviceID == identity.publicIdentity.deviceID,
              try request.authKey == identity.publicIdentity.authKey,
              try request.encryptionKey == identity.publicIdentity.encryptionKey else {
            throw RemoteDeviceEnrollmentError.wrongContext
        }
    }

    public func apply(_ invitation: RemoteDeviceEnrollmentInvitation, name: String,
        current: () -> Bool, confirm: () async -> Bool) async throws -> String {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        try Task.checkCancellation()
        guard current() else { throw AccountLoginError.changed }
        try invitation.validate(issuer: issuer, owner: owner, station: station, now: now())
        if let existing = try saved() {
            guard case .pending(let previous, let request) = existing else {
                throw RemoteDeviceEnrollmentError.alreadyUsed
            }
            if now().wallMs < previous.expires {
                guard previous == invitation else { throw RemoteDeviceEnrollmentError.alreadyUsed }
                try validate(previous, request)
                return try request.safetyCode
            }
        }
        let request = try await identity.enrollmentRequest(invitation: invitation, station: station,
            deviceName: name, now: now, current: current, confirm: confirm) { signed in
            try self.save(.pending(invitation, signed))
        }
        return try request.safetyCode
    }

    /// Polling retries the exact saved request if its first submission was lost.
    public func refresh(current: () -> Bool) async throws -> RemoteEnrolledDevice? {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        func check() throws {
            try Task.checkCancellation()
            guard current() else { throw AccountLoginError.changed }
        }
        try check()
        guard case .pending(let invitation, let request) = try saved() else { return try enrolledDevice() }
        try validate(invitation, request)
        var mailbox = try await transport.readEnrollment(invitation, now: now().wallMs)
        try check()
        if mailbox.request == nil {
            mailbox = try await transport.submitEnrollment(request, invitation: invitation, now: now().wallMs)
            try check()
        }
        guard mailbox.request == request else { throw RemoteDeviceEnrollmentTransportError.conflict }
        guard let response = mailbox.response else { return nil }
        let log = try await Self.membership(for: invitation, transport: transport, now: now, check: check)
        try check()
        return try RemoteEnrolledDevice(handoff: response, invitation: invitation, request: request, identity: identity,
            log: log, now: now()) { bytes in try self.save(.enrolled(bytes)) }
    }

    static func membership(for invitation: RemoteDeviceEnrollmentInvitation, transport: RemoteRecoveryTransport,
        now: () -> HostClock, check: () throws -> Void) async throws -> MembershipLog {
        var entries: [String] = []
        var bytes = 0
        for _ in 0..<128 {
            try check()
            let page = try await transport.entries(genesisHash: invitation.genesis, after: UInt64(entries.count))
            try check()
            bytes += page.entries.reduce(0) { $0 + $1.utf8.count }
            guard !page.entries.isEmpty, bytes <= 8_388_608, entries.count + page.entries.count <= 8_192 else {
                throw RemoteRecoveryTransportError.invalidResponse
            }
            entries.append(contentsOf: page.entries)
            if !page.more {
                let now = now()
                let log = try MembershipLog.verify(accountId: invitation.account, genesisHash: invitation.genesis,
                    entries: entries, now: now)
                guard log.head() == page.head, log.frozen() == nil else { throw RemoteRecoveryError.requiresReview }
                try invitation.checkManager(log: log, now: now)
                return log
            }
        }
        throw RemoteRecoveryTransportError.invalidResponse
    }
}
