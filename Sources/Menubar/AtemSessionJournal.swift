import AstationRemote
import Foundation

struct AtemSessionRequestRecord: Codable, Equatable {
    let requestId: String
    let target: AtemSessionTarget
    let kind: String
    let digest: String
    var approvalID: String?
    /// Sent through the local control API, whose client has the text.
    var isAPI: Bool?
    var receipt: AtemSessionReceipt?
    var refusal: AtemSessionRefusal?

    var canEvict: Bool {
        receipt.map { $0.state.final } ?? (refusal != nil)
    }
}

struct AtemSessionRefusal: Codable, Equatable {
    let code: String
    var controller: AtemSessionController?
    /// The host's own words.
    var detail: String?
    var valid: Bool {
        AtemSessionWire.diagnosticErrorCode(code) != "unknown_error" && controller?.valid != false && (detail?.utf8.count ?? 0) <= 512
    }
}

struct AtemSessionHostFence: Codable, Equatable {
    let account: String
    let device: String
    var trust: UInt64
    var runtimeEpoch: UInt64?
    var runtimeGeneration: String?
}

/// Client recovery metadata contains no prompt, terminal bytes, credentials,
/// or authority. Only the authenticated host can supply a receipt outcome.
final class AtemSessionJournal {
    struct Snapshot: Codable, Equatable {
        var version = 3
        var requests: [AtemSessionRequestRecord] = []
        var hosts: [AtemSessionHostFence] = []
    }

    private(set) var snapshot: Snapshot
    private(set) var loadFailed = false
    private let persist: (Snapshot) throws -> Void

    init(load: () throws -> Snapshot = { Snapshot() }, save: @escaping (Snapshot) throws -> Void = { _ in }) {
        self.persist = save
        do {
            let loaded = try load()
            guard loaded.version == 3, loaded.requests.count <= 4096, loaded.hosts.count <= 128,
                  Set(loaded.requests.map(\.requestId)).count == loaded.requests.count,
                  loaded.requests.allSatisfy({ AtemSessionWire.uuid($0.requestId) && $0.target.valid
                      && $0.digest.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
                      && AtemSessionWire.submissionKinds.contains($0.kind) && $0.receipt?.valid != false && $0.refusal?.valid != false
                      && ($0.kind == "approval" ? $0.approvalID.map(AtemSessionWire.uuid) == true : $0.approvalID == nil)
                      && ($0.receipt == nil || ($0.receipt?.target == $0.target && $0.receipt?.request_id == $0.requestId && $0.receipt?.kind == $0.kind)) }),
                  Set(loaded.hosts.map { $0.account + "\u{0}" + $0.device }).count == loaded.hosts.count,
                  loaded.hosts.allSatisfy({ AtemSessionWire.opaque($0.account) && AtemSessionWire.opaque($0.device)
                      && $0.trust <= AtemSessionWire.maximumCounter
                      && ($0.runtimeEpoch == nil) == ($0.runtimeGeneration == nil)
                      && $0.runtimeEpoch.map { $0 <= AtemSessionWire.maximumCounter } != false
                      && $0.runtimeGeneration.map(AtemSessionWire.uuid) != false }) else { throw AtemSessionJSON.Invalid.json }
            snapshot = loaded
        } catch { snapshot = Snapshot(); loadFailed = true }
    }

    func update(_ mutation: (inout Snapshot) throws -> Void) throws {
        guard !loadFailed else { throw AtemSessionJSON.Invalid.json }
        var next = snapshot
        try mutation(&next)
        guard next.hosts.count <= 128 else { throw AtemSessionJSON.Invalid.limit }
        // Definitive refusals need no recovery; unresolved work must survive
        // both count and byte pressure, including across a restart.
        var bytes = try JSONEncoder().encode(next).count
        while next.requests.count > 4096 || bytes > 4_194_304 {
            guard let index = next.requests.firstIndex(where: \.canEvict) else {
                throw AtemSessionJSON.Invalid.limit
            }
            bytes -= try JSONEncoder().encode(next.requests[index]).count + 1
            next.requests.remove(at: index)
        }
        do { try persist(next) }
        catch {
            // Rename may have succeeded before a directory fsync failed. Stop
            // further writes until reload so an older in-memory fence cannot win.
            loadFailed = true
            throw error
        }
        snapshot = next
    }
}
