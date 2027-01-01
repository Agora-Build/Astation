import AppKit
import CoreMedia
import CoreVideo
import ScreenCaptureKit
import CStationCore

struct ScreenShareOptions: Equatable {
    var captureAudio = false
    var frameRate = 60

    static func load(from defaults: UserDefaults = .standard) -> ScreenShareOptions {
        let fps = defaults.integer(forKey: "screenShare.frameRate")
        return ScreenShareOptions(
            captureAudio: defaults.bool(forKey: "screenShare.captureAudio"),
            frameRate: fps == 30 ? 30 : 60
        )
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(captureAudio, forKey: "screenShare.captureAudio")
        defaults.set(frameRate, forKey: "screenShare.frameRate")
    }
}

struct ScreenCaptureLayout: Equatable {
    let sourceRect: CGRect
    let width: Int
    let height: Int

    // The region selector uses native pixels; ScreenCaptureKit's sourceRect uses points.
    static func make(points: CGSize, pixels: CGSize, region: CGRect?) throws -> ScreenCaptureLayout {
        guard points.width > 0, points.height > 0, pixels.width >= 2, pixels.height >= 2 else {
            throw ScreenShareCaptureError.invalidRegion
        }
        let bounds = CGRect(origin: .zero, size: pixels)
        let clipped = (region ?? bounds).intersection(bounds)
        guard !clipped.isNull, clipped.width >= 2, clipped.height >= 2 else {
            throw ScreenShareCaptureError.invalidRegion
        }
        // H.264/NV12 requires even dimensions. Trim at most one pixel; never downscale.
        let width = Int(clipped.width) & ~1
        let height = Int(clipped.height) & ~1
        return ScreenCaptureLayout(
            sourceRect: CGRect(
                x: clipped.minX * points.width / pixels.width,
                y: clipped.minY * points.height / pixels.height,
                width: CGFloat(width) * points.width / pixels.width,
                height: CGFloat(height) * points.height / pixels.height
            ),
            width: width,
            height: height
        )
    }

    /// The whole of it, in no more pixels than Full HD has: Agora counts a larger picture at a higher price.
    static func fullHD(_ points: CGSize, scale: CGFloat) throws -> ScreenCaptureLayout {
        let pixels = points.width * scale * points.height * scale
        guard pixels >= 4 else { throw ScreenShareCaptureError.invalidRegion }
        let scale = scale * min(1, (1920 * 1080 / pixels).squareRoot())
        return ScreenCaptureLayout(sourceRect: CGRect(origin: .zero, size: points), width: max(2, Int(points.width * scale) & ~1), height: max(2, Int(points.height * scale) & ~1))
    }
}

enum ScreenShareCaptureError: LocalizedError {
    case displayUnavailable
    case windowUnavailable
    case invalidRegion
    case publicationFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .displayUnavailable: return "The selected display is no longer available."
        case .windowUnavailable: return "The selected window is no longer open."
        case .invalidRegion: return "The selected capture region is outside the display."
        case .publicationFailed(let code): return "Agora could not publish the screen (code \(code))."
        }
    }
}

