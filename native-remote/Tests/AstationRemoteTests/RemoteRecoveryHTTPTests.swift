import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

final class RecoveryHTTPStub: URLProtocol, @unchecked Sendable {
    typealias Handler = (URLRequest) throws -> (Int, Data)
    static let lock = NSLock()
    static var handlers: [String: Handler] = [:]
    static var removed: Set<String> = []
    static func install(host: String, handler: @escaping Handler) {
        lock.lock(); defer { lock.unlock() }
        handlers[host] = handler
        removed.remove(host)
    }
    static func remove(host: String) {
        lock.lock(); defer { lock.unlock() }
        handlers.removeValue(forKey: host)
        removed.insert(host)
    }
    /// A test serves a loopback manager room itself.
    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host != "127.0.0.1" || request.url?.path != "/ws"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock()
        let handler = Self.handlers[request.url!.host!], ended = Self.removed.contains(request.url!.host!)
        Self.lock.unlock()
        do {
            // A background request that outlives its test isn't the running test's failure.
            if ended { throw URLError(.cannotConnectToHost) }
            let (status, data) = try XCTUnwrap(handler)(request)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status,
                httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

final class RemoteRecoveryHTTPTests: XCTestCase {
    private let genesis = String(repeating: "ab", count: 32)

    func testOnlySelectedStationExplicitBooleanEnablesMessagingEnrollment() async throws {
        for (fields, expected) in [
            (#""api":"atem-remote","host_messaging_enrollment":true"#, true),
            (#""api":"atem-remote","host_messaging_enrollment":false"#, false),
            (#""api":"atem-remote""#, false),
            (#""api":"another-api","host_messaging_enrollment":true"#, false),
            (#""api":"atem-remote","host_messaging_enrollment":1"#, false)
        ] {
            let (http, host) = try transport { request in
                XCTAssertEqual(request.url?.path, "/api/remote/v1/capabilities")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-account-token")
                return (200, Data(("{" + fields + "}").utf8))
            }
            defer { RecoveryHTTPStub.remove(host: host) }
            let offersEnrollment = try await http.offersHostMessagingEnrollment()
            XCTAssertEqual(offersEnrollment, expected)
        }
    }

    func testListBindingAcceptsOnlyTheStationsExactReply() async throws {
        let replies: [(String, RemoteStationListBinding)] = [
            (#"{"binding":"bound","version":3}"#, .bound(version: 3)),
            (#"{"binding":"other_account","version":4}"#, .otherAccount(version: 4)),
            (#"{"binding":"unbound","version":9007199254740991}"#, .unbound(version: 9_007_199_254_740_991)),
            (#"{"binding":"never_bound","version":null}"#, .neverBound),
            (#"{"binding":"not_required","version":null}"#, .notRequired),
            (#"{"binding":"unavailable","version":null}"#, .unavailable),
            (#"{"binding":"bound_elsewhere","version":null}"#, .unknown),
            (#"{"binding":"bound_elsewhere","version":7}"#, .unknown)
        ]
        for (body, expected) in replies {
            let (http, host) = try transport { [genesis] request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/binding")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-account-token")
                return (200, Data(body.utf8))
            }
            defer { RecoveryHTTPStub.remove(host: host) }
            let binding = try await http.listBinding(genesisHash: genesis)
            XCTAssertEqual(binding, expected, body)
        }
        let malformed = [
            #"{"binding":"bound","version":null}"#, #"{"binding":"never_bound","version":1}"#,
            #"{"binding":"bound","version":0}"#, #"{"binding":"bound","version":true}"#,
            #"{"binding":"bound","version":"1"}"#, #"{"binding":"bound","version":-1}"#,
            #"{"binding":"bound","version":1.5}"#, #"{"binding":"bound","version":9007199254740992}"#,
            #"{"binding":"bound"}"#, #"{"binding":"bound","version":1,"account":"ab0"}"#,
            #"{"binding":null,"version":null}"#, #"["bound"]"#
        ]
        for body in malformed {
            let (http, host) = try transport { _ in (200, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.listBinding(genesisHash: genesis); XCTFail("accepted " + body) } catch {}
        }
        for (status, body, expected) in [
            (404, #"{"error":{"code":"recovery_record_not_found"}}"#, RemoteRecoveryTransportError.recordNotFound),
            (503, #"{"error":{"code":"list_binding_unavailable"}}"#, .unavailable),
            (401, #"{"error":{"code":"account_login_required"}}"#, .authenticationRequired)
        ] {
            let (http, host) = try transport { _ in (status, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.listBinding(genesisHash: genesis); XCTFail("accepted HTTP \(status)") }
            catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, expected) }
        }
        let (http, host) = try transport { _ in XCTFail("an invalid list reached the Station"); return (500, Data()) }
        defer { RecoveryHTTPStub.remove(host: host) }
        do { _ = try await http.listBinding(genesisHash: genesis.uppercased()); XCTFail("accepted an invalid list") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .invalidInput) }
    }

    func testHostPresenceReadsTheListsConnectedHostsWithTheAccountSession() async throws {
        let replies: [(String, Set<String>, Set<String>)] = [
            (#"{"connected":[],"copies":[]}"#, [], []),
            (#"{"connected":["Genie-0fed436-b744b8c3"],"copies":["Genie-0fed436-b744b8c3"]}"#, ["Genie-0fed436-b744b8c3"],
             ["Genie-0fed436-b744b8c3"]),
            (#"{"connected":[],"copies":["Genie-0fed436-b744b8c3"]}"#, [], ["Genie-0fed436-b744b8c3"]),
            (#"{"connected":["Brents-Stati-491a943f","Genie-0fed436-b744b8c3","genie-preview"],"copies":[]}"#,
             ["Brents-Stati-491a943f", "Genie-0fed436-b744b8c3", "genie-preview"], []),
            (#"{"connected":["A","B","a"],"copies":["A","B","a"]}"#, ["A", "B", "a"], ["A", "B", "a"])
        ]
        for (body, connected, copies) in replies {
            let (http, host) = try transport { [genesis] request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.path, "/api/remote/v1/hosts/presence")
                XCTAssertEqual(request.url?.query, "genesis=\(genesis)")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-account-token")
                XCTAssertNil(request.httpBody)
                return (200, Data(body.utf8))
            }
            defer { RecoveryHTTPStub.remove(host: host) }
            let presence = try await http.hostPresence(genesisHash: genesis)
            XCTAssertEqual(presence.connected, connected, body)
            XCTAssertEqual(presence.copies, copies, body)
        }
    }

    func testHostPresenceRefusesAnyOtherBody() async throws {
        let long = String(repeating: "a", count: 129)
        let lists = [#"["b","a"]"#, #"["a","a"]"#, #"["B","a","A"]"#, #"["a",1]"#, "[null]", #"[""]"#, #"[["a"]]"#,
            #""a""#, "null", "{}", "[\"\(long)\"]"]
        let malformed = lists.map { #"{"connected":\#($0),"copies":[]}"# } + lists.map { #"{"connected":[],"copies":\#($0)}"# } + [
            #"{"connected":[]}"#, #"{"copies":[]}"#, #"{"connected":[],"copies":[],"live":[]}"#,
            #"{"connected":["a"],"connected":["b"],"copies":[]}"#, #"{}"#, #"[]"#, #"["a"]"#, ""
        ]
        for body in malformed {
            let (http, host) = try transport { _ in (200, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.hostPresence(genesisHash: genesis); XCTFail("accepted " + body) } catch {}
        }
    }

    func testHostPresenceThrowsOnEveryRefusal() async throws {
        let cases: [(Int, String, RemoteRecoveryTransportError)] = [
            (404, #"{"error":{"code":"recovery_record_not_found"}}"#, .recordNotFound),
            (404, #"{"error":{"code":"not_found"}}"#, .unavailable),
            (401, #"{"error":{"code":"account_login_required"}}"#, .authenticationRequired),
            (403, #"{"error":{"code":"wrong_account"}}"#, .accessDenied),
            (403, #"{"error":{"code":"insufficient_scope"}}"#, .permissionRequired),
            (429, #"{"error":{"code":"rate_limited"}}"#, .unavailable),
            (503, #"{"error":{"code":"draining"}}"#, .unavailable),
            (500, "{}", .unavailable),
            (204, "", .unavailable),
            (302, #"{"connected":[]}"#, .unavailable)
        ]
        for (status, body, expected) in cases {
            let (http, host) = try transport { _ in (status, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.hostPresence(genesisHash: genesis); XCTFail("accepted HTTP \(status)") }
            catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, expected, "HTTP \(status)") }
        }
        let (http, host) = try transport { _ in XCTFail("an invalid list reached the Station"); return (500, Data()) }
        defer { RecoveryHTTPStub.remove(host: host) }
        for invalid in [genesis.uppercased(), "", String(genesis.dropLast())] {
            do { _ = try await http.hostPresence(genesisHash: invalid); XCTFail("accepted an invalid list") }
            catch { XCTAssertEqual(error as? RemoteChannelError, .invalidInput) }
        }
    }

    func testAskingTheAISendsWhatItNeedsAndWaits() async throws {
        let (http, host) = try transport { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/remote/v1/message-ai")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-account-token")
            XCTAssertEqual(request.timeoutInterval, 30)
            return (200, Data(#"{"text":"Yes, open it."}"#.utf8))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        let ask = RemoteAIAsk(.explain, "Shall I open the pull request?", language: "en-US", before: [.init(.person, "Is it done?")],
            asked: [.init(question: "What ran?", answer: "The tests.")], question: "Do I have to do anything?")
        let text = try await http.askAI(ask)
        XCTAssertEqual(text, "Yes, open it.")
        XCTAssertEqual(try canonicalJson(json: String(decoding: JSONEncoder().encode(ask), as: UTF8.self)),
            #"{"action":"explain","asked":[{"answer":"The tests.","question":"What ran?"}],"before":[{"from":"person","text":"Is it done?"}],"language":"en-US","message":"Shall I open the pull request?","question":"Do I have to do anything?"}"#)
    }

    func testATaskIsCheckedWithinTenSeconds() async throws {
        var answer = ""
        let (http, host) = try transport { request in
            XCTAssertEqual(request.url?.path, "/api/remote/v1/message-ai")
            XCTAssertEqual(request.timeoutInterval, 10)
            return (200, Data(answer.utf8))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        for (text, expected) in [
            (#"{"verdict":"pass"}"#, RemoteTaskCheck(.pass)), (#"{"verdict":"chat"}"#, RemoteTaskCheck(.chat)),
            (#"{"verdict":"goal","question":"What should get better?"}"#, RemoteTaskCheck(.goal, question: "What should get better?")),
            (#"{"verdict":"result","question":"A fix?","texts":["Report it.","Fix it."]}"#, RemoteTaskCheck(.result, question: "A fix?", texts: ["Report it.", "Fix it."]))
        ] {
            answer = text
            let check = try await http.checkTask("Look into it", language: "en-US")
            XCTAssertEqual(check, expected)
        }
        XCTAssertEqual(try canonicalJson(json: String(decoding: JSONEncoder().encode(RemoteAIAsk(.check, "Look into it", language: "en-US")), as: UTF8.self)),
            #"{"action":"check","language":"en-US","message":"Look into it"}"#)
        // One that repeats.
        answer = #"{"verdict":"once","question":"What should each run do?"}"#
        let once = try await http.checkTask("Fix the login test", language: "en-US", everyHours: 4)
        XCTAssertEqual(once, RemoteTaskCheck(.once, question: "What should each run do?"))
        XCTAssertEqual(try canonicalJson(json: String(decoding: JSONEncoder().encode(RemoteAIAsk(.check, "Fix it", language: "en-US", everyHours: 4)), as: UTF8.self)),
            #"{"action":"check","every_hours":4,"language":"en-US","message":"Fix it"}"#)
        answer = #"{"verdict":"unsafe"}"#
        do { _ = try await http.checkTask("Look into it", language: "en-US"); XCTFail("an answer no app knows") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .invalidResponse) }
    }

    func testAskingTheAIPassesOnTheStationsReason() async throws {
        for (status, body, code) in [
            (503, #"{"error":{"code":"ai_not_set_up"}}"#, "ai_not_set_up"),
            (429, #"{"error":{"code":"ai_daily_limit"}}"#, "ai_daily_limit"),
            (429, "Too Many Requests! Wait for 3s", "unavailable"),
            (404, "", "unavailable")
        ] {
            let (http, host) = try transport { _ in (status, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.askAI(RemoteAIAsk(.explain, "Shall I?", language: "en-US")); XCTFail("accepted HTTP \(status)") }
            catch { XCTAssertEqual(error as? RemoteStationRefusal, RemoteStationRefusal(code: code)) }
        }
        for (status, body, expected) in [
            (401, #"{"error":{"code":"account_login_required"}}"#, RemoteRecoveryTransportError.authenticationRequired),
            (200, #"{"text":""}"#, .invalidResponse)
        ] {
            let (http, host) = try transport { _ in (status, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.askAI(RemoteAIAsk(.explain, "Shall I?", language: "en-US")); XCTFail("accepted HTTP \(status)") }
            catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, expected) }
        }
    }

    private func transport(handler: @escaping RecoveryHTTPStub.Handler) throws -> (RemoteRecoveryHTTP, String) {
        let host = "recovery-" + UUID().uuidString.lowercased() + ".example"
        RecoveryHTTPStub.install(host: host, handler: handler)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RecoveryHTTPStub.self]
        return (try RemoteRecoveryHTTP(relayURL: "https://" + host, configuration: config, accessToken: { "test-account-token" }), host)
    }

    static func requestBody(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody ?? Data()
        if data.isEmpty, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count >= 0 else { throw try XCTUnwrap(stream.streamError) }
                if count == 0 { break }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testVerifierChallengeUsesExistingExactOriginAccountAuthorizationAndStrictCorrelation() async throws {
        let hash = genesis, expected = LogHead(seq: 3, hash: genesis)
        let (http, host) = try transport { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(hash)/verifier-reports")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-account-token")
            let body = try Self.requestBody(request)
            XCTAssertEqual(Set(body.keys), ["challenge", "expected"])
            let challenge = try XCTUnwrap(body["challenge"] as? [String: Any])
            XCTAssertEqual(challenge["origin"] as? String, "https://" + request.url!.host!)
            return (200, try JSONSerialization.data(withJSONObject: ["challenge": challenge,
                "expected": body["expected"]!, "reports": []]))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        let challenge = try verifierReportChallenge(signer: "member:phone", slot: "ios", origin: "https://" + host,
            connection: 1, issuedAt: 1, expiresAt: 30_001)
        let result = try await http.submitVerifierChallenge(genesisHash: hash, challengeJSON: challenge, expected: expected)
        XCTAssertEqual(result.challengeJSON, challenge)
        XCTAssertTrue(result.reports.isEmpty)
        let foreign = try verifierReportChallenge(signer: "member:phone", slot: "ios", origin: "https://other.example",
            connection: 1, issuedAt: 1, expiresAt: 30_001)
        do { _ = try await http.submitVerifierChallenge(genesisHash: hash, challengeJSON: foreign, expected: expected); XCTFail("sent a foreign-origin challenge") }
        catch { XCTAssertEqual(error as? RemoteChannelError, .invalidInput) }
    }

    func testVerifierMailboxRejectsChangedChallengeHeadUnknownFieldsDuplicatesAndResponseLimits() throws {
        let challenge = try verifierReportChallenge(signer: "member:phone", slot: "ios", origin: "https://station.example",
            connection: 1, issuedAt: 1, expiresAt: 30_001)
        let good = "{\"challenge\":\(challenge),\"expected\":{\"seq\":3,\"hash\":\"\(genesis)\"},\"reports\":[]}"
        let expected = LogHead(seq: 3, hash: genesis)
        XCTAssertNoThrow(try RemoteVerifierReportMailbox.decode(Data(good.utf8), challengeJSON: challenge, expected: expected))
        for bad in [
            good.replacingOccurrences(of: "\"seq\":3", with: "\"seq\":2"),
            good.replacingOccurrences(of: "\"connection\":1", with: "\"connection\":2"),
            good.replacingOccurrences(of: "\"reports\":[]", with: "\"reports\":[{},{},{},{},{}]"),
            good.replacingOccurrences(of: "\"reports\":[]", with: "\"reports\":null"),
            good.replacingOccurrences(of: "\"reports\":[]", with: "\"reports\":[],\"reports\":[]"),
            good.replacingOccurrences(of: "\"reports\":[]", with: "\"reports\":[],\"extra\":false"),
            "{\"challenge\":null,\"expected\":{\"seq\":3,\"hash\":\"\(genesis)\"},\"reports\":[]}",
            "{\"challenge\":\"invalid\",\"expected\":{\"seq\":3,\"hash\":\"\(genesis)\"},\"reports\":[]}",
            String(repeating: " ", count: 262_145)
        ] {
            XCTAssertThrowsError(try RemoteVerifierReportMailbox.decode(Data(bad.utf8), challengeJSON: challenge, expected: expected))
        }
    }

    func testControlStatusBindsTheAccountHeadAndExactOrderedRecordIDs() async throws {
        let ids = (0..<3).map { _ in UUID().uuidString.lowercased() }, hash = genesis
        let (http, host) = try transport { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(hash)/control/status")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-account-token")
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { throw try XCTUnwrap(stream.streamError) }
                    if count == 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
            }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(body["record_ids"] as? [String], ids)
            let rows = zip(ids, ["unknown", "awaiting_application", "effects_reported"]).map { ["record_id": $0, "state": $1] }
            return (200, try JSONSerialization.data(withJSONObject: ["head": body["expected"]!, "records": rows]))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        let result = try await http.controlStatus(genesisHash: genesis, recordIDs: ids, expected: LogHead(seq: 5, hash: genesis))
        XCTAssertEqual(result, [ids[0]: .unknown, ids[1]: .awaitingApplication, ids[2]: .effectsReported])
    }

    func testMalformedControlStatusCannotConfirmApplication() async throws {
        let id = UUID().uuidString.lowercased(), hash = genesis
        let good = "{\"head\":{\"seq\":5,\"hash\":\"\(hash)\"},\"records\":[{\"record_id\":\"\(id)\",\"state\":\"effects_reported\"}]}"
        for bad in [
            good.replacingOccurrences(of: "\"seq\":5", with: "\"seq\":4"),
            good.replacingOccurrences(of: hash, with: String(repeating: "cd", count: 32)),
            good.replacingOccurrences(of: id, with: UUID().uuidString.lowercased()),
            good.replacingOccurrences(of: "effects_reported", with: "applied"),
            good.replacingOccurrences(of: "\"state\":", with: "\"state\":null,\"state\":"),
            good.replacingOccurrences(of: "\"records\":[", with: "\"extra\":null,\"records\":["),
            "{\"head\":{\"seq\":5,\"hash\":\"\(hash)\"},\"records\":[]}"
        ] {
            let (http, host) = try transport { _ in (200, Data(bad.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.controlStatus(genesisHash: hash, recordIDs: [id], expected: LogHead(seq: 5, hash: hash)); XCTFail("accepted malformed status") }
            catch {}
        }
        let (http, host) = try transport { _ in XCTFail("invalid selector requested an account token/HTTP request"); return (200, Data()) }
        defer { RecoveryHTTPStub.remove(host: host) }
        for ids in [[], [id, id], ["not-a-record-id"], (0..<65).map { _ in UUID().uuidString.lowercased() }] {
            do { _ = try await http.controlStatus(genesisHash: hash, recordIDs: ids, expected: LogHead(seq: 5, hash: hash)); XCTFail("accepted invalid selector") }
            catch {}
        }
    }

    func testLogRequestHasBoundedSelectorAndAccountAuthentication() async throws {
        let genesis = self.genesis
        let (http, host) = try transport { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/api/remote/v1/logs/\(genesis)/entries")
            XCTAssertEqual(request.url?.query, "after=4")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-account-token")
            return (200, Data("{\"head\":{\"seq\":4,\"hash\":\"\(genesis)\"},\"entries\":[],\"more\":false}".utf8))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        let page = try await http.entries(genesisHash: genesis, after: 4)
        XCTAssertEqual(page.head, LogHead(seq: 4, hash: genesis))
        XCTAssertFalse(page.more)
    }

    func testMalformedPagesUnsafeNumbersAndOversizedResponsesAreRefused() async throws {
        for body in [
            "{\"head\":{\"seq\":true,\"hash\":\"\(genesis)\"},\"entries\":[]}",
            "{\"head\":{\"seq\":9007199254740992,\"hash\":\"\(genesis)\"},\"entries\":[]}",
            "{\"head\":{\"seq\":0,\"hash\":\"\(genesis)\"},\"entries\":[],\"more\":1}",
            "{\"head\":{\"seq\":0,\"seq\":1,\"hash\":\"\(genesis)\"},\"entries\":[]}",
            String(repeating: " ", count: 262_145)
        ] {
            let (http, host) = try transport { _ in (200, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.entries(genesisHash: genesis, after: 0); XCTFail("accepted malformed page") }
            catch {}
        }
    }

    func testRedirectAndUnauthorizedRepliesCannotBecomeRecoveryData() async throws {
        for status in [301, 302, 307, 308, 401, 403, 500] {
            let (http, host) = try transport { _ in (status, Data("{}".utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.entries(genesisHash: genesis, after: 0); XCTFail("accepted HTTP \(status)") }
            catch {}
        }
    }

    func testForbiddenRepliesDistinguishRegistrationScopeAndAccountAccess() async throws {
        let cases: [(String, String)] = [
            ("recovery_creator_not_registered", RemoteRecoveryTransportError.registrationRequired.localizedDescription),
            ("insufficient_scope", RemoteRecoveryTransportError.permissionRequired.localizedDescription),
            ("wrong_account", RemoteRecoveryTransportError.accessDenied.localizedDescription)
        ]
        for (code, message) in cases {
            let (http, host) = try transport { _ in (403, Data("{\"error\":{\"code\":\"\(code)\"}}".utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.entries(genesisHash: genesis, after: 0); XCTFail("accepted forbidden response") }
            catch { XCTAssertEqual(error.localizedDescription, message) }
        }
        let (http, host) = try transport { _ in (403, Data(repeating: 0x20, count: 16_385)) }
        defer { RecoveryHTTPStub.remove(host: host) }
        do { _ = try await http.entries(genesisHash: genesis, after: 0); XCTFail("accepted oversized refusal") }
        catch { XCTAssertEqual(error.localizedDescription, RemoteRecoveryTransportError.invalidResponse.localizedDescription) }
    }

    func testARefusedNewListSaysWhyAndAnyOtherConflictCarriesTheStationsList() async throws {
        let request = AppendRequest(entryJson: "{}", entryHash: genesis, expected: LogHead(seq: 0, hash: String(repeating: "0", count: 64)))
        func append(_ body: String) async throws -> RemoteRecoveryAppendReply {
            let (http, host) = try transport { _ in (409, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            return try await http.append(genesisHash: genesis, request: request)
        }
        for (code, message) in [
            ("account_has_device_list",
             "You already use Astation on another device. Restore this Mac with your Recovery Kit."),
            ("device_list_ended", "This device list has ended. Set up this Mac again.")
        ] {
            do { _ = try await append("{\"error\":{\"code\":\"\(code)\"}}"); XCTFail("accepted \(code)") }
            catch { XCTAssertEqual(error.localizedDescription, message) }
        }
        do { _ = try await append(#"{"error":{"code":"other"}}"#); XCTFail("accepted another refusal") }
        catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, .invalidResponse) }
        guard case .conflict(let page) = try await append("{\"head\":{\"seq\":1,\"hash\":\"\(genesis)\"},\"entries\":[],\"more\":false}")
        else { return XCTFail("a conflict wasn't read") }
        XCTAssertEqual(page.head.hash, genesis)
    }

    func testInsecureOriginsAreRefusedBeforeTokenProviderCanRun() {
        for url in ["http://relay.example", "ws://relay.example", "https://user@relay.example", "https://relay.example?token=x"] {
            XCTAssertThrowsError(try RemoteRecoveryHTTP(relayURL: url, accessToken: {
                XCTFail("an insecure or malformed origin requested a token")
                return "not-sent"
            }))
        }
    }

    func testMissingSecurityRecordIsDistinctFromAnOutageOrAnUnknownRoute() async throws {
        let cases: [(Int, String, RemoteRecoveryTransportError)] = [
            (404, #"{"error":{"code":"recovery_record_not_found"}}"#, .recordNotFound),
            (404, #"{"error":{"code":"not_found"}}"#, .unavailable),
            (404, "<html>Not Found</html>", .unavailable),
            (503, #"{"error":{"code":"recovery_record_not_found"}}"#, .unavailable),
            (401, #"{"error":{"code":"recovery_record_not_found"}}"#, .authenticationRequired)
        ]
        for (status, body, expected) in cases {
            let (http, host) = try transport { _ in (status, Data(body.utf8)) }
            defer { RecoveryHTTPStub.remove(host: host) }
            do { _ = try await http.entries(genesisHash: genesis, after: 0); XCTFail("accepted HTTP \(status)") }
            catch { XCTAssertEqual(error as? RemoteRecoveryTransportError, expected) }
        }
    }

    func testProbeUsesOneEscapedHostComponentAndReturnsOnlyBoundedStrictJSON() async throws {
        let (http, host) = try transport { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.url!.absoluteString.hasSuffix("/probes/%68%6F%73%74%3A%61"))
            return (200, Data(#"{"ch":"atem-ch1","op":"accept"}"#.utf8))
        }
        defer { RecoveryHTTPStub.remove(host: host) }
        let reply = try await http.hostAccept(genesisHash: genesis, hostID: "host:a", initFrame: Data("{}".utf8))
        XCTAssertFalse(reply.isEmpty)
    }
}
