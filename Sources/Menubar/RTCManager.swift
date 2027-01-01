import Foundation
#if os(macOS)
import AppKit
import CoreGraphics
import CoreMedia
#endif
import CStationCore

// MARK: - RTC Error

enum RTCError: Error, LocalizedError {
    case engineCreationFailed
    case notInitialized
    case alreadyInChannel

    var errorDescription: String? {
        switch self {
        case .engineCreationFailed:
            return "Failed to create RTC engine"
        case .notInitialized:
            return "RTC engine not initialized"
        case .alreadyInChannel:
            return "Already in a channel"
        }
    }
}

struct ScreenShareSource {
    let id: Int64
    let isPrimary: Bool
    let rectPixels: CGRect
}

/// Whether somebody speaks into the microphone, from 48 kHz samples.
struct SpeakingMeter {
    /// Of 32,767: quieter is the room.
    static let loud = 700.0
    private var sum = 0.0, count = 0, isSpeaking = false

    /// Something new, about three times a second.
    mutating func add(_ samples: [Int16]) -> Bool? {
        for sample in samples { sum += Double(sample) * Double(sample) }
        count += samples.count
        guard count >= 14_400 else { return nil }
        let now = (sum / Double(count)).squareRoot() > Self.loud
        (sum, count) = (0, 0)
        defer { isSpeaking = now }
        return now == isSpeaking ? nil : now
    }
}

// MARK: - RTC Manager

/// Swift wrapper around the C FFI RTC engine (astation_rtc.h).
/// Manages the engine lifecycle, channel join/leave, mic mute, and screen sharing.
/// Audio frames received from the RTC engine are forwarded via `onAudioFrame`.
class RTCManager {
    private let audioWork = DispatchQueue(label: "build.agora.astation.rtc-engine-audio")
    let microphonePublisher: RTCMicrophonePublisher
    var microphoneDeviceUID: (() -> String?)?
    private let defaults: UserDefaults
    private(set) var noiseReduction: RTCNoiseReduction
    private(set) var audioProcessingMessage: String?
    private var engine: OpaquePointer?
    private(set) var appId: String?
    private(set) var geoFence = RTCGeoFence.noFence
    private var _isMicMuted: Bool = false
    private var _isScreenSharing: Bool = false
    private var screenCapture: ScreenShareCapture?
    var isScreenShareStarting: Bool { screenCapture != nil && !_isScreenSharing }
    private var _isInChannel: Bool = false
    private var _currentChannel: String?
    private var _currentUid: UInt32 = 0

    /// Called when an audio frame is received from the RTC engine.
    /// Parameters: (samples, sampleCount, channels, sampleRate)
    var onAudioFrame: ((_ data: UnsafePointer<Int16>, _ samples: Int, _ channels: Int, _ sampleRate: Int) -> Void)?

    /// Called when the local user successfully joins a channel.
    var onJoinSuccess: ((_ channel: String, _ uid: UInt32) -> Void)?

    /// Called when the local user leaves the channel.
    var onLeave: (() -> Void)?

    /// Called when an error occurs in the RTC engine.
    var onError: ((_ code: Int, _ message: String) -> Void)?

    /// Called when a remote user joins the channel.
    var onUserJoined: ((_ uid: UInt32) -> Void)?

    /// Called when a remote user leaves the channel.
    var onUserLeft: ((_ uid: UInt32) -> Void)?
    var onTokenRenewalNeeded: (() -> Void)?

    /// Called with what a user sends over the channel's data stream.
    var onStreamMessage: ((_ uid: UInt32, _ data: Data) -> Void)?

    /// Of the others, everybody who speaks now. After `reportSpeaking`.
    var onSpeaking: ((_ uids: Set<UInt32>) -> Void)?
    /// The microphone hears somebody, or not any more.
    var onOwnSpeaking: ((Bool) -> Void)?
    /// This user's picture has come on, or has gone.
    var onUserPicture: ((_ uid: UInt32, _ isOn: Bool) -> Void)?
    /// What is shared, on the capture's queue.
    var onScreenPicture: ((CMSampleBuffer) -> Void)?
    /// On the microphone's queue.
    private var ownVoice = SpeakingMeter()

