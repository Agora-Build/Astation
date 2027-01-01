import AgoraRtcKit
import AgoraRtmKit
import XCTest

/// Voice and Signaling share Agora's aosl. Neither logs in or joins here.
@MainActor
final class SignalingLibraryTests: XCTestCase {
    private final class Voice: NSObject, AgoraRtcEngineDelegate {}
    private final class Line: NSObject, AgoraRtmClientDelegate {}

    func testBothLibrariesAreUpAtOnceAndGoInEitherOrder() throws {
        let app = "f1e2d3c4b5a698701122334455667788", delegate = Voice(), listener = Line()
        for voiceFirst in [true, false] {
            let voice = AgoraRtcEngineConfig()
            voice.appId = app
            XCTAssertEqual(AgoraRtcEngineKit.sharedEngine(with: voice, delegate: delegate).enableLocalAudio(false), 0)
            let config = AgoraRtmClientConfig(appId: app, userId: "1201")
            config.useStringUserId = false
            let line = try AgoraRtmClientKit(config, delegate: listener)
            if voiceFirst { AgoraRtcEngineKit.destroy() }
            // It answers "already released" the first time too.
            _ = line.destroy()
            if !voiceFirst { AgoraRtcEngineKit.destroy() }
        }
    }
}
