import ReplayKit
import UIKit

/// The connection of the owner's voice, which can carry one picture too.
@MainActor protocol PhoneTalkPictures: AnyObject {
  /// The owner said yes to iOS, and the others see the screen.
  var began: () -> Void { get set }
  /// The picture ended by itself.
  var ended: () -> Void { get set }
  /// Asks with iOS's own question. Nobody tells of a "no".
  func share() throws
  func stopSharing()
}

/// "Share your screen", the whole one, for the other people in the room.
@MainActor
final class PhoneTalkScreen {
  private(set) var isShared = false
  /// Why it isn't any more.
  private(set) var trouble: String?
  private let pictures: PhoneTalkPictures
  private let changed: () -> Void

  init(_ pictures: PhoneTalkPictures, changed: @escaping () -> Void) {
    (self.pictures, self.changed) = (pictures, changed)
    pictures.began = { [weak self] in
      self?.isShared = true
      changed()
    }
    pictures.ended = { [weak self] in
      guard let self, isShared else { return }
      (isShared, trouble) = (false, "The others don’t see your screen any more.")
      changed()
    }
  }

  func share() {
    guard !isShared else { return }
    trouble = nil
    do { try pictures.share() } catch { trouble = "Astation couldn’t share your screen. Try again." }
    changed()
  }

  func stop() {
    guard isShared else { return }
    isShared = false
    pictures.stopSharing()
    changed()
  }

  /// iOS starts a broadcast only from its own button, and a tap on that can come from here.
  static func ask() throws {
    let picker = RPSystemBroadcastPickerView()
    picker.preferredExtension = Bundle.main.bundleIdentifier.map { $0 + ".Screen" }
    picker.showsMicrophoneButton = false
    guard let button = picker.subviews.lazy.compactMap({ $0 as? UIButton }).first else { throw CocoaError(.featureUnsupported) }
    button.sendActions(for: .touchUpInside)
  }
}