    /// The app has one engine at a time: whoever has it meanwhile gives it back now.
    var willInitialize: (() -> Void)?

    var isMicMuted: Bool { return _isMicMuted }
    var isScreenSharing: Bool { return _isScreenSharing }
    var isInChannel: Bool { return _isInChannel }
    var currentChannel: String? { return _currentChannel }
    var currentUid: UInt32 { return _currentUid }
    var screenCaptureStatistics: ScreenShareCapture.Statistics? { screenCapture?.snapshotStatistics() }

    init(microphonePublisher: RTCMicrophonePublisher = RTCMicrophonePublisher(), defaults: UserDefaults = .standard) {
        self.microphonePublisher = microphonePublisher; self.defaults = defaults
        noiseReduction = RTCNoiseReduction(rawValue: (defaults.object(forKey: "AstationRTCNoiseReduction") as? NSNumber)?.int32Value ?? 0) ?? .balanced
        microphonePublisher.onPush = { [weak self] samples in
            guard let self else { return }
            try self.audioWork.sync {
                guard let engine = self.engine else { return }
                let result = samples.withUnsafeBufferPointer { astation_rtc_push_microphone_audio(engine, $0.baseAddress!, Int32($0.count)) }
                if result != 0 { throw AudioCaptureError.message("RTC microphone publishing failed (\(result)).") }
                if let isSpeaking = self.ownVoice.add(samples) { DispatchQueue.main.async { [weak self] in self?.onOwnSpeaking?(isSpeaking) } }
            }
        }
        microphonePublisher.onError = { [weak self] error in
            guard let self else { return }
            self.muteMic(true)
            self.audioProcessingMessage = error.localizedDescription
            self.onError?(-1, error.localizedDescription)
        }
    }

    deinit {
        microphonePublisher.stop()
        screenCapture?.stop()
        if engine != nil {
            audioWork.sync { astation_rtc_destroy(engine) }
            engine = nil
        }

    }

    // MARK: - Lifecycle

