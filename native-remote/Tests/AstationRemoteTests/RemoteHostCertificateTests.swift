import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// A host that `atem pair`s with a manager phone, through the phone's own host authority: the `add_host` lands
/// on `list`, which stands for the Station's copy and the phone's.
@MainActor
final class PhoneHostPairing {
    let host = "host-a"
    let commit: RemotePairingCommit
    let reveal: RemotePairingReveal
    private let identity: RemoteAppleDeviceIdentity
    private let list: HandoffFixture
    private var journal: Data?

    init(identity: RemoteAppleDeviceIdentity, list: HandoffFixture, machine: [String: Any]? = nil) throws {
        self.identity = identity
        self.list = list
        func key(_ byte: UInt8) -> Data { Data(repeating: byte, count: 32) }
        let channel = try Curve25519.Signing.PrivateKey(rawRepresentation: key(0xaa))
        var fields: [String: Any] = [
            "device_pub": try Curve25519.KeyAgreement.PrivateKey(rawRepresentation: key(0x11)).publicKey.rawRepresentation.base64EncodedString(),
            "device_sign_pub": try Curve25519.Signing.PrivateKey(rawRepresentation: key(0x22)).publicKey.rawRepresentation.base64EncodedString(),
            "unlock_auth_pub": try Curve25519.Signing.PrivateKey(rawRepresentation: key(0x33)).publicKey.rawRepresentation.base64EncodedString(),
            "host_channel_pub": RemoteRecoveryKit.base64URL(channel.publicKey.rawRepresentation),
            "host_enc_key": try pairingTestBinding(channel: channel, account: list.log.accountId(),
                genesis: list.log.genesisHash(), host: host, generation: 1),
            "nonce": key(0x44).base64EncodedString()]
        fields["machine"] = machine
        reveal = try RemotePairingReveal(originalJSON: JSONSerialization.data(withJSONObject: ["type": "verifyReveal", "data": fields]))
        commit = try RemotePairingCommit(context: RemotePairingContext(accountID: list.log.accountId(), hostID: host,
            linkGeneration: UUID()), hostTrustGeneration: 1, commitment: reveal.commitment())
    }

    /// The whole ceremony, the owner having compared the safety code: the phone's keys, and the `deviceVerified`
    /// it sends the host.
    func pair(verified: @escaping (String, RemoteCredentialCertificate, HostClock) -> Void) async throws -> (keys: RemotePairingKeys, sent: Data) {
        let list = list
        let authority = RemotePhoneHostAuthority(identity: identity, account: list.log.accountId(), genesis: list.log.genesisHash(),
            append: { _, request in
                _ = try list.log.extend(entries: [request.entryJson], now: list.now)
                return .stored
            }, now: { list.now }, read: { [unowned self] in journal }, write: { [unowned self] in journal = $0 },
            localMembership: { list.log }, refresh: { _ in list.log }, verified: verified)
        let keys = try await authority.keys(for: commit, current: { true })
        let review = try await authority.prepare(commit: commit, keys: keys, reveal: reveal, current: { true })
        let sent = try await authority.complete(review, confirmedAt: list.now.monoMs, current: { true })
        XCTAssertTrue(try authority.hasPin(host: host))
        return (keys, sent)
    }
}

/// The hosts whose upload an offer was refused.
private final class Refusals: @unchecked Sendable {
    private let lock = NSLock()
    private var refused: [String] = []

    var hosts: [String] { lock.withLock { refused } }
    func add(_ host: String) { lock.withLock { refused.append(host) } }
}

