import XCTest
@testable import Menubar

final class AccountDevicesTests: XCTestCase {
    private func registered(_ id: String, _ label: String, data: String? = nil, online: Bool = true) -> RelayAccountDevice {
        RelayAccountDevice(astationId: id, label: label, dataAccount: data ?? "group-1", registeredAt: 1, lastSeenAt: 2, online: online)
    }

    private func rows(registered: [RelayAccountDevice], members: [AccountDeviceRow.Member],
                      pending: AccountDeviceRow.Pending = .init(), macName: String? = "Truck") -> [AccountDeviceRow] {
        AccountDeviceRow.rows(thisMac: "mac", macName: macName, registered: registered, members: members, pending: pending,
            lastSeen: { "\($0) ago" })
    }

    func testTheTwoListsShowAsOneWithRoleAndLastSeen() {
        let rows = rows(registered: [registered("phone", "Wraith"), registered("mac", "Old name"), registered("tablet", "iPad", online: false)],
            members: [.init(id: "tablet", roles: ["view", "control"]), .init(id: "mac", roles: ["view", "control", "manage"]),
                      .init(id: "phone", roles: ["view", "control", "manage"]), .init(id: "reader", roles: ["view"])])
        XCTAssertEqual(rows.map(\.name), ["Truck", "iPad", "reader", "Wraith"], "this Mac first, then by name")
        XCTAssertEqual(rows.map(\.role?.label), ["Manager", "Can control agents", "View only", "Manager"])
        XCTAssertEqual(rows.map(\.presence), ["This Mac", "Last seen 2 ago", "", "Online"],
            "a device Station doesn't register shows no presence")
        XCTAssertEqual(rows.map(\.thisMac), [true, false, false, false])
    }

    func testEachActionSitsOnTheDeviceItActsOn() {
        let members: [AccountDeviceRow.Member] = [.init(id: "mac", roles: ["view", "control", "manage"]),
            .init(id: "phone", roles: ["view", "control", "manage"]), .init(id: "tablet", roles: ["view"])]
        let rows = rows(registered: [registered("mac", "Truck"), registered("phone", "Wraith"), registered("tablet", "iPad"),
            registered("other", "Mini", data: "other", online: false)], members: members)
        let actions = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.actions) })
        XCTAssertEqual(actions["mac"], [.rename, .leaveGroup], "this Mac shares its data, so it can leave the group")
        XCTAssertEqual(actions["phone"], [.remove], "a manager isn't offered what it already has")
        XCTAssertEqual(actions["tablet"], [.makeManager, .remove])
        XCTAssertEqual(actions["other"], [.merge, .remove], "a Mac with separate data, known only to Station and offline")
        XCTAssertNil(rows.first { $0.id == "other" }?.role)

        let own = self.rows(registered: [registered("mac", "Truck", data: "mac")], members: members)
        XCTAssertEqual(own.first?.actions, [.rename], "Leave Shared Group shows only in a group")
        let online = self.rows(registered: [registered("mac", "Truck"), registered("other", "Mini")], members: members)
        XCTAssertEqual(online.first { $0.id == "other" }?.actions, [], "a device only Station knows is removed while offline")
    }

    func testOnlyAManagerChangesTheDeviceList() {
        let rows = rows(registered: [registered("mac", "Truck"), registered("phone", "Wraith")],
            members: [.init(id: "mac", roles: ["view", "control"]), .init(id: "phone", roles: ["view"])])
        XCTAssertEqual(rows.map(\.actions), [[.rename, .leaveGroup], []])
        XCTAssertEqual(rows.first?.role, .control)
    }

    func testAManagerSendsTheAccountKeysAgainOnlyWhenAnotherDeviceManagesToo() {
        let manager = AccountDeviceRow.Member(id: "mac", roles: ["view", "control", "manage"])
        let phone = AccountDeviceRow.Member(id: "phone", roles: ["view", "control", "manage"])
        XCTAssertTrue(AccountDeviceRow.sendsKeys(thisMac: "mac", members: [manager, phone]))
        XCTAssertFalse(AccountDeviceRow.sendsKeys(thisMac: "mac", members: [manager, .init(id: "phone", roles: ["view"])]))
        XCTAssertFalse(AccountDeviceRow.sendsKeys(thisMac: "mac", members: [.init(id: "mac", roles: ["view"]), phone]))
        XCTAssertFalse(AccountDeviceRow.sendsKeys(thisMac: "mac", members: []))
    }

    func testARowSaysWhatItWaitsOn() {
        let members: [AccountDeviceRow.Member] = [.init(id: "mac", roles: ["view", "manage"]), .init(id: "phone", roles: ["view"]),
            .init(id: "tablet", roles: ["view"])]
        let rows = rows(registered: [registered("mac", "Truck")], members: members,
            pending: .init(removal: "phone", offer: "tablet"))
        let phone = rows.first { $0.id == "phone" }, tablet = rows.first { $0.id == "tablet" }
        XCTAssertEqual(phone?.note, "Removing this device didn't finish.")
        XCTAssertEqual(phone?.actions, [], "Astation finishes the removal by itself")
        XCTAssertEqual(tablet?.note, "Waiting to be accepted on the device.")
        XCTAssertEqual(tablet?.actions, [.makeManager, .remove], "Make Manager opens the waiting offer")

        let gone = self.rows(registered: [registered("mac", "Truck")], members: [members[0]], pending: .init(removal: "phone"))
        XCTAssertEqual(gone.map(\.id), ["mac", "phone"], "a removal that didn't finish keeps its row")
    }

    func testWithoutADeviceListStationsDevicesShowWithoutRoles() {
        let rows = rows(registered: [registered("mac", "Station's name"), registered("phone", "")], members: [], macName: nil)
        XCTAssertEqual(rows.map(\.name), ["Station's name", "phone"], "a device with no name shows its ID")
        XCTAssertEqual(rows.map(\.role), [nil, nil])
        XCTAssertTrue(self.rows(registered: [], members: []).isEmpty)
    }

    func testFourTabsInOrder() {
        XCTAssertEqual(SecurityTab.allCases.map(\.label), ["Devices", "Encryption", "Recovery", "This Mac"])
    }
}
