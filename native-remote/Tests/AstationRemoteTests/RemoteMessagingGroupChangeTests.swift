import AtemClient
import CryptoKit
import Foundation
import XCTest
@testable import AstationRemote

@MainActor
final class RemoteMessagingGroupChangeTests: XCTestCase {
    private func fields(_ action: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(action.utf8)) as? [String: Any])
    }

    func testAGroupIsSavedWholeAndMessagingNeedsEveryHostsKeyOnTheList() throws {
        let f = try ControlPublicationFixture(), peer = Curve25519.Signing.PrivateKey(), stamp = f.clock.wallMs
        try f.addHost()
        try f.append(["action": "add_host", "host": ["host_id": "peer", "host_trust_gen": 1,
            "host_key": ["alg": "ed25519", "pub": RemoteRecoveryKit.base64URL(peer.publicKey.rawRepresentation)]]])
        var group = GroupInfo(id: "6f1e2d3c-4b5a-4978-8a6b-5c4d3e2f1a0b", name: "Site", address: "site",
            hosts: ["host", "peer"], messaging: false, reposHash: nil)
        let quiet = try RemoteMessagingGroupChange.set(group).action(in: f.log, signedAt: stamp)
        XCTAssertNil(try f.log.checkChange(actionJson: quiet, nowMs: stamp))
        XCTAssertEqual(try RemoteMessagingGroupChange(fields: fields(quiet)), .set(group))

        group.messaging = true
        XCTAssertThrowsError(try RemoteMessagingGroupChange.set(group).action(in: f.log, signedAt: stamp),
            "Hosts without a messaging key can't be given messaging")
        for (host, key) in [("host", f.keys.key), ("peer", peer)] {
            XCTAssertFalse(RemoteMessagingGroupChange.eligible(host, in: f.log))
            var enroll = try pairingTestBinding(channel: key, account: f.log.accountId(), genesis: f.log.genesisHash(),
                host: host, generation: 1)
            enroll["action"] = "host_enc_key"
            try f.append(enroll)
            XCTAssertTrue(RemoteMessagingGroupChange.eligible(host, in: f.log))
        }
        var unsorted = group
        unsorted.hosts = ["peer", "host"]
        XCTAssertThrowsError(try RemoteMessagingGroupChange.set(unsorted).action(in: f.log, signedAt: stamp))
        XCTAssertThrowsError(try RemoteMessagingGroupChange.remove(groupID: group.id).action(in: f.log, signedAt: stamp),
            "A group that isn't on the list can't be removed")

        let set = try RemoteMessagingGroupChange.set(group).action(in: f.log, signedAt: stamp)
        XCTAssertEqual(try membershipRequiredVersion(bodyJson: f.log.draftEntry(signer: "manager", signedAt: stamp,
            actionJson: set))?.action, "group_set")
        try f.append(fields(set))
        XCTAssertEqual(f.log.groups(), [group])
        XCTAssertTrue(f.log.mayMessage(a: "host", b: "peer"))

        let remove = try RemoteMessagingGroupChange.remove(groupID: group.id).action(in: f.log, signedAt: stamp)
        XCTAssertEqual(try RemoteMessagingGroupChange(fields: fields(remove)), .remove(groupID: group.id))
        try f.append(fields(remove))
        XCTAssertTrue(f.log.groups().isEmpty)
        XCTAssertThrowsError(try RemoteMessagingGroupChange(fields: ["action": "add_host"]))
    }
}
