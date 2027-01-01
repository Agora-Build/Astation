import Foundation

/// Why the Portal refused something about a discussion with other people, or why it is over.
public enum RemoteRoomError: Error, Equatable, Sendable {
    case signInRequired, permission
    /// With the Portal's or the Station's code.
    case refused(String)
    /// The app isn't in it any more: `ended`, `taken_out`, `lost`, or `time_limit` after the 60 minutes a room has.
    case over(String)
    case unavailable, invalidResponse

    /// In plain words, also for what the sign-in or the network says.
    public static func words(_ error: Error) -> String {
        switch error {
        case RemoteRoomError.signInRequired, AccountLoginError.signInRequired: "Sign in to Agora.Build again."
        case RemoteRoomError.permission: "Sign in to Agora.Build again. Adding people needs one more permission."
        case RemoteRoomError.refused("room_open"): "You already have a discussion with other people. End it there, or try again in 5 minutes."
        case RemoteRoomError.refused("daily_limit"): "You’ve used today’s discussions with other people. Try again tomorrow."
        case RemoteRoomError.refused("too_many_tries"): "Too many tries. Wait a minute, then try again."
        case RemoteRoomError.refused("agora_unavailable"): "Agora can’t be reached. Try again."
        case RemoteRoomError.refused("agora_refused"): "The voice AI couldn’t come along. Try again."
        case RemoteRoomError.over("lost"): "The connection to the discussion was lost."
        case RemoteRoomError.over("taken_out"): "You were taken out of the discussion."
        case RemoteRoomError.over("time_limit"): "The discussion ended after 60 minutes."
        case RemoteRoomError.over: "The discussion ended."
        case RemoteRoomError.refused, RemoteRoomError.invalidResponse: "Agora.Build couldn’t do it. Try again."
        default: "Agora.Build can’t be reached. Try again."
        }
    }

    /// The same about a session without an agent.
    public static func inSession(_ error: Error) -> String {
        switch error {
        case RemoteRoomError.permission: "Sign in to Agora.Build again. Sessions need one more permission."
        case RemoteRoomError.refused("room_open"): "You already have a session or a discussion with other people. End it there, or try again in 5 minutes."
        case RemoteRoomError.refused("daily_limit"): "You’ve used today’s sessions. Try again tomorrow."
        case RemoteRoomError.over("lost"): "The connection to the session was lost."
        case RemoteRoomError.over("taken_out"): "You were taken out of the session."
        case RemoteRoomError.over("time_limit"): "The session ended after 60 minutes."
        case RemoteRoomError.over, RemoteRoomError.refused("ended"): "The session ended."
        case RemoteRoomError.refused("link_off"): "This link doesn’t work any more. Ask for a new one."
        case RemoteRoomError.refused("full"): "The session is full. Up to 8 people can be in it."
        case RemoteRoomError.refused("name"): "Choose another name."
        default: words(error)
        }
    }
}

/// The Portal's requests for a discussion with other people, for its owner or for a guest. No repo, host or agent name
/// goes there.
public struct RemoteRoomHTTP: Sendable {
    public struct Made: Decodable, Equatable, Sendable {
        public let id: String
        public let link: String
    }

    /// The account's open one, wherever it was started.
    public struct Open: Decodable, Equatable, Sendable {
        public let id: String
        public let voiceAI: Bool
        /// How many are in it.
        public let people: Int
    }

    public struct Entry: Decodable, Equatable, Sendable {
        public struct Me: Decodable, Equatable, Sendable {
            public let uid: UInt32
            /// Only a new one, once this device is in.
            public let token: String?
            /// When the new one ends, in milliseconds.
            public let expiresAt: Int64?
        }
        public struct Person: Decodable, Equatable, Sendable {
            public enum Role: String, Decodable, Sendable { case owner, guest }
            public let uid: UInt32
            public let name: String
            public let role: Role
            /// A guest who wants the voice AI to hear them.
            public internal(set) var asks: Bool?
        }
        /// This device's login at Agora's Signaling, where the canvas is.
        public struct Live: Decodable, Equatable, Sendable {
            public let channel: String
            public let key: String
            /// Only a new one, once this device is in.
            public let token: String?
            /// The uid of the owner's device that keeps the canvas. Nil while none is in.
            public let keeper: UInt32?
        }
        public let id: String
        public let lease: String
        public let epoch: Int
        public let appId: String
        public let channel: String
        public let me: Me
        public internal(set) var people: [Person]
        /// Without it, there is one.
        public let voiceAI: Bool?
        /// The uid of the voice AI, whomever it hears.
        public let voice: UInt32?
        /// Whom it hears. Nil while nobody is named, or while it is away.
        public internal(set) var hears: UInt32?
        public let linkOn: Bool?
        /// Everybody draws on one canvas.
        public let canvas: Bool?
        public let live: Live?
    }

    /// The voice AI's login.
    public struct Voice: Decodable, Equatable, Sendable {
        public struct Login: Decodable, Equatable, Sendable {
            public let uid: UInt32
            public let hears: UInt32?
            /// Nil when it hears nobody.
            public let token: String?
            /// In milliseconds.
            public let expiresAt: Int64?
        }
        public let epoch: Int
        public let appId: String
        public let channel: String
        public let voice: Login
    }

    /// Who asks. A guest never shows the account, whose sign-in may end before the session does.
    private enum Pass: Sendable { case owner(@Sendable () async throws -> String), guest(String), nobody }

    private static let refusals: Set = ["room_open", "daily_limit", "too_many_tries", "agora_unavailable",
        "link_off", "ended", "full", "name"]
    private let origin: String
    private let http: AccountOIDCHTTP
    private let pass: Pass

