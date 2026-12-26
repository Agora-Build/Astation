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

    func testASaveNamesTheOtherListedDevicesThatAreOffline() {
        let rows = rows(registered: [registered("mac", "Old name", online: false), registered("phone", "Wraith", online: false),
            registered("tablet", "iPad"), registered("old", "Old Phone", online: false)],
            members: [.init(id: "mac", roles: ["view", "control", "manage"]), .init(id: "phone", roles: ["view", "control", "manage"]),
                      .init(id: "tablet", roles: ["view"]), .init(id: "reader", roles: ["view"])])
        XCTAssertEqual(AccountDeviceRow.offline(rows), ["Wraith"],
            "not this Mac, one that is online, one off the list, or one Station says nothing of")
    }

    func testTheTwoListsShowAsOneWithRoleAndLastSeen() {
        let rows = rows(registered: [registered("phone", "Wraith"), registered("mac", "Old name"), registered("tablet", "iPad", online: false)],
            members: [.init(id: "tablet", roles: ["view", "control"]), .init(id: "mac", roles: ["view", "control", "manage"]),
                      .init(id: "phone", roles: ["view", "control", "manage"]), .init(id: "reader", roles: ["view"])])
        XCTAssertEqual(rows.map(\.name), ["Truck", "iPad", "reader", "Wraith"], "this Mac first, then by name")
        XCTAssertEqual(rows.map(\.role?.label), ["Manager", "Can control agents", "View only", "Manager"])
        XCTAssertEqual(rows.map(\.presence), ["Online", "Last seen 2 ago", "", "Online"],
            "a device Station doesn't register shows no presence")
        XCTAssertEqual(rows.map(\.online), [true, false, false, true])
        XCTAssertEqual(rows.map(\.thisMac), [true, false, false, false])
    }

    func testEachActionSitsOnTheDeviceItActsOn() {
        let members: [AccountDeviceRow.Member] = [.init(id: "mac", roles: ["view", "control", "manage"]),
            .init(id: "phone", roles: ["view", "control", "manage"]), .init(id: "tablet", roles: ["view"])]
        let rows = rows(registered: [registered("mac", "Truck"), registered("phone", "Wraith"), registered("tablet", "iPad"),
            registered("other", "Mini", data: "other", online: false)], members: members)
        let actions = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.actions) })
        XCTAssertEqual(actions["mac"], [.rename, .leaveGroup], "this Mac shares its data, so it can leave the group")
        XCTAssertEqual(actions["phone"], [.changeAccess, .remove], "a manager isn't offered what it already has")
        XCTAssertEqual(actions["tablet"], [.makeManager, .changeAccess, .remove])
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

        let changing = self.rows(registered: [registered("mac", "Truck")], members: members, pending: .init(access: "phone"))
        XCTAssertEqual(changing.first { $0.id == "phone" }?.note, "Changing this device's access didn't finish.")
        XCTAssertEqual(changing.first { $0.id == "phone" }?.actions, [], "Astation finishes the change by itself")
        XCTAssertEqual(changing.first { $0.id == "tablet" }?.actions, [.makeManager, .changeAccess, .remove])

        let gone = self.rows(registered: [registered("mac", "Truck")], members: [members[0]], pending: .init(removal: "phone"))
        XCTAssertEqual(gone.map(\.id), ["mac", "phone"], "a removal that didn't finish keeps its row")
    }

    func testChangeAccessIsOnlyForADeviceOnTheListAndOnlyForAManager() {
        XCTAssertEqual(AccountDeviceRow.Action.changeAccess.title, "Change Access…")
        let manager = rows(registered: [registered("mac", "Truck"), registered("other", "Mini", online: false)],
            members: [.init(id: "mac", roles: ["view", "control", "manage"]), .init(id: "phone", roles: ["view"])])
        XCTAssertEqual(manager.first { $0.id == "mac" }?.actions.contains(.changeAccess), false, "never on this Mac")
        XCTAssertEqual(manager.first { $0.id == "phone" }?.actions.contains(.changeAccess), true)
        XCTAssertEqual(manager.first { $0.id == "other" }?.actions.contains(.changeAccess), false,
            "a device only Station knows has no access to change")
        let viewer = rows(registered: [registered("mac", "Truck")],
            members: [.init(id: "mac", roles: ["view", "control"]), .init(id: "phone", roles: ["view"])])
        XCTAssertEqual(viewer.first { $0.id == "phone" }?.actions, [])
    }

    @MainActor func testTheAccessSheetShowsTheTwoChoicesAndWaitsForOneOnAManager() {
        let phone = SettingsWindowController.accessAlert(name: "iPad", role: .control)
        XCTAssertEqual(phone.alert.messageText, "Access for iPad")
        XCTAssertEqual(phone.alert.informativeText, "To let it change devices, hosts and projects, use Make Manager… instead.")
        XCTAssertEqual(phone.alert.buttons.map(\.title), ["Save with Touch ID", "Cancel"])
        XCTAssertEqual(phone.choice.role, .control, "what it has now is chosen")
        XCTAssertTrue(phone.alert.buttons[0].isEnabled)
        phone.choice.pick(.view)
        XCTAssertEqual(phone.choice.role, .view)

        let manager = SettingsWindowController.accessAlert(name: "Wraith", role: .manager)
        XCTAssertEqual(manager.alert.informativeText,
            "It’s a manager now. Choosing either of these takes that away, and your account key changes by itself.")
        XCTAssertNil(manager.choice.role, "a manager has neither")
        XCTAssertFalse(manager.alert.buttons[0].isEnabled, "nothing to save until one is picked")
        manager.choice.pick(.control)
        XCTAssertTrue(manager.alert.buttons[0].isEnabled)

        XCTAssertEqual(SettingsWindowController.accessResult(name: "iPad", roles: ["view"], changed: true), "iPad: View only")
        XCTAssertEqual(SettingsWindowController.accessResult(name: "iPad", roles: ["control", "view"], changed: true),
            "iPad: Can control agents")
        XCTAssertTrue(SettingsWindowController.accessResult(name: "iPad", roles: ["view"], changed: false)
            .contains("didn't take effect"))
    }

    @MainActor func testRemovingADeviceSaysWhatFollowsAndAsksTouchIDOnlyForAListedOne() {
        let listed = SettingsWindowController.removalAlert(name: "iPad", listed: true)
        XCTAssertEqual(listed.messageText, "Remove iPad?")
        XCTAssertEqual(listed.informativeText, """
            Use this when it’s lost, sold or no longer yours. You don’t need the device.

            • It can no longer reach your agents or approve changes
            • Your account key changes by itself
            • To use it again, add it again
            """)
        XCTAssertEqual(listed.buttons.map(\.title), ["Remove with Touch ID", "Cancel"])
        XCTAssertEqual(SettingsWindowController.removalAlert(name: "Mini", listed: false).buttons.map(\.title), ["Remove Device", "Cancel"])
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
