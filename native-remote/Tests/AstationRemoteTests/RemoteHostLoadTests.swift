import AtemClient
import XCTest
@testable import AstationRemote

final class RemoteHostLoadTests: XCTestCase {
    private func row(_ numbers: String) throws -> NSDictionary {
        try loadRead(messageJson: #"{"type":"session","data":{"v":1,"op":"load","id":"77777777-7777-4777-8777-000000000001",\#(numbers)}}"#)
            .presentation as NSDictionary
    }

    func testAPhonesPagesGetTheNumbersAndNothingForUnknownOnes() throws {
        XCTAssertEqual(try row(#""cpu":12,"cpu_long":false,"memory":43,"disks":{"ses-aaaaaaaaaaaa":84}"#),
            ["cpu": 12, "cpuLong": false, "memory": 43, "disks": ["ses-aaaaaaaaaaaa": 84]])
        XCTAssertEqual(try row(#""cpu":null,"cpu_long":false,"memory":null,"disks":{}"#), ["cpuLong": false, "disks": [String: Int]()])
    }
}
