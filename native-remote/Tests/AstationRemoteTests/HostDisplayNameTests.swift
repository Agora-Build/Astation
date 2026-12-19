import AtemClient
import Foundation
import XCTest
@testable import AstationRemote

final class HostDisplayNameTests: XCTestCase {
    private func vectors() throws -> [String: Any] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "session-identity-v1",
            withExtension: "json", subdirectory: "Fixtures"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testPublishedVectorsDecideNamesAndIDsThroughTheCoreRule() throws {
        let vectors = try vectors()
        for vector in try XCTUnwrap(vectors["atem_id"] as? [[String: Any]]) {
            let id = try XCTUnwrap(vector["id"] as? String)
            XCTAssertEqual(atemIdOk(id: id), vector["valid"] as? Bool, "\(vector["name"] ?? id)")
        }
        for vector in try XCTUnwrap(vectors["display_name"] as? [[String: Any]]) {
            let input = try XCTUnwrap(vector["input"] as? String)
            let onWire = try XCTUnwrap(vector["wire"] as? Bool)
            let read = HostDisplayName.read(input)
            XCTAssertEqual(read.map { Array($0.utf8) }, onWire ? Array(input.utf8) : nil, "\(vector["name"] ?? input)")
        }
    }

    func testANameIsIsolatedAndAlwaysStandsBesideTheID() {
        XCTAssertEqual(HostDisplayName.label(name: "اللابتوب", atemID: "mbp-550e8400"), "\u{2068}اللابتوب\u{2069} (mbp-550e8400)")
        XCTAssertEqual(HostDisplayName.label(name: "Genie", atemID: "mbp-550e8400"), "\u{2068}Genie\u{2069} (mbp-550e8400)")
        XCTAssertEqual(HostDisplayName.label(name: nil, atemID: "mbp-550e8400"), "mbp-550e8400")
        XCTAssertEqual(HostDisplayName.label(name: "a\u{202E}b", atemID: "mbp-550e8400"), "mbp-550e8400")
    }

    func testTwoHostsWithOneNameStayDistinct() {
        XCTAssertNotEqual(HostDisplayName.label(name: "Genie", atemID: "a-1"), HostDisplayName.label(name: "Genie", atemID: "b-2"))
    }

    func testTheCacheKeepsOnlyCheckedNamesPerHost() throws {
        let suite = "host-names-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let cache = HostNameCache(defaults: defaults)
        cache.remember("Genie", for: "a-1")
        cache.remember("bad\u{200B}name", for: "b-2")
        XCTAssertEqual(cache.name(for: "a-1"), "Genie")
        XCTAssertNil(cache.name(for: "b-2"))
        cache.remember("私のパソコン", for: "a-1")
        XCTAssertEqual(cache.name(for: "a-1"), "私のパソコン")
        cache.remember("bad\u{200B}name", for: "a-1")
        XCTAssertNil(cache.name(for: "a-1"))
        cache.remember("Genie", for: "a-1")
        cache.remember(nil, for: "a-1")
        XCTAssertNil(cache.name(for: "a-1"))
    }
}