final class RemoteHostCertificateTests: XCTestCase {
    /// The owner confirmed a pairing on this phone whose entry never arrived. The next change sends it first and asks
    /// only for itself; one the list went past is dropped.
    @MainActor
    func testAPairingThatNeverArrivedHoldsUpNoOtherChange() async throws {
        for passed in [false, true] {
            let f = try RotatingPhoneFixture()
            defer { f.close() }
            for host in passed ? ["host-b", "host-c"] : ["host-b"] {
                try f.list.append(["action": "add_host", "host": ["host_id": host, "host_trust_gen": 1,
                    "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation)]]])
            }
            f.station.entries = f.list.log.entries()
            let phone = f.phone(), pairing = try PhoneHostPairing(identity: f.identity, list: f.list)
            _ = try await phone.activateManager(current: { true }) { _ in true }
            let authority = try phone.authority(for: f.station.log())
            // The ceremony ends here: the core lets a device hold one open entry at a time.
            do {
                let keys = try await authority.keys(for: pairing.commit, current: { true })
                let review = try await authority.prepare(commit: pairing.commit, keys: keys, reveal: pairing.reveal, current: { true })
                f.station.beforeAppend = { throw URLError(.networkConnectionLost) }
                _ = try await authority.complete(review, confirmedAt: f.list.now.monoMs, current: { true })
                XCTFail("the entry never arrived")
            } catch {}
            XCTAssertTrue(try authority.hasOutstanding(in: f.station.log()))
            XCTAssertTrue(f.station.appended.isEmpty)
            if passed {
                try f.list.append(["action": "remove_host", "host_id": "host-c"])
                f.station.entries = f.list.log.entries()
            }

            var asked = 0
            let log = try f.station.log()
            try await phone.removeHost(genesis: log.genesisHash(), head: log.head().hash, host: "host-b", generation: 1,
                current: { true }, credentials: RemotePhoneCredentialFollow(current: { true }), confirm: { asked += 1; return true })
            XCTAssertEqual(asked, 1)
            let after = try f.station.log()
            XCTAssertEqual(after.host(hostId: "host-a") == nil, passed)
            XCTAssertNil(after.host(hostId: "host-b"))
            XCTAssertFalse(try authority.hasOutstanding(in: after))
            try await f.settle()
        }
    }

    /// The host pins only a list whose `add_host` holds what it revealed.
    @MainActor
    func testAHostsMachineProofGoesIntoTheEntryThePhoneSigns() async throws {
        let device = DeviceIdentityFixture()
        let identity = try device.load(account: "account-a")
        let key = ["alg": "p256", "pub": RemoteRecoveryKit.base64URL(identity.publicIdentity.authKey.raw)]
        let proofs: [[String: Any]?] = [["kind": "secure_enclave", "key": key], ["kind": "tpm2", "key": key],
            ["kind": "fingerprint", "value": String(repeating: "ab", count: 32)], nil]
        for proof in proofs {
            let list = try HandoffFixture(member: identity.publicIdentity)
            _ = try await PhoneHostPairing(identity: identity, list: list, machine: proof).pair { _, _, _ in }
            let entry = try JSONSerialization.jsonObject(with: Data(XCTUnwrap(list.log.entries().last).utf8)) as? [String: Any]
            let body = try XCTUnwrap(entry?["body"] as? [String: Any]), host = try XCTUnwrap(body["host"] as? [String: Any])
            XCTAssertEqual(body["action"] as? String, "add_host")
            XCTAssertEqual(host["machine"] as? NSDictionary, proof as NSDictionary?)
        }
    }

    /// The certificate is the Mac's (`AtemVerificationController.reveal`) from the same values: the statement and
    /// signature the host is sent, with the ceremony's trust generation, channel key and nonces.
    @MainActor
    func testPairingBuildsTheCertificateTheStationTakes() async throws {
        let device = DeviceIdentityFixture()
        let identity = try device.load(account: "account-a")
        let list = try HandoffFixture(member: identity.publicIdentity)
        let pairing = try PhoneHostPairing(identity: identity, list: list)
        var verified: [String: RemoteCredentialCertificate] = [:]
        let (keys, sent) = try await pairing.pair { host, certificate, _ in verified[host] = certificate }
        XCTAssertEqual(Array(verified.keys), ["host-a"])
        let certificate = try XCTUnwrap(verified["host-a"])

        struct Message: Decodable {
            struct Body: Decodable { let device_verified: AtemSignedWire }
            let type: String
            let data: Body
        }
        let message = try JSONDecoder().decode(Message.self, from: sent)
        XCTAssertEqual(message.type, "deviceVerified")
        XCTAssertEqual(certificate, RemoteCredentialCertificate(hostTrustGen: pairing.commit.hostTrustGeneration,
            certificate: RemoteCredentialSigned(statement: message.data.device_verified.statement,
                signature: message.data.device_verified.signature),
            hostChannelPub: pairing.reveal.hostChannelPublicKey, nonceA: pairing.reveal.nonce, nonceS: keys.nonce))

        // A manager's check before it seals a key to the host: the certificate is this ceremony's, signed by the
        // manager whose add_host it is.
        XCTAssertEqual(RemoteCredentialHostCheck.check(log: list.log, hostID: "host-a", certificate: certificate, now: list.now),
            .bound(devicePub: pairing.reveal.devicePublicKey))

        // The Station's route takes the upload, and serves it back with the trust generation of its own list.
        let station = CredMemoryStation(log: list.log)
        try await station.putDevice(genesis: list.log.genesisHash(), device: "host-a", body: certificate.uploadBody())
        XCTAssertEqual(station.certificates, ["host-a": certificate])
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: certificate.uploadBody()) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["v", "certificate", "host_channel_pub", "nonce_a", "nonce_s"])
    }

    /// The Mac's rule and the phones', on acct-1 of the core's vectors: mgr-1 manages it, dev-1 and dev-2 are its hosts.
    func testTheOfferUploadsOnlyTheCertificatesTheStationLacks() async throws {
        let (log, genesis, now) = try CredVectors.list()
        try CredVectors.addHost("dev-2", to: log, now: now)
        let station = CredMemoryStation(log: log)
        let signer = CredTestSigner()
        let custodian = RemoteCredentialCustodian(account: CredVectors.account, genesis: genesis, signer: "mgr-1",
            keyID: signer.keyID, station: station, storage: CredMemoryStorage(), membership: { log }, signing: signer,
            clock: { now })
        let certificate = try CredVectors.certificate(log: log)
        let stranger = RemoteCredentialCertificate(hostTrustGen: 1,
            certificate: RemoteCredentialSigned(statement: Data("statement".utf8), signature: Data(repeating: 1, count: 64)),
            hostChannelPub: Data(repeating: 2, count: 32), nonceA: Data(repeating: 3, count: 32), nonceS: Data(repeating: 4, count: 32))
        func uploads() -> [String] { station.locked { station.journal.compactMap { $0["device"] as? String } } }

        try await custodian.offer([:])
        XCTAssertEqual(uploads(), [])

        // dev-9 isn't a host of the account, and dev-2's certificate isn't kept here.
        try await custodian.offer(["dev-1": certificate, "dev-9": stranger])
        XCTAssertEqual(uploads(), ["dev-1"])
        XCTAssertEqual(station.locked { station.certificates }, ["dev-1": certificate])

        // A Station that holds it is sent nothing.
        try await custodian.offer(["dev-1": certificate])
        XCTAssertEqual(uploads(), ["dev-1"])

        // One that doesn't bind the host (an older pairing's) is replaced.
        station.locked { station.certificates["dev-1"] = try? CredVectors.certificate(log: log, trustGen: 9) }
        try await custodian.offer(["dev-1": certificate])
        XCTAssertEqual(uploads(), ["dev-1", "dev-1"])
        XCTAssertEqual(station.locked { station.certificates }, ["dev-1": certificate])

        // A refusal is the caller's to report, and nothing is thrown for it.
        station.locked {
            station.certificates = [:]
            station.refusesUploads = true
        }
        let refusals = Refusals()
        try await custodian.offer(["dev-1": certificate]) { host, error in
            XCTAssertEqual(error as? RemoteCredentialStationError, .unavailable)
            refusals.add(host)
        }
        XCTAssertEqual(refusals.hosts, ["dev-1"])
        XCTAssertEqual(uploads(), ["dev-1", "dev-1"])
    }
}
