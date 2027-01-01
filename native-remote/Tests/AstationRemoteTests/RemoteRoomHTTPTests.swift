import Foundation
import XCTest
@testable import AstationRemote

private actor RoomTestHTTP: AccountOIDCHTTP {
    private var calls: [URLRequest] = []
    private var answers: [(String, Int)] = []
    func say(_ body: String, _ status: Int = 200) { answers.append((body, status)) }
    func requests() -> [URLRequest] { calls }
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        calls.append(request)
        let answer = answers.removeFirst()
        return (Data(answer.0.utf8), answer.1)
    }
}

/// The room contract's requests and answers.
final class RemoteRoomHTTPTests: XCTestCase {
    private static let entry = #"{"id":"d1","lease":"l1","epoch":3,"appId":"app","channel":"c3","linkOn":true,"owner":1201,"endsAt":1798680000000,"voice":1203,"hears":1201,"me":{"uid":1201,"token":"007a","expiresAt":1798680000000},"people":[{"uid":1201,"name":"Lee","role":"owner"},{"uid":1301,"name":"Tom","role":"guest","asks":true}]}"#

    private func portal(_ http: RoomTestHTTP) throws -> RemoteRoomHTTP {
        try RemoteRoomHTTP(origin: "https://portal.example", http: http) { "portal-access" }
    }