    /// Initialize the RTC engine with the given App ID.
    /// Must be called before joinChannel / leaveChannel / etc.
    func initialize(appId: String, geoFence: RTCGeoFence = .noFence, aiVoice: Bool = false) throws {
        willInitialize?()
        shutDown()

        let ctx = Unmanaged.passUnretained(self).toOpaque()

        var config = AStationRtcConfig()
        // We need to keep the C strings alive for the duration of the create call.
        // The SDK copies them internally, so temporaries from withCString are fine.
        let newEngine: OpaquePointer? = appId.withCString { appIdPtr in
            config.app_id = appIdPtr
            config.token = nil
            config.channel = nil
            config.uid = 0
            config.area_code = geoFence.rawValue
            config.enable_audio = 1
            config.enable_video = 0
            config.custom_audio = 1
            config.ai_voice = aiVoice ? 1 : 0

            var callbacks = AStationRtcCallbacks()
            callbacks.on_audio_frame = { data, samples, channels, sampleRate, ctx in
                guard let ctx = ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                guard let data = data else { return }
                mgr.onAudioFrame?(data, Int(samples), Int(channels), Int(sampleRate))
            }
            callbacks.on_join_success = { channel, uid, ctx in
                guard let ctx = ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                let channelStr = channel.map { String(cString: $0) } ?? ""
                DispatchQueue.main.async {
                    mgr._isInChannel = true
                    mgr._currentChannel = channelStr
                    mgr._currentUid = uid
                    mgr.microphonePublisher.setConnected(true)
                    mgr.onJoinSuccess?(channelStr, uid)
                }
            }
            callbacks.on_leave = { ctx in
                guard let ctx = ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async {
                    mgr.stopScreenShare()
                    mgr._isInChannel = false
                    mgr._currentChannel = nil
                    mgr._currentUid = 0
                    mgr.microphonePublisher.setConnected(false)
                    mgr.onLeave?()
                }
            }
            callbacks.on_error = { code, msg, ctx in
                guard let ctx = ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                let msgStr = msg.map { String(cString: $0) } ?? "Unknown error"
                DispatchQueue.main.async {
                    mgr.onError?(Int(code), msgStr)
                }
            }
            callbacks.on_user_joined = { uid, ctx in
                guard let ctx = ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async {
                    mgr.onUserJoined?(uid)
                }
            }
            callbacks.on_user_left = { uid, ctx in
                guard let ctx = ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async {
                    mgr.onUserLeft?(uid)
                }
            }
            callbacks.on_token_expiring = { ctx in
                guard let ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async { mgr.onTokenRenewalNeeded?() }
            }
            callbacks.on_stream_message = { uid, _, data, length, ctx in
                guard let ctx, let data else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                let copy = Data(bytes: data, count: length)
                DispatchQueue.main.async { mgr.onStreamMessage?(uid, copy) }
            }

            callbacks.on_speaking = { uids, count, ctx in
                guard let ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                let copy = Set(UnsafeBufferPointer(start: uids, count: Int(count)))
                DispatchQueue.main.async { mgr.onSpeaking?(copy) }
            }
            callbacks.on_user_picture = { uid, isOn, ctx in
                guard let ctx else { return }
                let mgr = Unmanaged<RTCManager>.fromOpaque(ctx).takeUnretainedValue()
                DispatchQueue.main.async { mgr.onUserPicture?(uid, isOn != 0) }
            }

            return astation_rtc_create(config, callbacks, ctx)
        }

        guard let created = newEngine else {
            throw RTCError.engineCreationFailed
        }
        audioWork.sync { engine = created }
        self.appId = appId
        self.geoFence = geoFence
        _ = astation_rtc_mute_mic(created, _isMicMuted ? 1 : 0)
        applyNoiseReduction()
        Log.info("[RTCManager] Engine initialized with appId=\(appId) geoFence=\(geoFence.title)")
    }

    /// Takes the engine down. No callback comes after it.
    func shutDown() {
        stopScreenShare()
        if engine != nil {
            microphonePublisher.setConnected(false)
            audioWork.sync { astation_rtc_destroy(engine); engine = nil }
        }
        appId = nil
        _isInChannel = false
        _currentChannel = nil
        _currentUid = 0
    }

    // MARK: - Channel

    func renewToken(_ token: String) {
        guard let engine else { return }
        let result = token.withCString { astation_rtc_renew_token(engine, $0) }
        if result != 0 { onError?(Int(result), "Agora token renewal failed.") }
    }

    /// Nobody but these, for a channel where strangers could be. The first time before it joins.
    func hearOnly(_ uids: Set<UInt32>) {
        guard let engine else { return }
        let result = Array(uids).withUnsafeBufferPointer { astation_rtc_hear_only(engine, $0.baseAddress, Int32($0.count)) }
        if result != 0 { Log.error("[RTCManager] Choosing whom to hear failed: \(result)") }
    }

    func reportSpeaking() {
        if let engine, astation_rtc_report_speaking(engine) != 0 { Log.error("[RTCManager] Nobody will say who speaks") }
    }

    /// Pictures only from these.
    func seeOnly(_ uids: Set<UInt32>) {
        guard let engine else { return }
        let result = Array(uids).withUnsafeBufferPointer { astation_rtc_see_only(engine, $0.baseAddress, Int32($0.count)) }
        if result != 0 { Log.error("[RTCManager] Choosing whose picture to see failed: \(result)") }
    }

    /// Once this user is in the channel.
    @MainActor
    func show(_ uid: UInt32, in view: NSView?) {
        guard let engine else { return }
        let result = astation_rtc_show_user(engine, uid, view.map { Unmanaged.passUnretained($0).toOpaque() })
        if result != 0 { Log.error("[RTCManager] Showing a picture failed: \(result)") }
    }

