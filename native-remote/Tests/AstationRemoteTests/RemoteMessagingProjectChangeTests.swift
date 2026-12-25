import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
final class RemoteMessagingProjectChangeTests: XCTestCase {
    private func fields(_ action: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(action.utf8)) as? [String: Any])
    }

    func testAProjectIsSavedWholeAndMessagingNeedsEveryHostsKeyOnTheList() throws {
        let f = try ControlPublicationFixture(), peer = Curve25519.Signing.PrivateKey(), stamp = f.clock.wallMs
        try f.addHost()
        try f.append(["action": "add_host", "host": ["host_id": "peer", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(peer.publicKey.rawRepresentation)]]])
        var project = ProjectInfo(id: "6f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b", name: "Site", address: "site",
            hosts: ["host", "peer"], messaging: false, reposHash: nil)
        let quiet = try RemoteMessagingProjectChange.set(project).action(in: f.log, signedAt: stamp)
        XCTAssertNil(try f.log.checkChange(actionJson: quiet, nowMs: stamp))
        XCTAssertEqual(try RemoteMessagingProjectChange(fields: fields(quiet)), .set(project))

        project.messaging = true
        XCTAssertThrowsError(try RemoteMessagingProjectChange.set(project).action(in: f.log, signedAt: stamp),
            "Hosts without a messaging key can't be given messaging")
        for (host, key) in [("host", f.keys.key), ("peer", peer)] {
            XCTAssertFalse(RemoteMessagingProjectChange.eligible(host, in: f.log))
            var enroll = try pairingTestBinding(channel: key, account: f.log.accountId(), genesis: f.log.genesisHash(),
                host: host, generation: 1)
            enroll["action"] = "host_enc_key"
            try f.append(enroll)
            XCTAssertTrue(RemoteMessagingProjectChange.eligible(host, in: f.log))
        }
        var unsorted = project
        unsorted.hosts = ["peer", "host"]
        XCTAssertThrowsError(try RemoteMessagingProjectChange.set(unsorted).action(in: f.log, signedAt: stamp))
        XCTAssertThrowsError(try RemoteMessagingProjectChange.remove(projectID: project.id).action(in: f.log, signedAt: stamp),
            "A project that isn't on the list can't be removed")

        let set = try RemoteMessagingProjectChange.set(project).action(in: f.log, signedAt: stamp)
        XCTAssertEqual(try membershipRequiredVersion(bodyJson: f.log.draftEntry(signer: "manager", signedAt: stamp,
            actionJson: set))?.action, "project_set")
        try f.append(fields(set))
        XCTAssertEqual(f.log.projects(), [project])
        XCTAssertTrue(f.log.mayMessage(a: "host", b: "peer"))

        let remove = try RemoteMessagingProjectChange.remove(projectID: project.id).action(in: f.log, signedAt: stamp)
        XCTAssertEqual(try RemoteMessagingProjectChange(fields: fields(remove)), .remove(projectID: project.id))
        try f.append(fields(remove))
        XCTAssertTrue(f.log.projects().isEmpty)
        XCTAssertThrowsError(try RemoteMessagingProjectChange(fields: ["action": "add_host"]))
    }
}