    public init(origin: String, http: AccountOIDCHTTP = AccountURLSessionHTTP(),
                accessToken: @escaping @Sendable () async throws -> String) throws {
        try self.init(origin, http, .owner(accessToken))
    }

    /// For somebody who has only a link.
    public init(guestAt origin: String, http: AccountOIDCHTTP = AccountURLSessionHTTP()) throws { try self.init(origin, http, .nobody) }

    private init(_ origin: String, _ http: AccountOIDCHTTP, _ pass: Pass) throws {
        _ = try AccountOIDCConfiguration.endpoint(origin)
        (self.origin, self.http, self.pass) = (origin, http, pass)
    }

    public func create(voiceAI: Bool) async throws -> Made { try await read("POST", "", ["voiceAI": voiceAI]) }

    public func open() async throws -> Open? {
        struct Answer: Decodable { let room: Open? }
        let answer: Answer = try await read("GET", "")
        return answer.room
    }

    public func enter(_ id: String) async throws -> Entry { try valid(await read("POST", "/\(id)/enter")) }

    /// In with a link, and the requests from then on. The guest's token is only in memory.
    func join(_ token: String, name: String) async throws -> (RemoteRoomHTTP, Entry) {
        struct Guest: Decodable { let guestToken: String }
        let data = try await send("POST", "/join", ["token": token, "name": name])
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data), let guest = try? JSONDecoder().decode(Guest.self, from: data) else { throw RemoteRoomError.invalidResponse }
        return (try .init(origin, http, .guest(guest.guestToken)), try valid(entry))
    }

    /// The voice AI hears this person from now on, or is gone. The same again only gives a new token.
    public func voice(_ id: String, hears uid: UInt32?) async throws -> Voice { try await read("POST", "/\(id)/voice", ["hears": uid.map { Int($0) as Any } ?? NSNull()]) }

    /// A guest wants the voice AI to hear them, or doesn't any more. From the owner only the latter.
    public func setAsks(_ id: String, uid: UInt32, _ asks: Bool) async throws { _ = try await send("PUT", "/\(id)/people/\(uid)", ["asks": asks]) }

    /// Switched on, it makes a new link, and the old one stops working.
    public func setLink(_ id: String, on: Bool) async throws -> String? {
        struct Answer: Decodable { let link: String? }
        let answer: Answer = try await read("PUT", "/\(id)/link", ["on": on])
        return on ? answer.link : nil
    }

    /// The new link, since the old one would let them in again.
    public func takeOut(_ id: String, uid: UInt32) async throws -> String? {
        struct Answer: Decodable { let link: String? }
        let answer: Answer = try await read("DELETE", "/\(id)/people/\(uid)")
        return answer.link
    }

    /// Whether everybody draws on the canvas. The canvas itself never goes there.
    public func setCanvas(_ id: String, on: Bool) async throws { _ = try await send("PUT", "/\(id)/canvas", ["on": on]) }

    /// `renew` asks for new tokens, whether the Portal gave some before or not.
    public func beat(_ id: String, lease: String, epoch: Int, renew: Bool = false) async throws -> Entry {
        try valid(await read("POST", "/\(id)/beat", ["lease": lease, "epoch": epoch].merging(renew ? ["renew": true] : [:]) { $1 }))
    }

    /// Only this device.
    public func leave(_ id: String, lease: String) async throws { _ = try await send("POST", "/\(id)/leave", ["lease": lease]) }

    /// For everybody, also when it is over already.
    public func end(_ id: String) async throws {
        do { _ = try await send("POST", "/\(id)/end", [:]) } catch RemoteRoomError.over {}
    }

    private func valid(_ entry: Entry) throws -> Entry {
        guard entry.people.contains(where: { $0.uid == entry.me.uid }), entry.people.allSatisfy({ $0.uid > 0 }), entry.voice != 0,
              !entry.appId.isEmpty, !entry.channel.isEmpty else { throw RemoteRoomError.invalidResponse }
        return entry
    }

    private func read<T: Decodable>(_ method: String, _ path: String, _ body: [String: Any] = [:]) async throws -> T {
        let data = try await send(method, path, body)
        do { return try JSONDecoder().decode(T.self, from: data) } catch { throw RemoteRoomError.invalidResponse }
    }

    private func send(_ method: String, _ path: String, _ body: [String: Any]) async throws -> Data {
        guard let url = URL(string: origin + "/api/v1/stoa/discussions" + path) else { throw RemoteRoomError.invalidResponse }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if ["POST", "PUT"].contains(method) {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch pass {
        case .owner(let accessToken): request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        case .guest(let token): request.setValue(token, forHTTPHeaderField: "X-Stoa-Guest")
        case .nobody: break
        }
        let (data, status) = try await http.send(request)
        if (200..<300).contains(status) { return data }
        let said = try? JSONSerialization.jsonObject(with: data) as? [String: Any], code = said?["code"] as? String
        switch (status, code) {
        case (410, _): throw RemoteRoomError.over(said?["reason"] as? String == "time_limit" ? "time_limit" : code ?? "ended")
        case (_, let code?) where Self.refusals.contains(code): throw RemoteRoomError.refused(code)
        // Somebody who has left.
        case (422, _): throw RemoteRoomError.refused("not_there")
        case (401, _), (403, _):
            switch pass {
            case .owner: throw status == 401 ? RemoteRoomError.signInRequired : .permission
            case .guest: throw RemoteRoomError.over("lost")
            case .nobody: throw RemoteRoomError.unavailable
            }
        default: throw RemoteRoomError.unavailable
        }
    }
}
