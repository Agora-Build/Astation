import AVFoundation
import Flutter
import UIKit

/// "Listen" in a chat: says one sentence at a time with the phone's own voice.
@MainActor
final class PhoneReadAloud: NSObject {
  private let synthesizer = AVSpeechSynthesizer()
  private var current: (utterance: AVSpeechUtterance, reply: FlutterResult)?

  override init() {
    super.init()
    synthesizer.delegate = self
    NotificationCenter.default.addObserver(self, selector: #selector(interrupted),
      name: AVAudioSession.interruptionNotification, object: nil)
  }

  func speak(_ text: String, language: String, speed: Double, reply: @escaping FlutterResult) {
    end(finished: false)
    synthesizer.stopSpeaking(at: .immediate)
    guard let voice = AVSpeechSynthesisVoice(language: language) else {
      reply(FlutterError(code: "no_voice", message: nil, details: nil)); return
    }
    let utterance = AVSpeechUtterance(string: text)
    utterance.voice = voice
    // Measured: 0.18 more makes a voice talk twice as fast.
    utterance.rate = AVSpeechUtteranceDefaultSpeechRate + Float(speed - 1) * 0.18
    current = (utterance, reply)
    // Also heard with the ring switch on silent; other sound waits meanwhile.
    let session = AVAudioSession.sharedInstance()
    try? session.setCategory(.playback, mode: .spokenAudio)
    try? session.setActive(true)
    // Leaving the app ends the reading, and so would the phone locking itself.
    UIApplication.shared.isIdleTimerDisabled = true
    synthesizer.speak(utterance)
  }

  func stop() {
    end(finished: false)
    synthesizer.stopSpeaking(at: .immediate)
    UIApplication.shared.isIdleTimerDisabled = false
    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
  }

  private func end(finished: Bool) {
    let reply = current?.reply
    current = nil
    reply?(finished)
  }

  @objc nonisolated private func interrupted(_ note: Notification) {
    guard note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.began.rawValue
    else { return }
    DispatchQueue.main.async { self.end(finished: false) }
  }
}

extension PhoneReadAloud: AVSpeechSynthesizerDelegate {
  nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    let id = ObjectIdentifier(utterance)
    DispatchQueue.main.async {
      // One that was stopped has its answer already.
      if let said = self.current?.utterance, ObjectIdentifier(said) == id { self.end(finished: true) }
    }
  }
}
