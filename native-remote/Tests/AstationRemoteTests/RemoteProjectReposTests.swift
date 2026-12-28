import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

/// The repos document's two Station calls (relay-server/src/project_repos.rs), with the pinned core's document.
final class RemoteProjectReposTests: XCTestCase {
    private let host = "project-repos.station.invalid"
    private let project = "3f0c9a52-7d1e-4b8a-9c46-2e5d8f71a0b3"
    private let other = "7b1e2c3d-4f5a-4b6c-8d7e-9f0a1b2c3d4e"
    private let genesis = String(repeating: "12", count: 32)
    private let device = "dev-mac"
    private let time: UInt64 = 1_798_761_600_000
    private let key = AccountKey(kid: "0123abcd", k: Data(repeating: 0x55, count: 32))
    private let spare = AccountKey(kid: "4567cdef", k: Data(repeating: 0x66, count: 32))
    /// As Git spells them, and the keys the core makes of them.
    private let labels = ["github.com/agora-build/atem", "github.com/Agora-Build/Astation"]
    private let sorted = ["github.com/agora-build/astation", "github.com/agora-build/atem"]
    private let signer = P256.Signing.PrivateKey()

    /// The requests the stub received, each with its body.
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [(request: URLRequest, body: Data)] = []

        var calls: [(request: URLRequest, body: Data)] {
            lock.lock(); defer { lock.unlock() }
            return all
        }

