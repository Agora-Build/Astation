import Flutter
import UIKit
import XCTest
@testable import AstationRemote
@testable import Runner

#if targetEnvironment(simulator) // It makes a device identity in the Keychain, for an account that isn't real.
@MainActor
final class RunnerTests: XCTestCase {
  private final class Messenger: NSObject, FlutterBinaryMessenger {
    func send(onChannel channel: String, message: Data?) {}
    func send(onChannel channel: String, message: Data?, binaryReply callback: FlutterBinaryReply?) {}
    func setMessageHandlerOnChannel(_ channel: String,
      binaryMessageHandler handler: FlutterBinaryMessageHandler?) -> FlutterBinaryMessengerConnection { 0 }
    func cleanUpConnection(_ connection: FlutterBinaryMessengerConnection) {}
  }

  /// A running check, or the setup screen as it closes, holds the protected store's lock.
  func testThePhonesStateReadsWhileSomethingUsesItsEnrollment() throws {
    let bridge = MobileWorkspaceBridge(messenger: Messenger())
    let login = try MobileAccountLogin(development: true)
    login.subject = "runner-tests"
    bridge.accountLogin = login
    func state() -> (access: String?, notice: String?) {
      var state: [String: Any]?
      _ = bridge.onListen(withArguments: nil) { state = $0 as? [String: Any] }
      return (state?["access"] as? String, state?["notice"] as? String)
    }
    let before = state()
    XCTAssertEqual(before.access, "notEnrolled")

    var used: RemotePhoneEnrollment? = try login.phoneEnrollment()
    NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
    let during = state()
    XCTAssertEqual(during.access, "notEnrolled")
    XCTAssertEqual(during.notice, before.notice)
    XCTAssertTrue(login.openEnrollment === used)

    used = nil
    XCTAssertNil(login.openEnrollment, "nothing keeps it once its use ends")
    XCTAssertNoThrow(try login.phoneEnrollment())
  }

  /// A font that isn't found falls back to the system's without a word.
  func testThePagesUseTheAppsFonts() {
    XCTAssertEqual(PhonePageStyle.font(.sans, 15).fontName, "IBMPlexSans-Regular")
    XCTAssertEqual(PhonePageStyle.font(.serif, 27).fontName, "IBMPlexSerif-Regular")
    XCTAssertEqual(PhonePageStyle.font(.mono, 15).fontName, "IBMPlexMono-Regular")
  }
}
#endif