    /// Join an RTC channel with the given token, channel name, and uid.
    func joinChannel(
        token: String,
        channel: String,
        uid: UInt32,
        joinOptions: RTCJoinOptions = .standard
    ) {
        guard let engine = engine else {
            Log.info("[RTCManager] Cannot join: engine not initialized")
            return
        }
        // Update channel, uid, and token on the engine before joining
        channel.withCString { channelPtr in
            _ = astation_rtc_set_channel(engine, channelPtr, uid)
        }
        token.withCString { tokenPtr in
            _ = astation_rtc_set_token(engine, tokenPtr)
        }
        let encryptionResult = configureEncryption(joinOptions.encryption)
        if encryptionResult != 0 {
            Log.error("[RTCManager] Failed to configure encryption: \(encryptionResult)")
            DispatchQueue.main.async {
                self.onError?(Int(encryptionResult), "Failed to configure channel encryption")
            }
            return
        }
        let result = astation_rtc_join(engine)
        if result == 0 && !_isMicMuted { microphonePublisher.start(deviceUID: microphoneDeviceUID?()) }
        if result != 0 {
            Log.info("[RTCManager] Join failed with code \(result)")
        }
    }

    /// Leave the current RTC channel.
    func leaveChannel() {
        microphonePublisher.setConnected(false)
        guard let engine = engine else {
            Log.info("[RTCManager] Cannot leave: engine not initialized")
            return
        }
        stopScreenShare()
        let result = astation_rtc_leave(engine)
        if result != 0 {
            Log.info("[RTCManager] Leave failed with code \(result)")
        }
    }

    // MARK: - Mic

    /// Mute or unmute the local microphone.
    func muteMic(_ mute: Bool) {
        microphonePublisher.setMuted(mute)
        _isMicMuted = mute
        if !mute { microphonePublisher.start(deviceUID: microphoneDeviceUID?()) }
        guard let engine = engine else {
            Log.info("[RTCManager] Cannot mute: engine not initialized")
            return
        }
        let result = astation_rtc_mute_mic(engine, mute ? 1 : 0)
        if result == 0 {
            _isMicMuted = mute
        }
    }

    /// Explicitly release RTC's mic lease; other consumers retain their own capture.
    func stopMicrophoneCapture() { muteMic(true); microphonePublisher.stop() }

    func setNoiseReduction(_ mode: RTCNoiseReduction) {
        noiseReduction = mode
        defaults.set(mode.rawValue, forKey: "AstationRTCNoiseReduction")
        applyNoiseReduction()
    }

    private func applyNoiseReduction() {
        guard let engine else { return }
        let result = astation_rtc_set_noise_reduction(engine, noiseReduction.rawValue)
        audioProcessingMessage = result == 0 ? nil : "AI noise reduction could not be enabled (\(result)). Standard voice processing remains active."
    }

