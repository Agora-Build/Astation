import AstationRemote
import Foundation

// JSON message protocol for communication between Atem and Astation
enum AstationMessage: Codable {
    static func decodePacket(_ data: Data) throws -> AstationMessage {
        let root = try AtemSessionJSON.validatePacket(data)
        let decoder = JSONDecoder()
        decoder.userInfo[AtemSessionJSON.rawRootKey] = root
        decoder.userInfo[AtemSessionJSON.rawSizeKey] = data.count
        if root["type"]?.string == "verifyCommit" {
            // Read the original integer token before JSONDecoder can accept 3.0 or 3e0.
            guard let generation = try? RemotePairingCommit.hostTrustGeneration(originalJSON: data) else {
                return .invalidVerifyCommit
            }
            decoder.userInfo[AtemVerifyCommit.generationKey] = generation
        }
        if root["type"]?.string == "verifyReveal" {
            // No v1 downgrade: validate required keys and their original encoding first.
            guard (try? RemotePairingReveal(originalJSON: data)) != nil else { return .invalidVerifyReveal }
        }
        return try decoder.decode(Self.self, from: data)
    }

    case statusUpdate(status: String, data: [String: String])

    case terminal(RemoteTerminalMessage)
    case session(AtemSessionMessage)
    case agentChat(AgentChatWire)

    case verifyCommit(AtemVerifyCommit)
    // Local decode outcome only; never an additional wire message type.
    case invalidVerifyCommit
    case invalidVerifyReveal
    case verifyKeys(AtemVerifyKeys)
    case verifyReveal(AtemVerifyReveal)
    case deviceVerified(AtemDeviceVerified)
    case verifyAbort(reason: String)
    case custodyUnlockRequest(AtemCustodyUnlockRequest)
    case custodyUnlockGrant(AtemCustodyLink.Grant)
    case custodyUnlockDenied(AtemCustodyLink.Denied)

    var isPrivateAgentTraffic: Bool {
        switch self {
        case .terminal, .session, .agentChat: return true
        default: return false
        }
    }

    /// Pairing and link management use the outer socket. An agent's traffic goes in a channel only.
    var outerSocketMessage: Self? {
        isPrivateAgentTraffic ? nil : self
    }

    // Custom encoding/decoding to handle the enum cases
    private enum CodingKeys: String, CodingKey {
        case type
        case data
    }
    
