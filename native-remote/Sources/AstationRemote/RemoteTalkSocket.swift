import Foundation

/// The sign-in of a discussion. A locked phone can't read the saved one, so a line that drops meanwhile comes back with
/// the token it had, and its room goes on with that one.
@MainActor
final class RemoteTalkToken {
    private let read: () async throws -> String
    private var last: String?

    init(read: @escaping () async throws -> String) { self.read = read }

    func current() async throws -> String {
        do { last = try await read() } catch AccountLoginError.storage where last != nil {}
        return last ?? ""
    }
}

/// A real-time discussion's line to the Station. It comes back after a drop, for as long as the Station waits; what
/// the app says meanwhile goes along then.
@MainActor
public final class RemoteTalkSocket {
    struct Timing {
        var ping = Duration.seconds(10)
        var lost = Duration.seconds(30)
        var retry = Duration.seconds(1)
    }

    /// Nothing comes after `ended`, nor after an `error` before `started`. The app's own codes there: `lost` for a
    /// line that didn't come back, `unreachable` for one that never was there.
    public var heard: (RemoteTalkReply) -> Void = { _ in }

    private let connect: () async throws -> URLSessionWebSocketTask
    private let timing: Timing
    private var run: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var pings: Task<Void, Never>?
    private var socket: URLSessionWebSocketTask?
    private var talk: String?
    /// The Station listens: it has answered `started` or `resumed`.
    private var open = false
    private var waiting: [RemoteTalkRequest] = []
    /// The newest `room` the Station hasn't answered. It is said again after a drop.
    private var room: RemoteTalkRequest?

    public convenience init(station: RemoteRecoveryHTTP) {
        // The station's session lives as long as this does.
        self.init(connect: { try await station.talkSocket() })
    }

    init(connect: @escaping () async throws -> URLSessionWebSocketTask, timing: Timing = Timing()) {
        (self.connect, self.timing) = (connect, timing)
    }

    /// Again after `ended`, into a room.
    public func start(about: String, agent: String, chat: String, language: String, names: [String], canvas: Bool, room: RemoteTalkRequest.Room?) {
        talk = nil
        waitForStation()
        run = Task { [weak self] in
            var first = RemoteTalkRequest.start(about: about, agent: agent, chat: chat, language: language, names: names, canvas: canvas, room: room)
            while !Task.isCancelled {
                guard let self else { return }
                do { try await listen(first) } catch {
                    if Task.isCancelled { return }
                    if talk == nil { return finish(.error(Self.code(error))) }
                }
                guard !Task.isCancelled, let talk else { return }
                first = .resume(talk: talk)
                away()
                try? await Task.sleep(for: timing.retry)
            }
        }
    }

    public func send(_ request: RemoteTalkRequest) {
        guard run != nil else { return }
        let isRoom = if case .room = request { true } else { false }
        if isRoom { room = request }
        guard open, let socket else {
            if !isRoom { waiting.append(request) }
            return
        }
        write(request, to: socket)
    }

    public func stop() {
        guard run != nil else { return }
        if let socket {
            // Keeps the session until the word is out.
            write(.stop, to: socket) { [self] in
                socket.cancel(with: .normalClosure, reason: nil)
                withExtendedLifetime(self) {}
            }
        }
        socket = nil
        close()
    }

    /// Until the line drops.
    private func listen(_ first: RemoteTalkRequest) async throws {
        let socket = try await connect()
        guard !Task.isCancelled else { return socket.cancel() }
        self.socket = socket
        socket.resume()
        write(first, to: socket)
        while true {
            let message = try await socket.receive()
            guard socket === self.socket else { return }
            guard case .string(let text) = message, let reply = try? JSONDecoder().decode(RemoteTalkReply.self, from: Data(text.utf8)) else { continue }
            switch reply {
            case .started(let started):
                talk = started.talk
                listening(socket)
                if self.room == nil, case .start(_, _, _, _, _, _, let room?) = first { self.room = .room(room) }
                heard(reply)
            case .resumed: listening(socket)
            case .ended: return finish(reply)
            // It closes the socket after this one. A refused `resume` is tried again.
            case .error where !open: if talk == nil { return finish(reply) }
            case .room(let channel, let hears):
                // It may be the answer to the one before.
                if case .room(let said)? = room, said.channel == channel, said.hears == hears { room = nil }
                heard(reply)
            case .error("agora_refused"):
                room = nil
                heard(reply)
            case .error, .call, .draw: heard(reply)
            }
        }
    }

    private func listening(_ socket: URLSessionWebSocketTask) {
        deadline?.cancel()
        deadline = nil
        open = true
        // The voice AI starts in the room with the newest context.
        (waiting + [room].compactMap { $0 }).forEach { write($0, to: socket) }
        waiting = []
        // A quiet line and a dead one look the same without them.
        pings = Task { [weak self, timing] in
            let answered = Answered()
            while true {
                try? await Task.sleep(for: timing.ping)
                guard !Task.isCancelled, self != nil else { return }
                guard answered.value else { return socket.cancel() }
                answered.value = false
                socket.sendPing { error in if error == nil { answered.value = true } }
            }
        }
    }

    private func away() {
        open = false
        pings?.cancel()
        socket?.cancel()
        socket = nil
        waitForStation()
    }

    private func waitForStation() {
        guard deadline == nil else { return }
        deadline = Task { [weak self, timing] in
            try? await Task.sleep(for: timing.lost)
            guard let self, !Task.isCancelled else { return }
            finish(talk == nil ? .error("unreachable") : .ended("lost"))
        }
    }

    private func finish(_ last: RemoteTalkReply) {
        guard run != nil else { return }
        socket?.cancel()
        socket = nil
        close()
        heard(last)
    }

    private func close() {
        run?.cancel()
        pings?.cancel()
        deadline?.cancel()
        (run, pings, deadline, open, waiting, room) = (nil, nil, nil, false, [], nil)
    }

    private func write(_ request: RemoteTalkRequest, to socket: URLSessionWebSocketTask, then: @escaping @Sendable () -> Void = {}) {
        guard let data = try? JSONEncoder().encode(request) else { return }
        // Its receive says when the line is gone.
        socket.send(.string(String(decoding: data, as: UTF8.self))) { _ in then() }
    }

    /// Why there is no line, in the Station's codes.
    public nonisolated static func code(_ error: Error) -> String {
        switch error {
        case AccountLoginError.signInRequired, RemoteRecoveryTransportError.authenticationRequired: "sign_in_required"
        default: "unreachable"
        }
    }

    /// The pong comes on the session's queue.
    private final class Answered: @unchecked Sendable {
        private let lock = NSLock()
        private var answered = true
        var value: Bool {
            get { lock.withLock { answered } }
            set { lock.withLock { answered = newValue } }
        }
    }
}