final class ScreenShareCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    struct Statistics {
        var videoFrames = 0
        var audioPackets = 0
        var width = 0
        var height = 0
    }

    private let engine: OpaquePointer
    private let queue = DispatchQueue(label: "build.agora.astation.screen-share", qos: .userInteractive)
    private var stream: SCStream?
    private var invalidated = false
    private var acceptsFrames = false
    private var timestampOffsetMs: Double = 0
    private var audioPacketizer = ScreenAudioPacketizer()
    private var reportedPushError = false
    private var statistics = Statistics()
    private var last: (picture: CVPixelBuffer, at: Int64)?
    private var repeats: DispatchSourceTimer?
    private let shown: ((CMSampleBuffer) -> Void)?
    var onStop: ((Error) -> Void)?

    func snapshotStatistics() -> Statistics { queue.sync { statistics } }

    /// `shown` gets each picture too, for this Mac's own window.
    init(engine: OpaquePointer, shown: ((CMSampleBuffer) -> Void)? = nil) {
        (self.engine, self.shown) = (engine, shown)
    }

    @MainActor
    func start(displayID: CGDirectDisplayID, region: CGRect?, options: ScreenShareOptions,
               configurePublication: (ScreenCaptureLayout) throws -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !invalidated else { throw CancellationError() }
        guard let display = content.displays.first(where: { $0.displayID == displayID }),
              let mode = CGDisplayCopyDisplayMode(displayID) else {
            throw ScreenShareCaptureError.displayUnavailable
        }
        let layout = try ScreenCaptureLayout.make(
            points: CGSize(width: display.width, height: display.height),
            pixels: CGSize(width: mode.pixelWidth, height: mode.pixelHeight),
            region: region
        )
        let excluded = content.windows.filter { $0.owningApplication?.processID == getpid() }
        let filter = SCContentFilter(display: display, excludingWindows: excluded)
        try await start(filter, layout: layout, region: layout.sourceRect, options: options, configurePublication: configurePublication)
    }

    /// For the people in a discussion: a window, or the whole display with Astation's own windows.
    @MainActor
    func start(_ place: TalkScreen.Place, options: ScreenShareOptions, configurePublication: (ScreenCaptureLayout) throws -> Void) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard !invalidated else { throw CancellationError() }
        let filter: SCContentFilter
        switch place {
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw ScreenShareCaptureError.windowUnavailable }
            filter = SCContentFilter(desktopIndependentWindow: window)
        case .display(let id, let bar):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { throw ScreenShareCaptureError.displayUnavailable }
            filter = SCContentFilter(display: display, excludingWindows: content.windows.filter { $0.windowID == bar })
        }
        let layout = try ScreenCaptureLayout.fullHD(filter.contentRect.size, scale: CGFloat(filter.pointPixelScale))
        // A still picture makes no frames, and who joins later would see nothing.
        let repeats = DispatchSource.makeTimerSource(queue: queue)
        repeats.schedule(deadline: .now() + 1, repeating: 1)
        repeats.setEventHandler { [weak self] in self?.pushAgain() }
        repeats.activate()
        self.repeats = repeats
        try await start(filter, layout: layout, region: nil, options: options, configurePublication: configurePublication)
    }

    @MainActor
    private func start(_ filter: SCContentFilter, layout: ScreenCaptureLayout, region: CGRect?, options: ScreenShareOptions,
                       configurePublication: (ScreenCaptureLayout) throws -> Void) async throws {
        let config = SCStreamConfiguration()
        config.width = layout.width
        config.height = layout.height
        if let region { config.sourceRect = region }
        config.scalesToFit = region == nil
        config.ignoreShadowsSingleWindow = true
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(options.frameRate))
        // One is kept to push it again.
        config.queueDepth = repeats == nil ? 3 : 4
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.showsCursor = true
        config.capturesAudio = options.captureAudio
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48000
        config.channelCount = 2

        try configurePublication(layout)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        self.stream = stream
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if options.captureAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
        queue.sync {
            timestampOffsetMs = Double(astation_rtc_monotonic_time_ms(engine)) -
                CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock())) * 1000
            acceptsFrames = true
        }
        try await stream.startCapture()
        guard !invalidated else {
            try? await stream.stopCapture()
            throw CancellationError()
        }
        Log.info("[ScreenShare] Screen sharing started: \(layout.width)x\(layout.height), target \(options.frameRate) fps, system audio \(options.captureAudio ? "on" : "off")")
    }

    // Drain pending callbacks before the owning RTC engine is left or destroyed.
    func stop() {
        invalidated = true
        repeats?.cancel()
        queue.sync { acceptsFrames = false; last = nil }
        if let stream {
            self.stream = nil
            Task { try? await stream.stopCapture() }
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.invalidated else { return }
            self.onStop?(error)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard acceptsFrames, sampleBuffer.isValid else { return }
        let timestamp = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer)) * 1000 + timestampOffsetMs
        guard timestamp.isFinite else { return }
        var result: Int32 = 0
        switch type {
        case .screen:
            guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                  let status = attachments.first?[.status] as? Int,
                  status == SCFrameStatus.complete.rawValue,
                  let pixelBuffer = sampleBuffer.imageBuffer else { return }
            result = push(pixelBuffer, at: Int64(timestamp))
            shown?(sampleBuffer)
            if repeats != nil { last = (pixelBuffer, Int64(timestamp)) }
            if result == 0 {
                statistics.videoFrames += 1
                statistics.width = CVPixelBufferGetWidth(pixelBuffer)
                statistics.height = CVPixelBufferGetHeight(pixelBuffer)
            }
        case .audio:
            guard let pcm = ScreenAudioPCM.decode(sampleBuffer) else { return }
            audioPacketizer.append(pcm, timestampMs: timestamp) { packet, time in
                result = packet.withUnsafeBufferPointer {
                    astation_rtc_push_screen_audio(engine, $0.baseAddress, 480, Int64(time))
                }
                if result == 0 { statistics.audioPackets += 1 }
            }
        default: return
        }
        if result != 0, !reportedPushError {
            reportedPushError = true
            Log.error("[ScreenShare] Agora rejected a captured frame: \(result)")
        }
    }

    private func push(_ picture: CVPixelBuffer, at time: Int64) -> Int32 {
        astation_rtc_push_screen_video(engine, Unmanaged.passUnretained(picture).toOpaque(),
            Int32(CVPixelBufferGetWidth(picture)), Int32(CVPixelBufferGetHeight(picture)), time)
    }

    private func pushAgain() {
        guard acceptsFrames, let last else { return }
        let now = astation_rtc_monotonic_time_ms(engine)
        guard now - last.at >= 1_000 else { return }
        _ = push(last.picture, at: now)
        self.last?.at = now
    }
}