        func add(_ request: URLRequest) {
            var body = request.httpBody ?? Data()
            if body.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 1024)
                while true {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count > 0 else { break }
                    body.append(contentsOf: buffer.prefix(count))
                }
            }
            lock.lock(); defer { lock.unlock() }
            all.append((request, body))
        }
    }

    private func client(_ seen: Seen = Seen(), answer: @escaping RecoveryHTTPStub.Handler) throws -> RemoteProjectReposHTTP {
        RecoveryHTTPStub.install(host: host) { request in
            seen.add(request)
            return try answer(request)
        }
        addTeardownBlock { [host] in RecoveryHTTPStub.remove(host: host) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return try RemoteProjectReposHTTP(relayURL: "wss://\(host)/ws", configuration: config,
            accessToken: { "synthetic-test-token" })
    }

    private func sign(_ input: Data) throws -> Data { try signer.signature(for: input).rawRepresentation }

    /// The path with its query string as the stub received it: what the Station rebuilds the signed message from.
    private static func target(_ request: URLRequest) throws -> String {
        let parts = try XCTUnwrap(URLComponents(url: XCTUnwrap(request.url), resolvingAgainstBaseURL: false))
        return parts.percentEncodedPath + "?" + (parts.percentEncodedQuery ?? "")
    }

    /// What a save of `labels` sends: the hash it returns and the sealed body.
    private func saved() async throws -> (hash: String, sealed: Data) {
        let seen = Seen()
        let hash = try await client(seen) { _ in (204, Data()) }.save(projectID: project, labels: labels, key: key,
            genesis: genesis, device: device, time: time, sign: sign)
        return (hash, try XCTUnwrap(seen.calls.first).body)
    }

    private func thrown<T>(_ body: () async throws -> T) async -> Error? {
        do { _ = try await body(); return nil } catch { return error }
    }

    /// The core's refusal, as its kind and code.
    private static func core(_ error: Error?) -> String? {
        switch error as? AtemError {
        case .Field(let code, _)?: return "field " + code
        case .Repos(let code, _)?: return "repos " + code
        default: return nil
        }
    }

    /// Before a new account key goes on: the same bytes under the new key, at the same digest.
    func testAResealStoresTheSameDocumentUnderTheNewKey() async throws {
        let (hash, sealed) = try await saved()
        let before = try projectReposOpen(kid: key.kid, accountKey: key.k, projectId: project,
            text: XCTUnwrap(String(data: sealed, encoding: .utf8)))
        let seen = Seen()
        let station = try client(seen) { request in request.httpMethod == "GET" ? (200, sealed) : (204, Data()) }
        let done = try await station.reseal(projectID: project, reposHash: hash, keys: [spare, key], under: spare,
            genesis: genesis, device: device, time: time, sign: sign)
        XCTAssertTrue(done)
        XCTAssertEqual(seen.calls.map { $0.request.httpMethod }, ["GET", "PUT"])
        let put = try XCTUnwrap(seen.calls.last)
        XCTAssertEqual(try Self.target(put.request), "/api/project-repos/\(hash)?id=dev-mac&genesis=\(genesis)")
        XCTAssertNotNil(put.request.value(forHTTPHeaderField: "Astation-Device-Signature"))
        let text = try XCTUnwrap(String(data: put.body, encoding: .utf8))
        XCTAssertEqual(try fieldKid(text: text), spare.kid)
        XCTAssertEqual(try projectReposOpen(kid: spare.kid, accountKey: spare.k, projectId: project, text: text), before,
            "the plaintext, and so the digest, is unchanged")

        // No copy: nothing to seal again, and nothing is sent after the read.
        let none = Seen()
        let missing = try await client(none) { _ in (404, Data()) }.reseal(projectID: project, reposHash: hash,
            keys: [key], under: spare, genesis: genesis, device: device, time: time, sign: sign)
        XCTAssertFalse(missing)
        XCTAssertEqual(none.calls.map { $0.request.httpMethod }, ["GET"])

        // A copy that isn't the one the hash names is never stored again.
        let wrong = Seen()
        let digest = String(repeating: "ab", count: 32)
        let error = await thrown {
            try await self.client(wrong) { request in request.httpMethod == "GET" ? (200, sealed) : (204, Data()) }
                .reseal(projectID: self.project, reposHash: digest, keys: [self.key], under: self.spare,
                    genesis: self.genesis, device: self.device, time: self.time, sign: self.sign)
        }
        XCTAssertEqual(Self.core(error), "repos digest_mismatch")
        XCTAssertEqual(wrong.calls.map { $0.request.httpMethod }, ["GET"])
    }

    /// Every live project with repos, each once; the first that can't be stored ends it.
    func testAResealOfTheListStoresEveryProjectsDocumentUnderTheNewKey() async throws {
        let (log, genesis, now) = try CredVectors.list()
        var documents: [String: Data] = [:]
        for (id, name, labels) in [(project, "Web", self.labels), (other, "Api", ["github.com/agora-build/dialf"])] {
            let seen = Seen()
            let hash = try await client(seen) { _ in (204, Data()) }.save(projectID: id, labels: labels, key: key,
                genesis: genesis, device: device, time: time, sign: sign)
            documents[hash] = try XCTUnwrap(seen.calls.first).body
            try CredVectors.setProject(ProjectInfo(id: id, name: name, address: name, hosts: ["dev-1"], messaging: false,
                reposHash: hash), to: log, now: now)
        }
        try CredVectors.setProject(ProjectInfo(id: "9c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f", name: "Bare", address: "Bare", hosts: ["dev-1"],
            messaging: false, reposHash: nil), to: log, now: now)
        func reseal(_ seen: Seen, keys: [AccountKey]? = nil, keeps: @escaping (String) -> Bool = { _ in true },
            put: Int = 204) async throws {
            let station = try client(seen) { request in
                guard request.httpMethod == "GET" else { return (put, Data()) }
                let hash = try XCTUnwrap(request.url).lastPathComponent
                return keeps(hash) ? (200, try XCTUnwrap(documents[hash])) : (404, Data())
            }
            try await station.resealAll(in: log, keys: keys ?? [key, spare], under: spare.kid, device: device, time: { self.time },
                sign: sign)
        }

        var seen = Seen()
        try await reseal(seen)
        XCTAssertEqual(seen.calls.map { $0.request.httpMethod }, ["GET", "PUT", "GET", "PUT"])
        let puts = seen.calls.filter { $0.request.httpMethod == "PUT" }
        XCTAssertEqual(Set(puts.compactMap { $0.request.url?.lastPathComponent }), Set(documents.keys))
        for put in puts { XCTAssertEqual(try fieldKid(text: XCTUnwrap(String(data: put.body, encoding: .utf8))), spare.kid) }

        seen = Seen()
        var error = await thrown { try await reseal(seen, put: 503) }
        XCTAssertEqual(error as? RemoteProjectReposError, .unavailable)
        XCTAssertEqual(seen.calls.map { $0.request.httpMethod }, ["GET", "PUT"], "ended at the first")

        seen = Seen()
        error = await thrown { try await reseal(seen, keeps: { _ in false }) }
        XCTAssertEqual(error as? RemoteProjectReposError, .refused(404), "no copy to seal again")

        seen = Seen()
        error = await thrown { try await reseal(seen, keys: [self.key]) }
        XCTAssertEqual(error as? RemoteProjectReposError, .missingKey(spare.kid))
        XCTAssertEqual(seen.calls.count, 0)

        // A list whose projects have no repos asks the Station nothing.
        let (bare, _, _) = try CredVectors.list()
        seen = Seen()
        try await client(seen) { _ in (404, Data()) }.resealAll(in: bare, keys: [], under: spare.kid, device: device, sign: sign)
        XCTAssertEqual(seen.calls.count, 0)
    }

    func testASaveSendsOneSignedPutOfTheSealedDocument() async throws {
        let seen = Seen()
        var signed: [Data] = []
        let station = try client(seen) { _ in (204, Data()) }
        let hash = try await station.save(projectID: project, labels: labels, key: key, genesis: genesis,
            device: device, time: time) { input in
            signed.append(input)
            return try self.sign(input)
        }

        XCTAssertEqual(seen.calls.count, 1)
        let call = try XCTUnwrap(seen.calls.first)
        let target = try Self.target(call.request)
        XCTAssertEqual(call.request.httpMethod, "PUT")
        XCTAssertEqual(target, "/api/project-repos/\(hash)?id=dev-mac&genesis=\(genesis)")
        XCTAssertEqual(call.request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-test-token")
        XCTAssertEqual(call.request.value(forHTTPHeaderField: "Astation-Device-Time"), "1798761600000")

        // The device signed the path and the body as the stub received them.
        let input = try RemoteRowsRequest.input(device: device, genesis: genesis, method: "PUT", path: target,
            body: call.body, time: time)
        XCTAssertEqual(signed, [input])
        XCTAssertNoThrow(try RemoteManagerAccessRequest.verify(
            key: PublicKeyData(alg: .p256, raw: signer.publicKey.x963Representation),
            sig: XCTUnwrap(call.request.value(forHTTPHeaderField: "Astation-Device-Signature")), input: input))

        // The body is the sealed text of the document the hash names.
        let text = try XCTUnwrap(String(data: call.body, encoding: .utf8))
        XCTAssertEqual(try fieldKid(text: text), key.kid)
        let document = try projectReposOpen(kid: key.kid, accountKey: key.k, projectId: project, text: text)
        XCTAssertEqual(hash, SHA256.hash(data: document).map { String(format: "%02x", $0) }.joined())
        let stored = try projectReposAccept(document: document, reposHash: hash, projectId: project)
        XCTAssertEqual(stored.repos, sorted)
        XCTAssertEqual(Set(stored.labels), Set(labels), "spelled as they were given")
    }

    func testAReadOpensAndAcceptsWhatASaveSent() async throws {
        let (hash, sealed) = try await saved()
        let seen = Seen()
        let station = try client(seen) { _ in (200, sealed) }
        let read = try await station.read(projectID: project, reposHash: hash, keys: [spare, key], genesis: genesis,
            device: device)
        XCTAssertEqual(read, ["github.com/agora-build/astation": "github.com/Agora-Build/Astation",
            "github.com/agora-build/atem": "github.com/agora-build/atem"])

        XCTAssertEqual(seen.calls.count, 1)
        let request = try XCTUnwrap(seen.calls.first).request
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(try Self.target(request), "/api/project-repos/\(hash)?id=dev-mac&genesis=\(genesis)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-test-token")
        XCTAssertNil(request.value(forHTTPHeaderField: "Astation-Device-Signature"), "the Station asks none of a read")
    }

    func testEachReadFailureIsItsOwnResult() async throws {
        let (hash, sealed) = try await saved()
        func read(_ status: Int, _ body: Data, project: String? = nil, hash asked: String? = nil,
            keys: [AccountKey]? = nil) async throws -> [String: String]? {
            try await client { _ in (status, body) }.read(projectID: project ?? self.project,
                reposHash: asked ?? hash, keys: keys ?? [key], genesis: genesis, device: device)
        }

        let missing = try await read(404, Data(#"{"error":"repos document not found"}"#.utf8))
        XCTAssertNil(missing, "the Station keeps no copy")

        var error = await thrown { try await read(200, sealed, project: other) }
        XCTAssertEqual(Self.core(error), "field auth_failed", "sealed for another project")

        // This project's seal around a document that names another one.
        let document = try projectReposOpen(kid: key.kid, accountKey: key.k, projectId: project,
            text: XCTUnwrap(String(data: sealed, encoding: .utf8)))
        let moved = try fieldSeal(kid: key.kid, accountKey: key.k, record: other, field: "atem-project-repos-v1",
            plain: document)
        error = await thrown { try await read(200, Data(moved.utf8), project: other) }
        XCTAssertEqual(Self.core(error), "repos wrong_project")

        error = await thrown { try await read(200, sealed, hash: String(repeating: "ab", count: 32)) }
        XCTAssertEqual(Self.core(error), "repos digest_mismatch", "not the document asked for")

        error = await thrown { try await read(200, sealed, keys: [spare]) }
        XCTAssertEqual(error as? RemoteProjectReposError, .missingKey("0123abcd"))

        let answers: [(Int, Data, RemoteProjectReposError)] = [
            (500, Data(#"{"error":"temporarily unavailable"}"#.utf8), .unavailable),
            (503, Data(#"{"error":"temporarily unavailable"}"#.utf8), .unavailable),
            (401, Data(#"{"error":"account login required"}"#.utf8), .unauthorized),
            (403, Data(#"{"error":"this login's device list doesn't name this device"}"#.utf8), .refused(403)),
            (200, Data("not a sealed text".utf8), .invalidResponse),
            (200, Data([0xff, 0xfe]), .invalidResponse),
            (200, Data(repeating: 0x41, count: RemoteProjectReposHTTP.maxSealed + 1), .invalidResponse),
            (204, Data(), .invalidResponse)
        ]
        for (status, body, expected) in answers {
            error = await thrown { try await read(status, body) }
            XCTAssertEqual(error as? RemoteProjectReposError, expected, "\(status)")
        }

        let offline = try client { _ in throw URLError(.notConnectedToInternet) }
        error = await thrown {
            try await offline.read(projectID: self.project, reposHash: hash, keys: [self.key], genesis: self.genesis,
                device: self.device)
        }
        XCTAssertEqual(error as? RemoteProjectReposError, .unavailable)

        // A hash or device id that would change the signed path is never sent.
        let seen = Seen()
        let station = try client(seen) { _ in (200, sealed) }
        for (asked, device) in [(String(repeating: "AB", count: 32), device), (hash, "dev-mac&id=dev-phone")] {
            error = await thrown {
                try await station.read(projectID: self.project, reposHash: asked, keys: [self.key],
                    genesis: self.genesis, device: device)
            }
            XCTAssertEqual(error as? RemoteChannelError, .invalidInput)
        }
        XCTAssertTrue(seen.calls.isEmpty)
    }

    func testASaveMapsTheStationsRefusals() async throws {
        let answers: [(Int, RemoteProjectReposError)] = [
            (403, .refused(403)), (413, .refused(413)), (401, .unauthorized), (500, .unavailable),
            (200, .invalidResponse)
        ]
        for (status, expected) in answers {
            let station = try client { _ in (status, Data(#"{"error":"words"}"#.utf8)) }
            let error = await thrown {
                try await station.save(projectID: self.project, labels: self.labels, key: self.key,
                    genesis: self.genesis, device: self.device, time: self.time, sign: self.sign)
            }
            XCTAssertEqual(error as? RemoteProjectReposError, expected, "\(status)")
        }
        XCTAssertThrowsError(try RemoteProjectReposHTTP(relayURL: "http://station.invalid", accessToken: { "t" }))
    }

    func testAnEmptyRepoListIsRefusedBeforeAnyCall() async throws {
        let seen = Seen()
        let station = try client(seen) { _ in (204, Data()) }
        var signatures = 0
        let error = await thrown {
            try await station.save(projectID: self.project, labels: [], key: self.key, genesis: self.genesis,
                device: self.device, time: self.time) { input in
                signatures += 1
                return try self.sign(input)
            }
        }
        XCTAssertEqual(Self.core(error), "repos malformed")
        XCTAssertEqual(signatures, 0)
        XCTAssertTrue(seen.calls.isEmpty)
    }
}
