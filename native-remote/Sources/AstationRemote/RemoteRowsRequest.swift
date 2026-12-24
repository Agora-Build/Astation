import AtemClient
import CryptoKit
import Foundation

/// The device signature the Station asks of an app's memory, skill and vault calls
/// (relay-server/README.md, "Calls from an app").
public enum RemoteRowsRequest {
    /// Astation's own label: the core has no function for it, so it is spelled here as the Station spells it.
    public static let label = "astation-rows-request-v1"
    public static let timeHeader = "Astation-Device-Time"
    public static let signatureHeader = "Astation-Device-Signature"

    private struct Body: Encodable {
        let body_sha256: String
        let device_id: String
        let genesis_hash: String
        let method: String
        let path: String
        let time: UInt64
    }

    /// `enc(["astation-rows-request-v1", jcs({body_sha256, device_id, genesis_hash, method, path, time})])`.
    /// `device` and `genesis` are the `?id=` and `?genesis=` values, `method` is upper case, `path` is the path
    /// with its query string exactly as sent, `body` is the body as sent (empty for a GET) and `time` is
    /// milliseconds since the Unix epoch.
    public static func input(device: String, genesis: String, method: String, path: String, body: Data,
        time: UInt64) throws -> Data {
        try RemoteManagerAccessRequest.input(label, Body(
            body_sha256: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(),
            device_id: device, genesis_hash: genesis, method: method, path: path, time: time))
    }

    private static let prefix = encodeFields(fields: [Data(label.utf8)])

    /// Whether `input` is a rows-request signing input, so a routine signer can refuse anything else.
    public static func isInput(_ input: Data) -> Bool {
        input.count <= 4096 && input.starts(with: prefix)
    }

    /// The two headers of a call, by name. `sign` is the routine `auth_key` signature (no owner confirmation);
    /// it is normalized to low S here.
    public static func headers(device: String, genesis: String, method: String, path: String, body: Data,
        time: UInt64, sign: (Data) throws -> Data) throws -> [String: String] {
        let signature = try RemoteP256Signature.normalize(sign(input(device: device, genesis: genesis,
            method: method, path: path, body: body, time: time)))
        return [timeHeader: String(time), signatureHeader: RemoteRecoveryKit.base64URL(signature)]
    }
}