    func testTheOwnersRequests() async throws {
        let http = RoomTestHTTP(), api = try portal(http)
        await http.say(#"{"id":"d1","link":"https://portal.example/stoa/j/a","linkOn":true}"#, 201)
        let made = try await api.create(voiceAI: true)
        XCTAssertEqual(made, .init(id: "d1", link: "https://portal.example/stoa/j/a"))
        await http.say(Self.entry)
        let entry = try await api.enter("d1")
        XCTAssertEqual([entry.epoch, Int(entry.me.uid)], [3, 1201])
        XCTAssertEqual(entry.people.last, .init(uid: 1301, name: "Tom", role: .guest, asks: true))
        XCTAssertEqual([entry.voice, entry.hears], [1203, 1201])
        XCTAssertNil(entry.voiceAI, "without it, there is one")
        await http.say(#"{"epoch":3,"appId":"app","channel":"c3","voice":{"uid":1203,"hears":1301,"token":"007v","expiresAt":1798680000000}}"#)
        let voice = try await api.voice("d1", hears: 1301)
        XCTAssertEqual(voice, .init(epoch: 3, appId: "app", channel: "c3", voice: .init(uid: 1203, hears: 1301, token: "007v", expiresAt: 1_798_680_000_000)))
        await http.say(#"{"link":"https://portal.example/stoa/j/b","linkOn":true}"#)
        let on = try await api.setLink("d1", on: true)
        XCTAssertEqual(on, "https://portal.example/stoa/j/b")
        await http.say(#"{"link":null,"linkOn":false}"#)
        let off = try await api.setLink("d1", on: false)
        XCTAssertNil(off)
        await http.say(#"{"epoch":4,"link":"https://portal.example/stoa/j/c"}"#)
        let new = try await api.takeOut("d1", uid: 1301)
        XCTAssertEqual(new, "https://portal.example/stoa/j/c")
        await http.say(Self.entry.replacingOccurrences(of: #""token":"007a","expiresAt":1798680000000"#, with: #""x":1"#))
        let beaten = try await api.beat("d1", lease: "l1", epoch: 3)
        XCTAssertNil(beaten.me.token, "the old one is still good")
        XCTAssertNil(beaten.live)
        await http.say("", 204)
        try await api.setCanvas("d1", on: true)
        await http.say(Self.entry.replacingOccurrences(of: #""me":"#, with: #""canvas":true,"live":{"channel":"s3","key":"k","token":"007s","expiresAt":1798680000000,"keeper":1201},"me":"#))
        let drawing = try await api.beat("d1", lease: "l1", epoch: 3)
        XCTAssertEqual(drawing.canvas, true)
        XCTAssertEqual(drawing.live, .init(channel: "s3", key: "k", token: "007s", keeper: 1201))
        await http.say(#"{"epoch":3,"appId":"app","channel":"c3","voice":{"uid":1203,"hears":null}}"#)
        let gone = try await api.voice("d1", hears: nil)
        XCTAssertNil(gone.voice.token)
        await http.say("", 204)
        try await api.setAsks("d1", uid: 1301, false)
        await http.say("", 204)
        try await api.end("d1")

        let calls = await http.requests(), path = "https://portal.example/api/v1/stoa/discussions"
        XCTAssertEqual(calls.map { "\($0.httpMethod!) \($0.url!.absoluteString.dropFirst(path.count))" }, ["POST ", "POST /d1/enter", "POST /d1/voice", "PUT /d1/link",
            "PUT /d1/link", "DELETE /d1/people/1301", "POST /d1/beat", "PUT /d1/canvas", "POST /d1/beat", "POST /d1/voice", "PUT /d1/people/1301", "POST /d1/end"])
        XCTAssertTrue(calls.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer portal-access" })
        let bodies = calls.map { $0.httpBody.map { String(decoding: $0, as: UTF8.self) } }
        XCTAssertEqual(try JSONSerialization.jsonObject(with: calls[0].httpBody!) as? NSDictionary, ["voiceAI": true])
        XCTAssertEqual([bodies[2], bodies[9], bodies[10]], [#"{"hears":1301}"#, #"{"hears":null}"#, #"{"asks":false}"#])
        XCTAssertEqual(bodies[3], #"{"on":true}"#)
        XCTAssertNil(bodies[5])
        XCTAssertEqual(bodies[7], #"{"on":true}"#)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: calls[6].httpBody!) as? NSDictionary, ["lease": "l1", "epoch": 3])
    }

    func testASessionWithoutAVoiceAIAndWithoutTheOwnersDevice() async throws {
        let http = RoomTestHTTP(), api = try portal(http)
        await http.say(Self.entry.replacingOccurrences(of: #""voice":1203,"hears":1201,"#, with: "")
            .replacingOccurrences(of: #""me":"#, with: #""voiceAI":false,"canvas":true,"live":{"channel":"s3","key":"k","token":"007s","expiresAt":1798680000000,"keeper":null},"me":"#))
        let entry = try await api.enter("d1")
        XCTAssertEqual(entry.voiceAI, false)
        XCTAssertEqual([entry.voice, entry.hears], [nil, nil])
        XCTAssertEqual(entry.live, .init(channel: "s3", key: "k", token: "007s", keeper: nil))
    }

    func testTheAccountsOpenOne() async throws {
        let http = RoomTestHTTP(), api = try portal(http)
        await http.say(#"{"room":{"id":"d1","voiceAI":false,"linkOn":true,"canvas":true,"createdAt":1798680000000,"people":3}}"#)
        let open = try await api.open()
        XCTAssertEqual(open, .init(id: "d1", voiceAI: false, people: 3))
        await http.say(#"{"room":null}"#)
        let none = try await api.open()
        XCTAssertNil(none)
        await http.say("", 204)
        try await api.leave("d1", lease: "l1")
        let calls = await http.requests()
        XCTAssertEqual(calls.map { "\($0.httpMethod!) \($0.url!.absoluteString)" }, ["GET https://portal.example/api/v1/stoa/discussions", "GET https://portal.example/api/v1/stoa/discussions",
            "POST https://portal.example/api/v1/stoa/discussions/d1/leave"])
        XCTAssertNil(calls[0].httpBody)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: calls[2].httpBody!) as? NSDictionary, ["lease": "l1"])
    }

    func testRefusalsInPlainWords() async throws {
        let http = RoomTestHTTP(), api = try portal(http)
        for (body, status, refusal, words) in [
            (#"{"error":"A sentence.","code":"room_open","id":"d0"}"#, 409, .refused("room_open"), "You already have a discussion with other people. End it there, or try again in 5 minutes."),
            (#"{"error":"A sentence.","code":"daily_limit"}"#, 429, .refused("daily_limit"), "You’ve used today’s discussions with other people. Try again tomorrow."),
            (#"{"error":"A sentence.","code":"too_many_tries"}"#, 429, .refused("too_many_tries"), "Too many tries. Wait a minute, then try again."),
            (#"{"error":"A sentence.","code":"agora_unavailable"}"#, 503, .refused("agora_unavailable"), "Agora can’t be reached. Try again."),
            (#"{"error":"A sentence.","code":"nobody"}"#, 422, .refused("not_there"), "Agora.Build couldn’t do it. Try again."),
            (#"{"error":"A sentence.","code":"unauthorized"}"#, 401, .signInRequired, "Sign in to Agora.Build again."),
            (#"{"error":"A sentence.","code":"insufficient_scope"}"#, 403, .permission, "Sign in to Agora.Build again. Adding people needs one more permission."),
            (#"{"error":"A sentence.","code":"ended"}"#, 410, .over("ended"), "The discussion ended."),
            (#"{"error":"A sentence.","code":"ended","reason":"owner_left"}"#, 410, .over("ended"), "The discussion ended."),
            (#"{"error":"A sentence.","code":"ended","reason":"ended_by_owner"}"#, 410, .over("ended"), "The discussion ended."),
            (#"{"error":"A sentence.","code":"ended","reason":"time_limit"}"#, 410, .over("time_limit"), "The discussion ended after 60 minutes."),
            (#"{"error":"A sentence.","code":"taken_out"}"#, 410, .over("taken_out"), "You were taken out of the discussion."),
            (#"{"error":"A sentence.","code":"lost"}"#, 410, .over("lost"), "The connection to the discussion was lost."),
            ("<html>", 502, .unavailable, "Agora.Build can’t be reached. Try again."),
            (#"{"id":"d1"}"#, 200, .invalidResponse, "Agora.Build couldn’t do it. Try again.")
        ] as [(String, Int, RemoteRoomError, String)] {
            await http.say(body, status)
            do { _ = try await api.create(voiceAI: true); XCTFail(body) } catch {
                XCTAssertEqual(error as? RemoteRoomError, refusal)
                XCTAssertEqual(RemoteRoomError.words(error), words)
            }
        }
        // One that is over already has ended.
        await http.say(#"{"error":"A sentence.","code":"ended"}"#, 410)
        try await api.end("d1")
        XCTAssertEqual(RemoteRoomError.words(AccountLoginError.unavailable), "Agora.Build can’t be reached. Try again.")
        XCTAssertEqual(RemoteRoomError.words(AccountLoginError.signInRequired), "Sign in to Agora.Build again.")
    }

    func testAnEntryWithoutMeOrWithoutAUidIsRefused() async throws {
        let http = RoomTestHTTP(), api = try portal(http)
        for body in [Self.entry.replacingOccurrences(of: #""me":{"uid":1201"#, with: #""me":{"uid":1202"#),
                     Self.entry.replacingOccurrences(of: #""voice":1203"#, with: #""voice":0"#), Self.entry.replacingOccurrences(of: "c3", with: "")] {
            await http.say(body)
            do { _ = try await api.enter("d1"); XCTFail(body) } catch { XCTAssertEqual(error as? RemoteRoomError, .invalidResponse) }
        }
    }
}
