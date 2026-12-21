import Foundation

struct Example: Decodable {
    let `case`: String
    let raw: String
    let host_trust_gen: UInt64?
}
struct CommitExamples: Decodable { let valid: [Example]; let invalid: [Example] }
struct Vectors: Decodable { let verify_commit: CommitExamples }
let path = CommandLine.arguments[1]
let examples = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: URL(fileURLWithPath: path))).verify_commit
var checked = 0
func require(_ condition: Bool, _ message: String) {
    if !condition { FileHandle.standardError.write(Data((message + "\n").utf8)); exit(1) }
    checked += 1
}
for example in examples.valid {
    let result = try verifyCommitHostTrustGen(messageJson: example.raw)
    require(result == example.host_trust_gen, example.case)
}
for example in examples.invalid {
    do {
        _ = try verifyCommitHostTrustGen(messageJson: example.raw)
        fatalError("accepted invalid example: \(example.case)")
    } catch AtemError.Invalid(let code, _) {
        require(["malformed", "absent", "out_of_range"].contains(code), "typed error \(example.case): \(code)")
    }
}
let negatives: [(String, String)] = [
    (#"{"type":"other","data":{"host_trust_gen":3}}"#, "not_verify_commit"),
    (#"{"type":"verifyCommit","data":{"host_trust_gen":-0}}"#, "out_of_range"),
    (#"{"type":"verifyCommit","data":{"host_trust_gen":3},"data":{"host_trust_gen":4}}"#, "malformed"),
    (#"{"type":"verifyCommit","data":{"host_trust_gen":true}}"#, "out_of_range"),
    (#"{"type":"verifyCommit","data":{"host_trust_gen":3}} trailing"#, "malformed")
]
for (raw, expected) in negatives {
    do {
        _ = try verifyCommitHostTrustGen(messageJson: raw)
        fatalError("accepted negative: \(raw)")
    } catch AtemError.Invalid(let code, _) {
        require(code == expected, "expected \(expected), got \(code)")
    }
}
require(try verifyCommitHostTrustGen(messageJson: #"{"type":"verifyCommit","data":{"host_trust_gen":1}}"#) == 1, "minimum")
require(try canonicalJson(json: #"{"z":3,"a":"test"}"#) == #"{"a":"test","z":3}"#, "canonical JSON through built core")
let routeData = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2]))
let route = try JSONSerialization.jsonObject(with: routeData) as! [String: Any]
func json(_ object: Any) throws -> String {
    String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
}
func refuses(_ label: String, _ operation: () throws -> Void) {
    do {
        try operation()
        fatalError("accepted invalid station route: \(label)")
    } catch { checked += 1 }
}
let routeToken = route["test_session_token"] as! String
let routeRequest = try json(route["request"]!)
// until the #303 pin: the packaged vector's offer carries relay_only: true
let routeOffer = try stationRouteOffer(requestJson: routeRequest, relayUrl: "HTTPS://STATION-DEV.AGORA.BUILD/",
    relayOnly: true, sessionToken: routeToken)
require(try JSONSerialization.jsonObject(with: Data(routeOffer.utf8)) as! NSDictionary == route["offer"] as! NSDictionary,
    "independent route offer vector and origin normalization")
let routeAccepted = try json(route["accepted"]!)
require(try stationRouteVerifyAccepted(offerJson: routeOffer, acceptedJson: routeAccepted, sessionToken: routeToken) == 8,
    "independent durable route acknowledgment vector")
refuses("wrong session") {
    _ = try stationRouteVerifyAccepted(offerJson: routeOffer, acceptedJson: routeAccepted, sessionToken: "different-test-session")
}
let acceptedProof = (((route["accepted"] as! [String: Any])["data"] as! [String: Any])["accepted"] as! [String: Any])["proof"] as! String
require(routeAccepted.contains(acceptedProof), "acknowledgment proof present")
refuses("tampered acknowledgment") {
    _ = try stationRouteVerifyAccepted(offerJson: routeOffer,
        acceptedJson: routeAccepted.replacingOccurrences(of: acceptedProof, with: String(repeating: "A", count: 43)),
        sessionToken: routeToken)
}
let newerOffer = try stationRouteOffer(requestJson: routeRequest.replacingOccurrences(
    of: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee", with: "bbbbbbbb-bbbb-4ccc-8ddd-eeeeeeeeeeee"),
    relayUrl: "https://station-dev.agora.build", relayOnly: true, sessionToken: routeToken)
refuses("stale pending offer") {
    _ = try stationRouteVerifyAccepted(offerJson: newerOffer, acceptedJson: routeAccepted, sessionToken: routeToken)
}
for invalidOrigin in ["https://user:password@station.example", "https://station.example/path",
                      "https://station.example?query=1", "http://station.example", "wss://station.example"] {
    refuses("unsafe relay origin") {
        _ = try stationRouteOffer(requestJson: routeRequest, relayUrl: invalidOrigin,
            relayOnly: true, sessionToken: routeToken)
    }
}
for malformed in [routeRequest.replacingOccurrences(of: "\"v\":1", with: "\"v\":2"),
                  routeRequest.replacingOccurrences(of: "\"route_revision\":7", with: "\"route_revision\":9007199254740992"),
                  routeRequest.replacingOccurrences(of: "\"op\":\"request\"", with: "\"op\":\"request\",\"op\":\"request\"")] {
    refuses("malformed route request") {
        _ = try stationRouteOffer(requestJson: malformed, relayUrl: "https://station-dev.agora.build",
            relayOnly: true, sessionToken: routeToken)
    }
}
print("PASS: \(checked) Swift consumer checks through the pinned production static library; pairing and independent station-route vectors included")