    // MARK: - Screen Share
#if os(macOS)
    @MainActor
    static func mayCaptureScreen() -> Bool {
        if CGPreflightScreenCaptureAccess() {
            return true
        }
        NSApp.activate(ignoringOtherApps: true)
        let identity = Bundle.main.bundleIdentifier ?? "unbundled executable"
        Log.info("[RTCManager] Screen recording permission not granted. Requesting access for \(identity)...")
        let granted = CGRequestScreenCaptureAccess()
        Log.info("[RTCManager] Screen recording permission request returned: \(granted)")
        if !granted {
            let alert = NSAlert()
            alert.messageText = "Screen Recording Permission Required"
            alert.informativeText =
                "Allow Astation in System Settings > Privacy & Security > Screen & System Audio Recording " +
                "(called Screen Recording on older macOS versions), then quit and reopen Astation. " +
                "macOS may not show another permission prompt after access was denied."
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Cancel")
            NSApp.activate(ignoringOtherApps: true)
            alert.window.makeKeyAndOrderFront(nil)
            if alert.runModal() == .alertFirstButtonReturn,
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
        return granted
    }
#endif

    func screenSources() -> [ScreenShareSource] {
        NSScreen.screens.compactMap { screen in
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let mode = CGDisplayCopyDisplayMode(id.uint32Value) else { return nil }
            return ScreenShareSource(
                id: id.int64Value,
                isPrimary: id.uint32Value == CGMainDisplayID(),
                rectPixels: CGRect(x: 0, y: 0, width: mode.pixelWidth, height: mode.pixelHeight)
            )
        }
    }

    @MainActor
    @discardableResult
    func startScreenShare(displayId: Int64, regionPixels: CGRect? = nil,
                          options: ScreenShareOptions = .load()) async -> Bool {
        guard let engine, _isInChannel else {
            onError?(-1, "Join an Agora channel before sharing your screen.")
            return false
        }
        guard screenCapture == nil else { return _isScreenSharing }
        guard Self.mayCaptureScreen() else { return false }
        guard displayId <= Int64(UInt32.max) else {
            onError?(-1, "Invalid display ID.")
            return false
        }
        let displayID = displayId > 0 ? CGDirectDisplayID(displayId) : CGMainDisplayID()
        do {
            return try await publish(options, on: engine, stopped: { [weak self] error in
                self?.onError?(-1, "Screen capture stopped: \(error.localizedDescription)")
            }) { try await $0.start(displayID: displayID, region: regionPixels, options: options, configurePublication: $1) }
        } catch {
            onError?(-1, "Screen sharing failed: \(error.localizedDescription)")
            return false
        }
    }

    /// For a discussion, which asked for the permission before and says itself what went wrong. Without the computer's sound.
    /// Nothing outside a channel.
    @MainActor
    func shareScreen(_ place: TalkScreen.Place, stopped: @escaping () -> Void) async throws {
        guard let engine, _isInChannel else { return }
        stopScreenShare()
        let options = ScreenShareOptions(captureAudio: false, frameRate: 30)
        _ = try await publish(options, on: engine, stopped: { _ in stopped() }) { try await $0.start(place, options: options, configurePublication: $1) }
    }

    @MainActor
    private func publish(_ options: ScreenShareOptions, on engine: OpaquePointer, stopped: @escaping (Error) -> Void,
                         start: (ScreenShareCapture, (ScreenCaptureLayout) throws -> Void) async throws -> Void) async throws -> Bool {
        let capture = ScreenShareCapture(engine: engine, shown: onScreenPicture)
        screenCapture = capture
        capture.onStop = { [weak self] error in
            self?.stopScreenShare()
            stopped(error)
        }
        do {
            try await start(capture) { layout in
                let result = astation_rtc_start_external_screen_share(
                    engine, Int32(layout.width), Int32(layout.height), Int32(options.frameRate),
                    options.captureAudio ? 1 : 0
                )
                guard result == 0 else { throw ScreenShareCaptureError.publicationFailed(result) }
            }
            guard screenCapture === capture else { return false }
            _isScreenSharing = true
            return true
        } catch {
            // A cancelled start must not tear down a newer capture or a replacement engine.
            guard screenCapture === capture else { return false }
            stopScreenShare()
            throw error
        }
    }

    func stopScreenShare() {
        screenCapture?.stop()
        screenCapture = nil
        if let engine {
            let result = astation_rtc_stop_screen_share(engine)
            if result != 0 { Log.error("[RTCManager] Stop screen share failed: \(result)") }
        }
        _isScreenSharing = false
        ScreenRegionSelector.hideOverlay()
    }

    private func configureEncryption(_ encryption: RTCEncryptionConfiguration?) -> Int32 {
        guard let engine = engine else {
            return -1
        }

        guard let encryption else {
            return astation_rtc_configure_encryption(engine, 0, 0, nil, nil, 0)
        }

        return encryption.key.withCString { keyPtr in
            encryption.saltBytes.withUnsafeBufferPointer { saltBuffer in
                astation_rtc_configure_encryption(
                    engine,
                    1,
                    encryption.mode.rawValue,
                    keyPtr,
                    saltBuffer.baseAddress,
                    Int32(encryption.saltBytes.count)
                )
            }
        }
    }
}
