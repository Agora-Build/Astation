import AtemClient
import AstationRemote
import Foundation

/// Sessions the owner opens from the Connections list, through Station, to listed hosts this Mac has no other
/// connection to. A session is one client id whose r9 links the hub owns as it owns direct and relay ones; each
/// link gets its own Station socket when it writes its first frame, since Station drops a socket that stays
/// silent for 10 s and a link may wait longer than that for the owner's confirmation.
@MainActor
final class StationHostSessions {
    nonisolated static let prefix = "station-"
    nonisolated static func clientID(_ host: String) -> String { prefix + host }
    nonisolated static func host(clientID: String) -> String? {
        clientID.hasPrefix(prefix) ? String(clientID.dropFirst(prefix.count)) : nil
    }

    struct Session: Equatable {
        let host: String
        let account: String
        let genesis: String
        let head: LogHead
        let openedAt: Date
        /// The route's connection id. A retry renews it, so the session client opens a fresh link.
        fileprivate(set) var generation: String
    }

    private struct Link {
        let host: String
        var socket: StationChannelSocket?
    }

    private let connector: StationHostChannels.Connector
    private let receive: (_ host: String, _ link: UUID, Data) -> Void
    private let closed: (_ host: String, _ link: UUID, _ reason: String?) -> Void
    private(set) var sessions: [String: Session] = [:]
    private var links: [UUID: Link] = [:]

    init(connector: @escaping StationHostChannels.Connector,
         receive: @escaping (_ host: String, _ link: UUID, Data) -> Void,
         closed: @escaping (_ host: String, _ link: UUID, _ reason: String?) -> Void) {
        self.connector = connector
        self.receive = receive
        self.closed = closed
    }

    @discardableResult
    func open(host: String, account: String, log: MembershipLog, now: Date = Date()) -> Session {
        if let session = sessions[host] { return session }
        let session = Session(host: host, account: account, genesis: log.genesisHash(), head: log.head(),
            openedAt: now, generation: UUID().uuidString)
        sessions[host] = session
        return session
    }

    func renew(_ host: String) -> Bool {
        guard sessions[host] != nil else { return false }
        closeLinks(host)
        sessions[host]?.generation = UUID().uuidString
        return true
    }

    /// The hosts whose sessions closed.
    @discardableResult
    func close(where shouldClose: (Session) -> Bool) -> [String] {
        let hosts = sessions.values.filter(shouldClose).map(\.host).sorted()
        for host in hosts {
            closeLinks(host)
            sessions[host] = nil
        }
        return hosts
    }

    func closeLink(_ link: UUID) {
        links.removeValue(forKey: link)?.socket?.cancel()
    }

    /// The link's queue writes one frame at a time, so a link's first frame is alone while its socket opens.
    func write(_ bytes: Data, host: String, generation: String, link: UUID, completion: @escaping (Error?) -> Void) {
        guard let session = sessions[host], session.generation == generation else {
            completion(RemoteChannelError.staleLink); return
        }
        if let existing = links[link] {
            guard let socket = existing.socket else { completion(RemoteChannelError.staleLink); return }
            socket.send(bytes, completion: completion)
            return
        }
        links[link] = Link(host: host)
        let current = { [weak self] in self?.links[link] != nil && self?.sessions[host]?.generation == generation }
        Task { [weak self] in
            do {
                guard let self else { throw RemoteChannelError.staleLink }
                let makeSocket = try await self.connector(session.genesis, current)
                guard current() else { throw RemoteChannelError.staleLink }
                let socket = StationChannelSocket(try makeSocket(host), receive: { [weak self] bytes in
                    guard self?.links[link] != nil else { return }
                    self?.receive(host, link, bytes)
                }, closed: { [weak self] reason in self?.linkFailed(link, reason: reason) })
                self.links[link]?.socket = socket
                socket.send(bytes, completion: completion)
            } catch {
                if current() { self?.linkFailed(link, reason: Self.connectFailure(error)) }
                completion(error)
            }
        }
    }

    private func linkFailed(_ link: UUID, reason: String?) {
        guard let failed = links.removeValue(forKey: link) else { return }
        failed.socket?.cancel()
        closed(failed.host, link, reason)
    }

    private func closeLinks(_ host: String) {
        for (id, link) in links where link.host == host { closeLink(id) }
    }

    static func connectFailure(_ error: Error) -> String {
        (error as? AccountLoginError)?.errorDescription
            ?? "Couldn't open a connection through Station. Check this Mac's network, then retry."
    }
}
