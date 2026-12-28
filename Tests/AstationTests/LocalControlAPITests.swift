import Foundation
import NIOHTTP1
import XCTest
@testable import Menubar

final class LocalControlAPITests: XCTestCase {
    func testKeyRequiresPrivateSameUserRegularFileAndRejectsSymlinks() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("api-token")
        try Data(String(repeating: "ab", count: 32).utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertThrowsError(try LocalAPIKey(file: file.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        XCTAssertNoThrow(try LocalAPIKey(file: file.path))
        let link = directory.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try LocalAPIKey(file: link.path))
        try Data("invalid".utf8).write(to: file)
        XCTAssertThrowsError(try LocalAPIKey(file: file.path))
    }

    func testAdmissionRequiresOneBearerAndNoBrowserOrigin() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let token = String(repeating: "ab", count: 32)
        try Data(token.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let key = try LocalAPIKey(file: file.path)
        var request = HTTPRequestHead(version: .http1_1, method: .GET, uri: "/api/v1/status")
        XCTAssertFalse(key.authorizes(request))
        request.headers.add(name: "Authorization", value: "Bearer " + token)
        XCTAssertTrue(key.authorizes(request))
        request.headers.add(name: "Origin", value: "https://example.test")
        XCTAssertFalse(key.authorizes(request))
        request.headers.remove(name: "Origin")
        request.headers.add(name: "Authorization", value: "Bearer " + token)
        XCTAssertFalse(key.authorizes(request))
    }

    @MainActor
    func testServerListensOnLoopbackAndRejectsBrowserRequests() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let token = String(repeating: "ab", count: 32)
        try Data(token.utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let server = LocalAPIServer(api: LocalControlAPI(key: try LocalAPIKey(file: file.path),
            clients: { [:] }, inbox: ApprovalInbox(), records: { [] }))
        try server.start(port: 0)
        defer { server.stop() }
        XCTAssertEqual(server.address?.ipAddress, "127.0.0.1")
        let port = try XCTUnwrap(server.address?.port)
        XCTAssertThrowsError(try LocalAPIServer(api: LocalControlAPI(key: try LocalAPIKey(file: file.path),
            clients: { [:] }, inbox: ApprovalInbox(), records: { [] })).start(port: port), "A taken port is refused")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (_, elsewhere) = try await session.data(from: XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/ws")))
        XCTAssertEqual((elsewhere as? HTTPURLResponse)?.statusCode, 404)
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port)/api/v1/status"))
        let (_, unauthorized) = try await session.data(from: url)
        XCTAssertEqual((unauthorized as? HTTPURLResponse)?.statusCode, 401)
        var request = URLRequest(url: url)
        request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        let (data, authorized) = try await session.data(for: request)
        XCTAssertEqual((authorized as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual((authorized as? HTTPURLResponse)?.value(forHTTPHeaderField: "Cache-Control"), "no-store")
        XCTAssertNil((authorized as? HTTPURLResponse)?.value(forHTTPHeaderField: "Access-Control-Allow-Origin"))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: data) as? [String: String])?["api"], "v1")
        request.setValue("http://malicious.test", forHTTPHeaderField: "Origin")
        let (_, browser) = try await session.data(for: request)
        XCTAssertEqual((browser as? HTTPURLResponse)?.statusCode, 401)
        request.setValue(nil, forHTTPHeaderField: "Origin")
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)
        let (_, wrongContentType) = try await session.data(for: request)
        XCTAssertEqual((wrongContentType as? HTTPURLResponse)?.statusCode, 415)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(repeating: 32, count: LocalControlAPI.maximumBody + 1)
        let (_, oversized) = try await session.data(for: request)
        XCTAssertEqual((oversized as? HTTPURLResponse)?.statusCode, 413)
    }
}
