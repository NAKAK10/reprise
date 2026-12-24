import AVFoundation
import ScreenCaptureKit
import Synchronization
import VideoToolbox

/// Records one display at a time (minus Reprise's own windows) to a HEVC movie
/// without sound, from the start of the call or from any moment of it: the store gives it the
/// call's sound from `audio.m4a` when the recording stops, so nothing captures the microphone or
/// the Mac's sound a second time.
///
/// Its own writer, because `SCRecordingOutput` takes no bitrate: it wrote 9–47 Mbit/s where
/// HEVC at quality 0.65 writes 0.5–6 and looks the same. The movie goes to disk in 5-second
/// fragments, so a crash costs only its last seconds.
nonisolated class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// macOS stopped the capture before `stop()`: a display went away, or someone stopped it from the menu bar.
    var onStop: @Sendable (Error) -> Void = { _ in }
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private let queue = DispatchQueue(label: "dev.nikiomori.reprise.screen", qos: .userInitiated)
    private let started = Mutex<UInt64?>(nil)

    /// Host time of the movie's first frame.
    var startHostTime: UInt64? { started.withLock { $0 } }

    class var hasPermission: Bool { CGPreflightScreenCaptureAccess() }

    /// Records the display asked for. Without one, it's the one that shows the call, otherwise the one
    /// with the menu bar. Returns the one it is.
    func start(url: URL, showing app: MeetingApp?, on asked: Display.ID?) async throws -> Display.ID {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let displays = content.displays.map { Display(id: $0.displayID) }
        let windows = app.map { app in content.windows.filter { $0.windowLayer == 0 && $0.owningApplication?.bundleIdentifier == app.id } } ?? []
        let tabTitle = await MainActor.run { app?.isBrowser == true ? app?.page : nil }
        let call = Display.showingCall(in: windows.map { ($0.title, $0.frame) }, tabTitle: tabTitle, among: displays)
        guard let display = Display.pick(asked, call: call, main: CGMainDisplayID(), among: displays),
              let filter = Self.filter(for: display, in: content) else {
            throw Failure("The display isn't connected.")
        }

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

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(value: 5, timescale: 1)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: config.width,
            AVVideoHeightKey: config.height,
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

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
        return display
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
        guard let stream, let writer, let input else { return }
        self.stream = nil
        try? await stream.stopCapture()
        await withCheckedContinuation { done in queue.async { done.resume() } } // the last frame is in
        // A screen that stood still at the end still lasts until now.
        if startHostTime != nil { writer.endSession(atSourceTime: CMClockGetTime(CMClockGetHostTimeClock())) }
        input.markAsFinished()
        await writer.finishWriting()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer buffer: CMSampleBuffer, of type: SCStreamOutputType) {
        // Only frames with new pixels: while the screen stands still, ScreenCaptureKit sends empty ones.
        // Read in place: bridged to Swift dictionaries, each frame's attachments took half this method's time.
        guard type == .screen, let writer, let input,
              let info = (CMSampleBufferGetSampleAttachmentsArray(buffer, createIfNecessary: false) as NSArray?)?.firstObject as? NSDictionary,
              (info[SCStreamFrameInfo.status.rawValue] as? NSNumber)?.intValue == SCFrameStatus.complete.rawValue else { return }
        if startHostTime == nil {
            writer.startSession(atSourceTime: buffer.presentationTimeStamp)
            started.withLock { $0 = CMClockConvertHostTimeToSystemUnits(buffer.presentationTimeStamp) }
        }
        if input.isReadyForMoreMediaData { input.append(buffer) } // a busy encoder drops a frame, never stalls capture
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        if self.stream != nil { onStop(error) } // not the stop Reprise asked for
    }
}
