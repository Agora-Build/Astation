import AtemClient
import Foundation

/// Signs K rotation v2's statements with this device's P-256 `auth_key`, routinely: key work never asks for Touch ID
/// or Face ID (owner decision). Only `KeyState` and `KeyGrant` requests, each over exactly the statement it holds.
@MainActor
public final class RemoteKeySigner {
    public let deviceID: String
    /// The `auth_key`'s id in the provider.
    public let keyID: String
    private let primitive: (SignRequest) throws -> Data

    /// `sign` returns a 64-byte `r‖s` signature of `input`; `finish` normalizes it to low S.
    public init(deviceID: String, keyID: String? = nil, sign: @escaping (SignRequest) throws -> Data) {
        self.deviceID = deviceID
        self.keyID = keyID ?? deviceID
        primitive = sign
    }

    /// A v2 state or grant by `signer` under its own label, the statement as `input`, no `body_json`. The e79e97c1
    /// bindings still mark `KeyState` a fresh confirmation; it is routine here.
    public nonisolated static func validate(_ request: SignRequest, keyID: String, signer: String) throws {
        guard request.keyId == keyID, request.bodyJson == nil, (1...1024).contains(request.input.count) else {
            throw RemoteChannelError.invalidInput
        }
        let named: String?
        switch request.purpose {
        case .keyState:
            guard request.label == "atem-account-state-v2" else { throw RemoteChannelError.invalidInput }
            named = try? keyStateParse(statement: request.input).signer
        case .keyGrant:
            guard request.label == "atem-grant-v2" else { throw RemoteChannelError.invalidInput }
            named = try? keyGrantParse(statement: request.input).signer
        default:
            throw RemoteChannelError.invalidInput
        }
        guard named == signer else { throw RemoteChannelError.invalidInput }
    }

    /// The item a host takes (`Keys{bad_signature}` when the signature doesn't verify under this device's key).
    public func sign(_ request: KeyStatementRequest) throws -> KeySigned {
        guard request.signer() == deviceID else { throw RemoteChannelError.invalidInput }
        let signing = request.signingRequest(keyId: keyID)
        try Self.validate(signing, keyID: keyID, signer: deviceID)
        guard signing.input == request.statementBytes() else { throw RemoteChannelError.invalidInput }
        return try request.finish(signature: primitive(signing))
    }
}
