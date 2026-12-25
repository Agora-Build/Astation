import AtemClient
import Foundation

/// What Station says of one of the account's devices. To show only: Station isn't trusted for identity, so nothing
/// may key on it or check it.
public struct RemoteStationDevice: Equatable, Sendable {
    public let name: String?
    public let online: Bool
    /// Unix seconds.
    public let lastSeen: Int?
}

/// Registration proves ownership of this Station room. The returned data account
/// selects where to publish genesis; manager authority comes from the signed list.
@MainActor
enum RemoteManagerRegistration {
    /// Station can replay connected hosts as soon as it promotes the room owner.
    /// Only unwrapped Station control frames can advance account registration.
    static func controlFrame(_ raw: String) throws -> [String: Any]? {
        guard raw.utf8.count <= 262_144 else { throw RemoteRecoveryTransportError.invalidResponse }
        let bytes = Data(raw.utf8)
        let wrapper = try RawFields.read(bytes)
        if wrapper.string("atem_id") != nil, wrapper.string("connection_id") != nil {
            let keys = Set(wrapper.values.keys)
            if keys == ["atem_id", "connection_id", "payload"] { return nil }
            if keys == ["atem_id", "connection_id", "relay_event"],
               let event = wrapper.string("relay_event"), ["connected", "disconnected"].contains(event) { return nil }
        }
        guard wrapper.values["atem_id"] == nil, wrapper.values["connection_id"] == nil,
              let fields = try JSONSerialization.jsonObject(with: Data(try canonicalJson(json: raw).utf8)) as? [String: Any]
        else { throw RemoteRecoveryTransportError.invalidResponse }
        return fields
    }

    /// Station's word on the account's devices, by device ID.
    static func accountDevices(_ devices: [[String: Any]]) -> [String: RemoteStationDevice] {
        var known: [String: RemoteStationDevice] = [:]
        for device in devices.prefix(256) {
            guard let id = device["astation_id"] as? String else { continue }
            let name = (device["label"] as? String).flatMap {
                displayNameCheck(input: $0.trimmingCharacters(in: .whitespacesAndNewlines)).displayName
            }
            known[id] = RemoteStationDevice(name: name, online: device["online"] as? Bool == true,
                lastSeen: device["last_seen_at"] as? Int)
        }
        return known
    }

    static func run(identity: RemoteAppleDeviceIdentity, label: String, requireInitialEncryptionOff: Bool = false,
        token: () async throws -> String, check: () throws -> Void, hostFrame: (String) throws -> Void = { _ in },
        accountDevices: ([String: RemoteStationDevice]) -> Void = { _ in },
        receive: () async throws -> String, send: (String) async throws -> Void) async throws -> String {
        let deviceID = identity.publicIdentity.deviceID
        let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...128).contains(label.utf8.count) else { throw RemoteChannelError.invalidInput }

        func frame(_ type: String) async throws -> [String: Any] {
            while true {
                try check()
                let raw = try await receive()
                try check()
                guard let fields = try controlFrame(raw) else { try hostFrame(raw); continue }
                let received = fields["type"] as? String
                // Station announces room encryption after relayAuth, before the registration acknowledgment.
                // Bootstrap reads the registered account's encryption state separately below.
                if type == "relayAck", received == "relayEncryptionState" { continue }
                guard received == type else { throw RemoteRecoveryTransportError.invalidResponse }
                return fields
            }
        }
        let challenge = try await frame("relayAuthChallenge")
        guard challenge["protocol"] as? String == "relay-auth-1", let nonce = challenge["challenge"] as? String else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        let proof = try identity.stationRoomProof(challenge: nonce)
        try await send(RemoteEnrollmentCoding.json(["type": "relayAuth", "astation_id": deviceID,
            "public_key": identity.publicIdentity.authKey.raw.map { String(format: "%02x", $0) }.joined(),
            "signature": proof]))
        let result = try await frame("relayAuthResult")
        guard let status = result["status"] as? String, ["registered", "verified"].contains(status) else {
            throw RemoteRecoveryTransportError.registrationRequired
        }
        let access = try await token()
        try check()
        guard (1...16_384).contains(access.utf8.count), access.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else {
            throw RemoteRecoveryTransportError.authenticationRequired
        }
        try await send(RemoteEnrollmentCoding.json(["type": "relayRegisterAccount", "sso_access_token": access, "label": label]))
        let ack = try await frame("relayAck")
        guard ack["for"] as? String == "relayRegisterAccount", let ok = ack["ok"] as? NSNumber,
              CFGetTypeID(ok) == CFBooleanGetTypeID(), ok.boolValue else {
            throw RemoteRecoveryTransportError.registrationRequired
        }
        let state = try await frame("relayAccountState")
        guard let devices = state["devices"] as? [[String: Any]] else { throw RemoteRecoveryTransportError.invalidResponse }
        let mine = devices.filter { $0["astation_id"] as? String == deviceID }
        guard mine.count == 1, let account = mine[0]["data_account"] as? String, RemoteRecoveryKit.validID(account) else {
            throw RemoteRecoveryTransportError.invalidResponse
        }
        if requireInitialEncryptionOff {
            try await send(#"{"type":"relayEncryptionGet"}"#)
            let encryption = try await frame("relayEncryptionState")
            guard encryption["data_account"] as? String == account, encryption["mode"] as? String == "off",
                  encryption["kid"] is NSNull else { throw RemotePhonePairingError.accountKeysRequired }
        }
        accountDevices(Self.accountDevices(devices))
        return account
    }
}
