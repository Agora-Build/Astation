import AtemClient
import CryptoKit
import Foundation

/// The applicant retains its signed request across disconnects and commits the verified
/// device and account keys together before reporting enrollment.
@MainActor
public final class RemotePhoneEnrollment {
    public enum SetupState: String { case notEnrolled, pending, enrolled }

    private enum Checkpoint: Codable {
        case pending(RemoteDeviceEnrollmentInvitation, RemoteDeviceEnrollmentRequest)
        case enrolled(Data)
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
        if case .enrolled = try saved() { return true }
        return false
    }

    func currentMembership(current: () -> Bool) async throws -> MembershipLog {
        guard !busy else { throw RemoteRecoveryError.busy }
        busy = true
        defer { busy = false }
        guard case .enrolled(let bytes) = try saved() else { throw RemoteRecoveryError.notCommitted }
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

    /// Open the phone's own Station socket after checking the selected host against the current signed list.
    public func connect(to host: RemoteWorkHost, current: @escaping () -> Bool, confirm: @escaping () async -> Bool,
        observe: @escaping (RemoteAgentChannel.Event) -> Void) async throws -> RemoteRelayClient {
        try Task.checkCancellation()
        guard current(), let device = try enrolledDevice(), device.accountID == host.account_id,
              try device.membership(now: now()).host(hostId: host.atem_device_id)?.hostTrustGen == host.host_trust_gen else {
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
