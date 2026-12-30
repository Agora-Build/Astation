import AstationRemote
import XCTest
@testable import Menubar

@MainActor
final class HostLoadTests: XCTestCase {
    func testTheNumbersKeepTwoDigitsAndTurnRedAsInAtem() {
        let load = HostLoad(cpu: 7, memory: 43, disks: ["a": 100, "b": 90])
        XCTAssertEqual(load.parts(session: "a").map(\.short), ["C07", "M43", "D99"])
        XCTAssertEqual(load.parts(session: "a").map(\.words), ["CPU 7 %", "Memory 43 %", "Disk 100 %"])
        XCTAssertEqual(load.parts(session: "a").map(\.isHigh), [false, false, true])
        XCTAssertEqual(load.parts(session: "b").map(\.isHigh), [false, false, false], "only above 90")
        XCTAssertEqual(HostLoad(cpu: 97, memory: 91).parts(session: "a").map(\.isHigh), [false, true, false], "a short build stays quiet")
        XCTAssertEqual(HostLoad(cpu: 97, cpuLong: true, memory: 3).parts(session: "a").map(\.isHigh), [true, false, false])
        XCTAssertEqual(HostLoad().parts(session: "a").map(\.short), ["C--", "M--", "D--"])
        XCTAssertEqual(HostLoad().parts(session: "a").map(\.words), ["CPU --", "Memory --", "Disk --"])
    }

    func testTheNumbersGoWithTheConnection() {
        var changes = 0
        let context = AtemSessionContext(route: RemoteTerminalConnection(clientId: "client", connectionId: "link"), account: "account", device: "host", pairingSession: "")
        let connection = AstationR9Connection(context: context, current: { true }, write: { _, done in done(nil) }, welcomed: { _ in },
            receive: { _ in }, failed: { _, _ in }, refreshMembership: { _ in }, loadChanged: { changes += 1 })
        connection.loaded(HostLoad(cpu: 12, memory: 43))
        connection.loaded(HostLoad(cpu: 12, memory: 43))
        XCTAssertEqual(connection.hostLoad?.cpu, 12)
        XCTAssertEqual(changes, 1, "the same numbers draw nothing again")
        connection.disconnect()
        XCTAssertNil(connection.hostLoad)
        XCTAssertEqual(changes, 2)
    }
}
