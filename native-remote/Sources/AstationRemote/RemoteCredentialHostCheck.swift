import AtemClient
import CryptoKit
import Foundation

/// Whether a manager may seal a credential key to a host (e2e-encryption.md "Before a
/// manager seals a grant to a host"): the host's device key comes from its certificate,
/// bound to its newest current `add_host`, never from the Station's row alone.
public enum RemoteCredentialHostState: Equatable, Sendable {
    case bound(devicePub: Data)
    /// The Station holds no certificate: `atem pair verify` on the host uploads one.
    case missing
    case refused(String)
    /// Not current in the device list: it gets nothing new.
    case removed

    public var devicePub: Data? {
        if case .bound(let key) = self { return key }
        return nil
    }
}

public enum RemoteCredentialHostCheck {
    private static let certificateLabel = Data("atem-device-verified-v1".utf8)

    /// Every host current in `log`, sorted.
    public static func hosts(_ log: MembershipLog) -> [String] {
        let ids = log.entries().compactMap { entry -> String? in
            guard let body = try? body(entry) else { return nil }
            return (body["host"] as? [String: Any])?["host_id"] as? String
        }
        return Set(ids).filter { log.host(hostId: $0) != nil }.sorted()
    }

    public static func check(log: MembershipLog, hostID: String, certificate: RemoteCredentialCertificate?,
        now: HostClock = RemoteSystemClock.now()) -> RemoteCredentialHostState {
        guard let host = log.host(hostId: hostID) else { return .removed }
        guard let certificate else { return .missing }
        do { return .bound(devicePub: try bind(log: log, host: host, certificate: certificate, now: now)) }
        catch let error as Refusal { return .refused(error.reason) }
        catch { return .refused("the certificate doesn't verify") }
    }

    private struct Refusal: Error { let reason: String }

    private static func body(_ entry: String) throws -> [String: Any] {
        guard let body = try JSONSerialization.jsonObject(with: Data(signedObjectInfo(json: entry).bodyJcs.utf8))
            as? [String: Any] else { throw Refusal(reason: "an unreadable device-list entry") }
        return body
    }

    private static func bind(log: MembershipLog, host: HostInfo, certificate: RemoteCredentialCertificate,
        now: HostClock) throws -> Data {
        let entries = log.entries()
        // The newest add_host of this host, with its signer and position.
        guard let index = entries.lastIndex(where: { entry in
            guard let body = try? body(entry), body["action"] as? String == "add_host" else { return false }
            return (body["host"] as? [String: Any])?["host_id"] as? String == host.hostId
        }) else { throw Refusal(reason: "no add_host for this host") }
        let added = try body(entries[index])
        guard let signer = added["signer"] as? String,
              let key = (added["host"] as? [String: Any])?["host_key"] as? [String: String],
              host.hostKey.alg == .ed25519,
              key == ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(host.hostKey.raw)] else {
            throw Refusal(reason: "the newest add_host isn't the host the list names")
        }
        guard certificate.hostChannelPub == host.hostKey.raw, certificate.hostTrustGen == host.hostTrustGen else {
            throw Refusal(reason: "the certificate isn't bound to the host's newest add_host")
        }
        let statement = certificate.certificate.statement
        guard let fields = try? AtemE2ECrypto.decode(statement, maximumFields: 9), fields.count == 9,
              (try? AtemE2ECrypto.encode(fields)) == statement, fields[0] == certificateLabel,
              fields[2].count == 8, fields[8].count == 8,
              [fields[4], fields[5], fields[6], fields[7]].allSatisfy({ $0.count == 32 }) else {
            throw Refusal(reason: "a certificate of another shape")
        }
        guard fields[1] == Data(log.accountId().utf8) else { throw Refusal(reason: "a certificate for another account") }
        guard fields[3] == Data(host.hostId.utf8) else { throw Refusal(reason: "a certificate for another host") }
        let devicePub = fields[4], deviceSignPub = fields[5], unlockAuthPub = fields[6], transcript = fields[7]
        let commitment = Data(SHA256.hash(data: try AtemE2ECrypto.encode([Data("atem-verify-commit-v1".utf8),
            devicePub, deviceSignPub, unlockAuthPub, certificate.hostChannelPub, certificate.nonceA])))
        guard try AtemE2ECrypto.transcript(commitment: commitment, nonceA: certificate.nonceA,
            nonceS: certificate.nonceS) == transcript else {
            throw Refusal(reason: "the transcript isn't this ceremony's")
        }
        // The P-256 auth_key the add_host's signer held at that entry (a later removal
        // doesn't void a pairing): the list as it stood there.
        let then = try MembershipLog.verify(accountId: log.accountId(), genesisHash: log.genesisHash(),
            entries: Array(entries[...index]), now: now)
        guard let member = then.member(deviceId: signer), member.authKey.alg == .p256,
              AtemE2ECrypto.verifyP256Signature(certificate.certificate.signature, message: statement,
                publicKey: member.authKey.raw) else {
            throw Refusal(reason: "the certificate isn't signed by the manager that added this host")
        }
        return devicePub
    }
}

extension RemoteCredentialCustodian {
    /// Uploads the certificate of each host verified by this device that the Station lacks (or holds an older one
    /// of). `refused` hears of an upload the Station didn't take; the others are still offered.
    public func offer(_ held: [String: RemoteCredentialCertificate],
        refused: @Sendable (_ host: String, Error) -> Void = { _, _ in }) async throws {
        guard !held.isEmpty else { return }
        for host in try await overview().hosts where host.state.devicePub == nil {
            guard host.state != .removed, let certificate = held[host.id] else { continue }
            do { try await uploadCertificate(device: host.id, certificate: certificate) }
            catch { refused(host.id, error) }
        }
    }
}