enum ScreenAudioPCM {
    static func quantize(_ value: Float) -> Int16 {
        guard value.isFinite else { return 0 }
        return Int16(max(-1, min(1, value)) * 32767)
    }

    static func decode(_ sampleBuffer: CMSampleBuffer) -> [Int16]? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              asbd.mSampleRate == 48000, asbd.mChannelsPerFrame == 2,
              asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32 else { return nil }
        var requiredSize = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &requiredSize, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: nil
        ) == noErr, requiredSize > 0 else { return nil }
        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: requiredSize, alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        let list = storage.assumingMemoryBound(to: AudioBufferList.self)
        var block: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil,
            bufferListOut: list, bufferListSize: requiredSize,
            blockBufferAllocator: nil, blockBufferMemoryAllocator: nil, flags: 0,
            blockBufferOut: &block
        ) == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        let count = CMSampleBufferGetNumSamples(sampleBuffer)
        let planar = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved != 0
        guard buffers.count == (planar ? 2 : 1), buffers.allSatisfy({
            $0.mData != nil && Int($0.mDataByteSize) >= count * (planar ? 1 : 2) * MemoryLayout<Float>.size
        }) else { return nil }
        return withExtendedLifetime(block) {
            let left = buffers[0].mData!.assumingMemoryBound(to: Float.self)
            let right = planar ? buffers[1].mData!.assumingMemoryBound(to: Float.self) : left
            var pcm = [Int16](repeating: 0, count: count * 2)
            for index in 0..<count {
                pcm[index * 2] = quantize(left[planar ? index : index * 2])
                pcm[index * 2 + 1] = quantize(right[planar ? index : index * 2 + 1])
            }
            return pcm
        }
    }
}

struct ScreenAudioPacketizer {
    private var pending: [Int16] = []
    private var nextTimestampMs: Double = 0

    mutating func append(_ pcm: [Int16], timestampMs: Double,
                         emit: (ArraySlice<Int16>, Double) -> Void) {
        let expected = nextTimestampMs + Double(pending.count / 2) / 48
        if pending.isEmpty || abs(timestampMs - expected) > 30 {
            pending.removeAll(keepingCapacity: true)
            nextTimestampMs = timestampMs
        }
        pending.append(contentsOf: pcm)
        var offset = 0
        while pending.count - offset >= 960 {
            emit(pending[offset..<(offset + 960)], nextTimestampMs)
            nextTimestampMs += 10
            offset += 960
        }
        if offset > 0 { pending.removeFirst(offset) }
    }
}
