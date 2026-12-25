import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

/// The hosts whose upload an offer was refused.
private final class Refusals: @unchecked Sendable {
    private let lock = NSLock()
    private var refused: [String] = []

    var hosts: [String] { lock.withLock { refused } }
    func add(_ host: String) { lock.withLock { refused.append(host) } }
}

final class RemoteHostCertificateTests: XCTestCase {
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
