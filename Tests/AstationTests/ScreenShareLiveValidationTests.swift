import XCTest
import AppKit
import CoreGraphics
import CStationCore
@testable import Menubar

final class ScreenShareLiveValidationTests: XCTestCase {
    @MainActor
    func testLiveScreenCapturePublication() async throws {
        guard ProcessInfo.processInfo.environment["ASTATION_SCREEN_SHARE_LIVE_TEST"] == "1" else {
            throw XCTSkip("Set ASTATION_SCREEN_SHARE_LIVE_TEST=1 to run a live Agora capture check.")
        }
        guard CGPreflightScreenCaptureAccess() else {
            throw XCTSkip("Screen Recording permission is required for the test runner.")
        }
        let environment = ProcessInfo.processInfo.environment
        guard let appId = environment["ASTATION_SCREEN_SHARE_APP_ID"], !appId.isEmpty,
              let certificate = environment["ASTATION_SCREEN_SHARE_APP_CERTIFICATE"], !certificate.isEmpty else {
            throw XCTSkip("Set ASTATION_SCREEN_SHARE_APP_ID and ASTATION_SCREEN_SHARE_APP_CERTIFICATE for the live check.")
        }
        let channel = "astation-screen-check-\(UUID().uuidString.prefix(8))"
        let tokenPointer = try XCTUnwrap(astation_rtc_build_token(
            appId, certificate, channel, 0, 1, 120, 120
        ))
        let token = String(cString: tokenPointer)
        astation_token_free(tokenPointer)
        let configuration: [String: Any] = [
            "app_id": appId, "channel": channel, "token": token, "uid": 12345, "name": "Screen test"
        ]
        let configURL = URL(fileURLWithPath: "/private/tmp/astation-screen-share-live.json")
        try JSONSerialization.data(withJSONObject: configuration).write(to: configURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        defer { try? FileManager.default.removeItem(at: configURL) }

        let manager = RTCManager()
        try manager.initialize(appId: appId)
        manager.muteMic(true)
        defer { manager.leaveChannel() }
        let joined = expectation(description: "Agora channel joined")
        manager.onJoinSuccess = { _, _ in joined.fulfill() }
        manager.onError = { code, message in print("Live RTC error: \(code) \(message)") }
        manager.joinChannel(token: token, channel: channel, uid: 12344)
        await fulfillment(of: [joined], timeout: 20)
        guard manager.isInChannel else { return }
        let started = await manager.startScreenShare(displayId: 0, options: ScreenShareOptions(captureAudio: true, frameRate: 60))
        XCTAssertTrue(started)
        guard started else { return }
        try await Task.sleep(nanoseconds: 20_000_000_000)
        let stats = try XCTUnwrap(manager.screenCaptureStatistics)
        print("Live capture accepted: \(stats.videoFrames) video frames, \(stats.width)x\(stats.height), \(stats.audioPackets) stereo audio packets")
        XCTAssertGreaterThan(stats.videoFrames, 0)
        XCTAssertGreaterThan(stats.audioPackets, 0)
        let mode = try XCTUnwrap(CGDisplayCopyDisplayMode(CGMainDisplayID()))
        XCTAssertEqual(stats.width, mode.pixelWidth & ~1)
        XCTAssertEqual(stats.height, mode.pixelHeight & ~1)
    }
}