    private enum MessageType: String, Codable {
        case statusUpdate
        case terminal
        case session
        case agentChat
        case verifyCommit, verifyKeys, verifyReveal, deviceVerified, verifyAbort
        case unlockRequest, unlockGrant, unlockDenied
    }
    
    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        
        switch self {
        case .statusUpdate(let status, let data):
            try container.encode(MessageType.statusUpdate, forKey: .type)
            var dataContainer = container.nestedContainer(keyedBy: StatusUpdateKeys.self, forKey: .data)
            try dataContainer.encode(status, forKey: .status)
            try dataContainer.encode(data, forKey: .data)
            
        case .terminal(let message):
            try container.encode(MessageType.terminal, forKey: .type)
            try container.encode(message, forKey: .data)

        case .session(let message):
            try message.validate()
            try container.encode(MessageType.session, forKey: .type)
            try container.encode(message, forKey: .data)

        case .agentChat(let message):
            try container.encode(MessageType.agentChat, forKey: .type)
            try container.encode(message, forKey: .data)

        case .verifyCommit(let value):
            try container.encode(MessageType.verifyCommit, forKey: .type)
            try container.encode(value, forKey: .data)
        case .invalidVerifyCommit:
            try container.encode(MessageType.verifyAbort, forKey: .type)
            try container.encode(["reason": "Invalid verification generation; upgrade Atem and retry"], forKey: .data)
        case .invalidVerifyReveal:
            try container.encode(MessageType.verifyAbort, forKey: .type)
            try container.encode(["reason": "Invalid host verification keys; upgrade Atem and retry"], forKey: .data)
        case .verifyKeys(let value):
            try container.encode(MessageType.verifyKeys, forKey: .type)
            try container.encode(value, forKey: .data)
        case .verifyReveal(let value):
            try container.encode(MessageType.verifyReveal, forKey: .type)
            try container.encode(value, forKey: .data)
        case .deviceVerified(let value):
            try container.encode(MessageType.deviceVerified, forKey: .type)
            try container.encode(value, forKey: .data)
        case .verifyAbort(let reason):
            try container.encode(MessageType.verifyAbort, forKey: .type)
            var dc = container.nestedContainer(keyedBy: EncryptionKeys.self, forKey: .data)
            try dc.encode(reason, forKey: .reason)

        case .custodyUnlockRequest(let value):
            try container.encode(MessageType.unlockRequest, forKey: .type)
            var dc = container.nestedContainer(keyedBy: AtemCustodyLink.AnyKey.self, forKey: .data)
            try dc.encode(value.request, forKey: .init("request"))
            try dc.encode(value.signature, forKey: .init("signature"))
            try dc.encode(value.unlockID, forKey: .init("unlock_id"))
        case .custodyUnlockGrant(let value):
            try container.encode(MessageType.unlockGrant, forKey: .type)
            try container.encode(value, forKey: .data)
        case .custodyUnlockDenied(let value):
            try container.encode(MessageType.unlockDenied, forKey: .type)
            try container.encode(value, forKey: .data)
        }
    }

    private enum EncryptionKeys: String, CodingKey {
        case reason
    }
    
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(MessageType.self, forKey: .type)
        
        switch type {
        case .statusUpdate:
            let dataContainer = try container.nestedContainer(keyedBy: StatusUpdateKeys.self, forKey: .data)
            let status = try dataContainer.decode(String.self, forKey: .status)
            let data = try dataContainer.decode([String: String].self, forKey: .data)
            self = .statusUpdate(status: status, data: data)
            
        case .terminal:
            self = .terminal(try container.decode(RemoteTerminalMessage.self, forKey: .data))

        case .session:
            let message = try container.decode(AtemSessionMessage.self, forKey: .data)
            try message.validate()
            self = .session(message)

        case .agentChat:
            var message = try container.decode(AgentChatWire.self, forKey: .data)
            if let root = decoder.userInfo[AtemSessionJSON.rawRootKey] as? AtemSessionJSON {
                message.recovered = root["data"]?["after_message_id"] != nil
            }
            message.wireBytes = decoder.userInfo[AtemSessionJSON.rawSizeKey] as? Int ?? 0
            if message.op == "error", let code = message.code {
                // Chat lifecycle notices have no code; admission errors do.
                try AtemSessionWire.check(!code.isEmpty && code.utf8.count <= 128)
            }
            self = .agentChat(message)

        case .verifyCommit:
            self = .verifyCommit(try container.decode(AtemVerifyCommit.self, forKey: .data))
        case .verifyKeys:
            self = .verifyKeys(try container.decode(AtemVerifyKeys.self, forKey: .data))
        case .verifyReveal:
            self = .verifyReveal(try container.decode(AtemVerifyReveal.self, forKey: .data))
        case .deviceVerified:
            self = .deviceVerified(try container.decode(AtemDeviceVerified.self, forKey: .data))
        case .verifyAbort:
            let dc = try container.nestedContainer(keyedBy: EncryptionKeys.self, forKey: .data)
            self = .verifyAbort(reason: try dc.decode(String.self, forKey: .reason))

        case .unlockRequest:
            self = .custodyUnlockRequest(try AtemCustodyLink.request(container, key: .data))
        case .unlockGrant:
            self = .custodyUnlockGrant(try container.decode(AtemCustodyLink.Grant.self, forKey: .data))
        case .unlockDenied:
            self = .custodyUnlockDenied(try container.decode(AtemCustodyLink.Denied.self, forKey: .data))
        }
    }
}

// MARK: - Nested CodingKeys for different message types

private enum StatusUpdateKeys: String, CodingKey {
    case status, data
}

// MARK: - Convenience constructors

extension AstationMessage {
    /// Create an auth message (uses statusUpdate internally for simplicity)
    static func auth(info: [String: String]) -> AstationMessage {
        return .statusUpdate(status: "auth", data: info)
    }

    /// Create an error message
    static func error(message: String) -> AstationMessage {
        return .statusUpdate(status: "error", data: ["message": message])
    }
}

/// One Atem session as the Agents window shows it.
struct AtemAgentInfo: Identifiable {
    let id: String
    let name: String
    /// "Claude Code", "Codex", or the provider name Atem reported.
    let kind: String
    /// Atem's activity: ready, working, waiting or unknown. It says nothing about the process.
    let activity: String
    /// Atem's session state. Every state but running shows as Stopped.
    let processState: String
    /// The model as people read it, when Atem reports one.
    let model: String?
    /// The group it runs in, when it has one.
    let groupID: String?
    /// Its newest message's preview.
    let lastMessage: String?

    init(session: AtemSessionDescriptor) {
        id = session.session_id
        kind = session.provider == "claude" ? "Claude Code" : session.provider == "codex" ? "Codex" : session.provider
        name = session.cwd_label.isEmpty ? kind : session.cwd_label
        activity = session.activity
        processState = session.state
        model = session.model.map(AgentAuthText.modelLabel)
        groupID = session.group_id
        lastMessage = session.last_message.flatMap { message in
            let (ran, rest) = TerminalText.split(message.preview)
            if rest.isEmpty { return ran.last.map { "\($0.kind.rawValue): \($0.text)" } }
            return message.role == "user" ? rest : CanvasBlocks.preview(rest)
        }
    }

    var isRunning: Bool { processState == "running" }
    var isWaiting: Bool { isRunning && activity == "waiting" }
    /// "Claude Code · Opus 5.5"
    var detail: String { [kind, model].compactMap { $0 }.joined(separator: " · ") }

    /// The same words as the phones.
    var activityLabel: String {
        guard isRunning else { return "Stopped" }
        return ["ready": "Ready", "working": "Working", "waiting": "Waiting"][activity] ?? "Unknown"
    }
}
