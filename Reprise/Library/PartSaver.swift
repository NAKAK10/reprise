import AVFoundation

/// Saves a call while it goes on, when Settings or the pill's menu ask for it: asks once, as the first
/// interval is over, and from the answer on adds what's new to the call's folder in the library, a file
/// each interval. The recording itself doesn't know: this only reads the stream it writes. What fails
/// here is tried again with the next part, and the whole call is saved at the end anyway.
@Observable final class PartSaver {
    /// Settings' interval in minutes, 0 for none.
    static let key = "saveDuringCallMinutes"
    static let choices = [3, 5, 10, 15]

    /// This call's interval in minutes, 0 for none.
    var minutes: Int {
        didSet {
            guard minutes != oldValue else { return }
            DebugLog.shared.write("parts", "Saving during the call \(id): \(minutes == 0 ? "off" : "every \(minutes) min")")
            if minutes == 0 { names.withdraw(id) }
            next = end + interval
            schedule()
        }
    }
    /// "Save at the End" was chosen: it isn't asked again during the call.
    private(set) var isDeclined = false

    private let id: Recording.ID
    private let app: MeetingApp?
    private let store: RecordingStore
    private let names: CallNamePrompts
    /// Seconds into the recording now.
    @ObservationIgnored private let position: () -> TimeInterval
    @ObservationIgnored private let rename: (String) -> Void
    /// Once for failures in a row.
    @ObservationIgnored private let failed: (Error) -> Void

    @ObservationIgnored private var isSaved = false
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored private var hasFailed = false
    /// Where the parts in the library end: in seconds, and in the stream.
    @ObservationIgnored private var end: TimeInterval = 0
    @ObservationIgnored private var place = ADTSPlace()
    /// When there's something to do next, in seconds into the recording.
    @ObservationIgnored private var next: TimeInterval
    @ObservationIgnored private var delay = PartSaver.firstDelay
    @ObservationIgnored private var timer: Task<Void, Never>?
    /// The question or the part being worked on, one at a time.
    @ObservationIgnored private var work: Task<Void, Never>?

    /// The encoders are a moment behind the call: a part is cut once its end is likely in the stream.
    private static let slack: TimeInterval = 2
    private static let firstDelay: TimeInterval = 5

    private var interval: TimeInterval { TimeInterval(minutes * 60) }

    init(_ recording: Recording, minutes: Int, store: RecordingStore, names: CallNamePrompts, position: @escaping () -> TimeInterval,
         rename: @escaping (String) -> Void, failed: @escaping (Error) -> Void) {
        (id, app, self.minutes, self.store, self.names) = (recording.id, recording.app, minutes, store, names)
        (self.position, self.rename, self.failed) = (position, rename, failed)
        next = TimeInterval(minutes * 60)
        schedule()
    }

    /// The recording stops: no more parts. The question is taken back, or if it's asked `after` the call too, goes on as that one.
    func stop(asking after: Bool) {
        isStopped = true
        timer?.cancel()
        work?.cancel()
        if after { names.callEnded(id, title: store.current(id)?.title ?? "") } else { names.withdraw(id) }
    }

    /// Once a part on its way to the library is there, or an answer given just now is noted.
    func finished() async { await work?.value }

    /// Where the last whole interval after `end` is over.
    nonisolated static func boundary(after end: TimeInterval, every interval: TimeInterval, at now: TimeInterval) -> TimeInterval {
        end + max(0, ((now - end) / interval).rounded(.down)) * interval
    }

    /// "part-001 (0-3 min).m4a": sorted by name, the parts are in order.
    nonisolated static func fileName(_ number: Int, _ range: ClosedRange<TimeInterval>) -> String {
        let digits = String(number)
        let minutes = [range.lowerBound, range.upperBound].map { String(Int(($0 / 60).rounded())) }.joined(separator: "-")
        return "\(filePrefix)\(String(repeating: "0", count: max(0, 3 - digits.count)))\(digits) (\(minutes) min).m4a"
    }

    nonisolated static let filePrefix = "part-"

