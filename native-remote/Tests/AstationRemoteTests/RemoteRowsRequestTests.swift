import Foundation
import XCTest
@testable import AstationRemote

/// The device signature on an app's memory, skill and vault calls, with the vector the Station
/// (relay-server/src/scopes.rs), the Mac and Android assert too.
@MainActor
final class RemoteRowsRequestTests: XCTestCase {
    private struct Vector: Decodable {
        let device_id, genesis_hash, method, path, body, message: String
        let time: UInt64
    }

    private func vector() throws -> Vector {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "rows-request-v1", withExtension: "json",
            subdirectory: "Fixtures"))
        return try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
    }

    private func input(_ v: Vector, path: String? = nil) throws -> Data {
        try RemoteRowsRequest.input(device: v.device_id, genesis: v.genesis_hash, method: v.method,
            path: path ?? v.path, body: Data(v.body.utf8), time: v.time)
    }

    func testTheSignedMessageIsTheSharedVector() throws {
        let v = try vector()
        XCTAssertEqual(try input(v).map { String(format: "%02x", $0) }.joined(), v.message)
    }

    func testTheIdentitySignsTheTwoHeaders() throws {
        let f = DeviceIdentityFixture(), identity = try f.load()
        let v = try vector()
        let headers = try RemoteRowsRequest.headers(device: v.device_id, genesis: v.genesis_hash, method: v.method,
            path: v.path, body: Data(v.body.utf8), time: v.time, sign: identity.signRowsRequest)
        XCTAssertEqual(Set(headers.keys), ["Astation-Device-Time", "Astation-Device-Signature"])
        XCTAssertEqual(headers["Astation-Device-Time"], "1798761600000")
        // 64 bytes in unpadded base64url, low S, under the key the device list holds for this device.
        XCTAssertNoThrow(try RemoteManagerAccessRequest.verify(key: identity.publicIdentity.authKey,
            sig: XCTUnwrap(headers["Astation-Device-Signature"]), input: input(v)))
        XCTAssertEqual(f.crypto.signatures, 1)
    }

    func testTheRoutineSignerRefusesAnotherLabelAndAnOversizedInput() throws {
        let f = DeviceIdentityFixture(), identity = try f.load()
        let v = try vector()
        XCTAssertNoThrow(try identity.signRowsRequest(input(v)))
        let read = try RemoteCustodyRead.input(challenge: String(repeating: "CQ", count: 22), device: v.device_id,
            genesis: v.genesis_hash, host: "host-a")
        XCTAssertThrowsError(try identity.signRowsRequest(read), "another label")
        XCTAssertThrowsError(try identity.signRowsRequest(Data(RemoteRowsRequest.label.utf8)), "the label without its length")
        XCTAssertThrowsError(try identity.signCustodyRead(input(v)), "a custody read's signer takes no rows request")

        let room = 4096 - v.message.count / 2
        XCTAssertNoThrow(try identity.signRowsRequest(input(v, path: v.path + String(repeating: "a", count: room))))
        XCTAssertThrowsError(try identity.signRowsRequest(input(v, path: v.path + String(repeating: "a", count: room + 1))),
            "oversized")
        XCTAssertEqual(f.crypto.signatures, 2, "a refused input reaches no key")
    }
}
