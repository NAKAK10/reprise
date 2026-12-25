import AVFoundation
import ScreenCaptureKit
import Synchronization
import VideoToolbox

/// Records one display at a time (minus Reprise's own windows) to a HEVC movie
/// without sound, from the start of the call or from any moment of it: the store gives it the
/// call's sound from `audio.m4a` when the recording stops, so nothing captures the microphone or
/// the Mac's sound a second time.
///
/// It can be paused and go on as often as asked, in the same movie. While it's paused nothing is
/// captured and the movie is black, so the picture stays in step with the sound.
///
/// Its own writer, because `SCRecordingOutput` takes no bitrate: it wrote 9–47 Mbit/s where
/// HEVC at quality 0.65 writes 0.5–6 and looks the same. The movie goes to disk in 5-second
/// fragments, so a crash costs only its last seconds.
nonisolated class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// macOS stopped the capture before `stop()`: a display went away, or someone stopped it from the menu bar.
    var onStop: @Sendable (Error) -> Void = { _ in }
    private var stream: SCStream?
    private var config: SCStreamConfiguration?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    /// The frames come in on it, and what they change is changed on it.
    let queue = DispatchQueue(label: "dev.nikiomori.reprise.screen", qos: .userInitiated)
    private let started = Mutex<UInt64?>(nil)
    /// The sound was recorded without the screen until now: the movie begins with a black frame, which
    /// the store keeps on for that long, instead of the first picture.
    var startsBlack = false
    /// Frames that still come in don't count.
    private var isPaused = false
    private var pauses = 0
    private var black: CVPixelBuffer?
    /// The picture a busy encoder didn't take, until it does or a newer one comes.
    private var missed: CVPixelBuffer?
    /// The last frame's time, or when the movie last went on. A frame has to come after it.
    private var lastFrame = CMTime.invalid

    /// Host time of the movie's first frame.
    var startHostTime: UInt64? { started.withLock { $0 } }

    class var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Records the display asked for. Without one, it's the one that shows the call, otherwise the one
    /// with the menu bar. Returns the one it is.
    func start(url: URL, showing app: MeetingApp?, on asked: Display.ID?) async throws -> Display.ID {
        let (display, filter) = try await Self.pick(asked, showing: app)

        // Native resolution, capped: past 2560 pixels a call's picture gains little but size.
        var size = CGSize(width: filter.contentRect.width * CGFloat(filter.pointPixelScale),
                          height: filter.contentRect.height * CGFloat(filter.pointPixelScale))
        let scale = min(1, 2560 / max(size.width, size.height))
        size = CGSize(width: size.width * scale, height: size.height * scale)

        let config = SCStreamConfiguration()
        config.width = Int(size.width) & ~1
        config.height = Int(size.height) & ~1
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.showsCursor = true
        config.scalesToFit = true // a display switched to later fills the movie, undistorted, with black bars around it
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange // what the encoder takes, at 3/8 the memory of BGRA

        self.config = config

        try open(url, width: config.width, height: config.height)
        try await capture(filter, config)
        return display
    }

    /// The movie, with no frame yet.
    func open(_ url: URL, width: Int, height: Int) throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoQualityKey: 0.65,
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalDurationKey: 4, // seeking never decodes more than 4 s
                kVTCompressionPropertyKey_RealTime as String: true,
            ] as [String: Any],
        ])
        input.expectsMediaDataInRealTime = true
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        (self.writer, self.input) = (writer, input)
    }

    private func capture(_ filter: SCContentFilter, _ config: SCStreamConfiguration) async throws {
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        queue.async { self.goOn() } // before its first frame: while the screen stands still, there's no other
        do { try await stream.startCapture() } catch {
            queue.async { self.goBlack() }
            throw error
        }
        self.stream = stream
    }

    /// Stops the capture, and the movie goes on black.
    func pause() async {
        queue.async { self.goBlack() } // at once: macOS takes a moment to stop the capture
        guard let stream else { return }
        self.stream = nil
        try? await stream.stopCapture()
    }

    /// Goes on in the same movie, at the size it began with, with a display picked as at the start. If
    /// that throws, the movie stays black.
    func resume(showing app: MeetingApp?, on asked: Display.ID?) async throws -> Display.ID {
        let (display, filter) = try await Self.pick(asked, showing: app)
        guard let config else { throw CancellationError() }
        try await capture(filter, config)
        return display
    }

    private static func pick(_ asked: Display.ID?, showing app: MeetingApp?) async throws -> (Display.ID, SCContentFilter) {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displays = content.displays.map { Display(id: $0.displayID) }
        let windows = app.map { app in content.windows.filter { $0.windowLayer == 0 && $0.owningApplication?.bundleIdentifier == app.id } } ?? []
        let tabTitle = await MainActor.run { app?.isBrowser == true ? app?.page : nil }
        let call = Display.showingCall(in: windows.map { ($0.title, $0.frame) }, tabTitle: tabTitle, among: displays)
        guard let display = Display.pick(asked, call: call, main: CGMainDisplayID(), among: displays),
              let filter = Self.filter(for: display, in: content) else {
            throw Failure("The display isn't connected.")
        }
        return (display, filter)
    }

    /// Everything on the display but Reprise's own windows.
    private static func filter(for id: Display.ID, in content: SCShareableContent) -> SCContentFilter? {
        guard let display = content.displays.first(where: { $0.displayID == id }) else { return nil }
        return SCContentFilter(display: display, excludingApplications: content.applications.filter { $0.processID == getpid() }, exceptingWindows: [])
    }

    /// Goes on with another display in the same movie, at the size it began with. If that throws, the
    /// one recorded so far goes on.
    func move(to display: Display.ID) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let filter = Self.filter(for: display, in: content) else { throw Failure("The display isn't connected.") }
        guard let stream else { throw CancellationError() } // stopped meanwhile
        try await stream.updateContentFilter(filter)
    }

    func stop() async {
        guard let writer, let input else { return }
        if let stream {
            self.stream = nil
            try? await stream.stopCapture()
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            queue.async { // the last frame is in, and no black one comes after it
                (self.writer, self.input) = (nil, nil)
                done.resume()
            }
        }
        // A screen that stood still at the end, or a pause, still lasts until now.
        if startHostTime != nil { writer.endSession(atSourceTime: max(lastFrame, Self.now)) }
        input.markAsFinished()
        await writer.finishWriting()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Only frames with new pixels: while the screen stands still, ScreenCaptureKit sends empty ones.
        // Read in place: bridged to Swift dictionaries, each frame's attachments took half this method's time.
        guard type == .screen,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as NSArray?)?.firstObject as? NSDictionary,
              (info[SCStreamFrameInfo.status.rawValue] as? NSNumber)?.intValue == SCFrameStatus.complete.rawValue else { return }
        add(buffer)
    }

    /// On `queue`.
    func add(_ buffer: CMSampleBuffer) {
        guard !isPaused, let writer, let input, let image = CMSampleBufferGetImageBuffer(buffer) else { return }
        let time = buffer.presentationTimeStamp
        if startHostTime == nil {
            black = Self.black(like: image)
            let first = startsBlack && black != nil ? time - CMTime(value: 33, timescale: 1000) : time
            writer.startSession(atSourceTime: first)
            started.withLock { $0 = CMClockConvertHostTimeToSystemUnits(first) }
            if startsBlack, let black { append(black, at: first) }
        }
        // A screen that stands still can come with the time it last changed, in the pause or before it:
        // it shows from now. A time that goes back would fail the whole movie.
        if input.isReadyForMoreMediaData, !lastFrame.isValid || time > lastFrame {
            input.append(buffer)
            lastFrame = time
            missed = nil
        } else {
            let isWaiting = missed != nil
            missed = image
            if !isWaiting { addMissed() }
        }
    }

    /// A busy encoder never stalls capture, but it's asked again: with the screen standing still, no
    /// other frame comes, and the movie would stay black, or a picture behind.
    private func addMissed() {
        guard !isPaused, let image = missed else { return }
        if append(image, at: Self.now) { missed = nil } else { queue.asyncAfter(deadline: .now() + 0.05) { self.addMissed() } }
    }

    /// False if the encoder is busy.
    @discardableResult private func append(_ image: CVPixelBuffer, at time: CMTime) -> Bool {
        guard let input, input.isReadyForMoreMediaData else { return false }
        var newFormat: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &newFormat)
        guard let format = newFormat else { return true } // no use trying again at once
        let time = lastFrame.isValid ? max(time, lastFrame + CMTime(value: 1, timescale: 1000)) : time // should a frame ever come from ahead of the clock
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var newFrame: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &newFrame)
        guard let frame = newFrame else { return true }
        input.append(frame)
        lastFrame = time
        return true
    }

    private static var now: CMTime { CMClockGetTime(CMClockGetHostTimeClock()) }

    /// On `queue`. The next frame ends the black.
    func goOn() {
        isPaused = false
        if startHostTime != nil { lastFrame = max(lastFrame, Self.now) }
    }

    /// On `queue`. Black from now until a frame comes in after `goOn()`.
    func goBlack() {
        isPaused = true
        missed = nil
        pauses += 1
        addBlack(pauses)
    }

    /// One black frame would do, but the movie is only written to disk as frames come: with one every
    /// few seconds, a crash in a long pause costs no more of it than at any other time.
    private func addBlack(_ pause: Int) {
        guard isPaused, pause == pauses, input != nil, let black else { return }
        // Until it's in, the last picture stays on: a busy encoder is asked again soon.
        let added = append(black, at: Self.now)
        queue.asyncAfter(deadline: .now() + (added ? 5 : 0.05)) { self.addBlack(pause) }
    }

    /// As large as `frame`, and with its color space, which the movie takes from its first frame.
    private static func black(like frame: CVPixelBuffer) -> CVPixelBuffer? {
        var new: CVPixelBuffer?
        CVPixelBufferCreate(nil, CVPixelBufferGetWidth(frame), CVPixelBufferGetHeight(frame), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &new)
        guard let made = new, CVPixelBufferLockBaseAddress(made, []) == kCVReturnSuccess else { return nil }
        for (plane, value) in [(0, 16), (1, 128)] as [(Int, Int32)] { // no light, no color
            memset(CVPixelBufferGetBaseAddressOfPlane(made, plane)!, value, CVPixelBufferGetBytesPerRowOfPlane(made, plane) * CVPixelBufferGetHeightOfPlane(made, plane))
        }
        CVPixelBufferUnlockBaseAddress(made, [])
        CVBufferPropagateAttachments(frame, made)
        return made
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        guard self.stream === stream else { return } // the stop Reprise asked for
        self.stream = nil
        queue.async { self.goBlack() }
        onStop(error)
    }
}