    private func schedule() {
        timer?.cancel()
        guard !isStopped, !isDeclined, minutes > 0, work == nil else { return } // the work going on sees to it
        let wait = max(0, next + Self.slack - position())
        timer = Task {
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled else { return }
            work = Task {
                await saveNext()
                work = nil
                schedule()
            }
        }
    }

    private func saveNext() async {
        guard !isStopped, minutes > 0 else { return } // since the timer went off
        if !isSaved {
            switch await names.ask(title: store.current(id)?.title ?? "", recordingID: id, app: app, duringCall: minutes) {
            case .save(let title):
                if let title, !title.isEmpty { rename(title) }
                store.saveDuringCall(id)
                isSaved = true
            case .atTheEnd, .discard:
                // Taken back as the interval was switched off: asked once it's on again.
                if minutes > 0 { isDeclined = true }
            }
        }
        guard isSaved, !isStopped, minutes > 0 else { return }
        let until = Self.boundary(after: end, every: interval, at: position())
        guard until > end else { return next = end + interval }
        do {
            place = try await store.addPart(of: id, from: place, end...until)
            end = until
            next = end + interval
            (delay, hasFailed) = (Self.firstDelay, false)
        } catch is ADTSPlace.Behind {
            // A busy Mac, a full disk, or a lost microphone.
            next = position() - Self.slack + delay
            delay = min(delay * 2, max(interval, Self.firstDelay))
        } catch {
            guard !isStopped else { return }
            next = until + interval // with the next part, as one
            log.error("Couldn't save a part of the call: \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("parts", "Part of \(id) until \(Int(until))s not saved, tried again with the next: \(error.localizedDescription)")
            if !hasFailed { failed(error) }
            hasFailed = true
        }
    }
}

/// A place in an ADTS stream, between two packets: where one part of it ends and the next begins, so
/// that no packet is in both or in neither.
nonisolated struct ADTSPlace: Equatable {
    var packets = 0
    var bytes: UInt64 = 0

    /// The stream isn't as long yet.
    struct Behind: Error {}

    static let framesInPacket = 1024

    /// Copies the packets from here until `end`, in seconds into the stream, and returns where they end
    /// and how long they last. The stream may be written to meanwhile. Throws `Behind` before it's that long.
    // ponytail: AAC decodes a packet with the one before it, so a part's first 21 ms fade in. Only the
    // parts: the finished file is made of the whole stream.
    func copy(_ stream: URL, until end: TimeInterval, into part: URL) throws -> (place: ADTSPlace, seconds: TimeInterval) {
        let rates: [Double] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]
        let source = try FileHandle(forReadingFrom: stream)
        defer { try? source.close() }
        try source.seek(toOffset: bytes)
        try Data().write(to: part)
        let destination = try FileHandle(forWritingTo: part)
        defer { try? destination.close() }

        var place = self
        var rate = 48_000.0
        var unread = Data()
        while true {
            guard let more = try source.read(upToCount: 1 << 20), !more.isEmpty else { throw Behind() }
            unread += more
            let chunk = [UInt8](unread)
            var at = 0, isDone = false
            while at + 7 <= chunk.count {
                guard chunk[at] == 0xFF, chunk[at + 1] & 0xF0 == 0xF0, rates.indices.contains(Int(chunk[at + 2] >> 2 & 0xF)) else { throw CocoaError(.fileReadCorruptFile) }
                rate = rates[Int(chunk[at + 2] >> 2 & 0xF)]
                if place.packets >= Int(end * rate) / Self.framesInPacket {
                    isDone = true
                    break
                }
                let length = Int(chunk[at + 3] & 3) << 11 | Int(chunk[at + 4]) << 3 | Int(chunk[at + 5]) >> 5
                guard length > 7 else { throw CocoaError(.fileReadCorruptFile) }
                guard at + length <= chunk.count else { break }
                at += length
                place.packets += 1
            }
            place.bytes += UInt64(at)
            try destination.write(contentsOf: chunk[..<at])
            unread = Data(chunk[at...])
            if isDone { return (place, Double((place.packets - packets) * Self.framesInPacket) / rate) }
        }
    }
}
