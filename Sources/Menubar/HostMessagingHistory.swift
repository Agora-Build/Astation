import AtemClient
import CryptoKit
import Foundation

struct HostMessagingObservation: Codable, Equatable {
    enum State: String, Codable {
        case advertised, unavailable
        case disabled, paused, enabled

        var label: String {
            switch self {
            case .advertised: return "Messaging advertised"
            case .unavailable: return "Messaging unavailable"
            case .disabled: return "Off"
            case .paused: return "Paused"
            case .enabled: return "On"
            }
        }

        var description: String {
            switch self {
            case .advertised: return "This session advertises host messaging. Update Atem to see its messaging setting."
            case .unavailable: return "Host messaging is unavailable on this session. Update Atem to see its messaging setting."
            case .disabled: return "Host messaging is off. To turn it on, set enabled = true in the [host_senders] section of this host's runtime.toml, then run atem runtime restart."
            case .paused: return "Host messaging is turned on. Host work is currently paused."
            case .enabled: return "Host messaging is turned on."
            }
        }
    }

    let state: State
    let observedAt: Date
}

/// One explicit review can issue one status query on this attachment.
@MainActor
final class HostMessagingStatusQuery {
    enum Phase: Equatable {
        case idle, waiting(String), failed, received(HostMessagingObservation)
    }
    private(set) var phase = Phase.idle
    private var review: UUID?
    private var timer: Task<Void, Never>?
    private let timeout: Duration

    init(timeout: Duration = .seconds(30)) { self.timeout = timeout }
    deinit { timer?.cancel() }

    func reset() {
        timer?.cancel()
        timer = nil
        phase = .idle
        review = nil
    }

    func check(review: UUID, send: () throws -> String, timedOut: @escaping () -> Void) {
        guard self.review != review else { return }
        self.review = review
        timer?.cancel()
        phase = .failed
        guard let id = try? send(), self.review == review else { return }
        phase = .waiting(id)
        timer = Task { [weak self, timeout] in
            do { try await Task.sleep(for: timeout) } catch { return }
            if self?.finish(id: id, state: nil) == true { timedOut() }
        }
    }

    @discardableResult
    func finish(id: String, state: String?, at date: Date = Date()) -> Bool {
        guard phase == .waiting(id) else { return false }
        timer?.cancel()
        timer = nil
        switch state {
        case "disabled": phase = .received(.init(state: .disabled, observedAt: date))
        case "paused": phase = .received(.init(state: .paused, observedAt: date))
        case "enabled": phase = .received(.init(state: .enabled, observedAt: date))
        default: phase = .failed
        }
        return true
    }
}

/// Display-only observations from an authenticated session.
struct HostMessagingHistory {
    let defaults: UserDefaults

    struct Scope: Hashable {
        fileprivate let preference: String

        init(station: String, issuer: String, account: String, genesis: String, host: HostInfo) {
            let parts = [station, issuer, account, genesis, host.hostId, String(host.hostTrustGen),
                         host.hostKey.raw.base64EncodedString()]
            let digest = SHA256.hash(data: Data(parts.joined(separator: "\u{0}").utf8))
            preference = "Astation.HostMessaging.Observation." + Data(digest).base64EncodedString()
        }
    }

    func last(in scope: Scope) -> HostMessagingObservation? {
        guard let data = defaults.data(forKey: scope.preference) else { return nil }
        return try? JSONDecoder().decode(HostMessagingObservation.self, from: data)
    }

    func record(_ observation: HostMessagingObservation, in scope: Scope) {
        if let previous = last(in: scope), previous == observation ||
            (previous.observedAt > observation.observedAt && previous.observedAt <= Date()) { return }
        guard let data = try? JSONEncoder().encode(observation) else { return }
        defaults.set(data, forKey: scope.preference)
    }
}
