import AVFoundation
import AppKit
import CoreSpotlight
import Darwin
import EventKit

/// One recorded call. Lives in its own folder:
/// `~/Movies/Reprise/<id>/{recording.json, audio.m4a, you.m4a or .wav, them.m4a or .wav, screen.mov, transcript.txt, transcript.json}`
/// Until it's saved, the folder is in the app's own folder on this Mac, not in the library.
/// While recording, audio goes to `audio.aac` (ADTS), which stays playable even if the app is
/// killed mid-call; it's repackaged into `audio.m4a` when the recording stops.
struct Recording: Codable, Identifiable, Equatable {
    var id: String // folder name, e.g. "2026-10-06 21.30.12 Zoom"; out of the library, after the folder it's in: "unsaved/…"
    var title: String
    var app: MeetingApp?
    let startedAt: Date
    var duration: TimeInterval
    var hasVideo: Bool
    /// Seconds into the audio where the screen recording starts. The movie, recorded without sound,
    /// gets all of the audio, and its picture from there.
    var movieStart: TimeInterval?
    /// Moments marked during the call, in seconds into the audio (and the movie, which has all of it).
    var marks: [TimeInterval]?
    /// Who else was invited to the calendar event the call belongs to.
    var participants: [String]?
    /// In Favorites. Not written when it isn't.
    var favorite: Bool?
    /// When "Don't Save" was chosen, in seconds since 1970: a date is written in whole seconds, and
    /// two calls discarded within one would lose their order. Not written for a call in the library.
    var discardedAt: TimeInterval?
    /// Saved while it goes on: where the finished call goes, and what's there of it already. Only the
    /// store changes it. Not written for a call in the library.
    var parts: Parts?

    nonisolated struct Parts: Codable, Equatable {
        /// The name of the call's folder in the library.
        var folder: String
        /// The library that folder was made in; none until it is.
        var library: String?
        /// The sound so far: files of Reprise's own, to delete once the finished call is there. Noted before they are.
        var files: [String] = []
    }

    /// A folder's name has no "/": an ID with one is in the app's own folder.
    var folder: URL { (id.contains("/") ? RecordingStore.local : RecordingStore.root).appending(path: id, directoryHint: .isDirectory) }
    /// Not in the library: being recorded or asked about, or waiting for the library to take it.
    var isUnsaved: Bool { id.hasPrefix("\(RecordingStore.unsavedFolder)/") }
    /// "Don't Save" was chosen for it, and it's among the calls kept to restore.
    var isDiscarded: Bool { id.hasPrefix("\(RecordingStore.discardedFolder)/") }
    var finalAudioURL: URL { folder.appending(path: "audio.m4a") }
    var partialAudioURL: URL { folder.appending(path: "audio.aac") }
    /// Whichever audio file exists: the finished `.m4a`, or the in-progress stream.
    var audioURL: URL { FileManager.default.fileExists(atPath: partialAudioURL.path) ? partialAudioURL : finalAudioURL }
    /// Each side on its own, when Settings ask for it: your microphone, then everyone else. As AAC,
    /// a crash-safe stream while recording, repackaged when it stops.
    var tracks: [(partial: URL, final: URL)] {
        ["you", "them"].map { (folder.appending(path: "\($0).aac"), folder.appending(path: "\($0).m4a")) }
    }
    /// The sides uncompressed, as WAV, whole as they're written.
    var losslessTracks: [URL] { ["you", "them"].map { folder.appending(path: "\($0).wav") } }
    /// The sides as saved, in whichever format; none for a call recorded without them.
    var sides: [URL]? {
        [losslessTracks, tracks.map(\.final)].first { $0.allSatisfy { FileManager.default.fileExists(atPath: $0.path) } }
    }
    var videoURL: URL { folder.appending(path: "screen.mov") }
    var transcriptURL: URL { folder.appending(path: "transcript.txt") }
    /// The transcript phrase by phrase, with who said it and when: from separate tracks or a service that tells voices apart.
    var segmentsURL: URL { folder.appending(path: "transcript.json") }
    // ponytail: a call trashed in Finder keeps its clones' space until macOS clears the temporary
    // folder (3 days unused). Clear this folder for calls gone at reload if that's too late.
    /// The clones Share and dragging out hand over under the title. Trashing the call removes them.
    var copiesFolder: URL { Self.copies.appending(path: id, directoryHint: .isDirectory) }
    static let copies = FileManager.default.temporaryDirectory.appending(path: "reprise-calls", directoryHint: .isDirectory)
}

/// Names a call after the calendar event it belongs to, when Settings ask for it.
enum CalendarEvents {
    static let key = "calendarTitles"
    /// Made on first use: with the setting off, Reprise never talks to the calendar.
    private static let store = EKEventStore()

    static var isAllowed: Bool { EKEventStore.authorizationStatus(for: .event) == .fullAccess }

    static func requestAccess() async -> Bool { (try? await store.requestFullAccessToEvents()) ?? false }

    static func event(at date: Date) -> EKEvent? {
        guard UserDefaults.standard.bool(forKey: key), isAllowed else { return nil }
        let events = store.events(matching: store.predicateForEvents(withStart: date.addingTimeInterval(-12 * 3600), end: date + early, calendars: nil))
        return event(at: date, among: events)
    }

    /// Everyone invited but you and the rooms: by name, or by address when the invitation has no name.
    static func participants(of event: EKEvent) -> [String] {
        (event.attendees ?? [])
            .filter { !$0.isCurrentUser && ![.room, .resource].contains($0.participantType) }
            .compactMap { $0.name ?? $0.url.absoluteString.split(separator: "mailto:").last.map(String.init) }
    }

    /// A call joined a few minutes early belongs to the event about to start.
    private static let early: TimeInterval = 10 * 60

    /// The event going on at `date`, or about to start: the one whose start is nearest. Not all-day
    /// ones, and not those you declined.
    static func event(at date: Date, among events: [EKEvent]) -> EKEvent? {
        events
            .filter { !$0.isAllDay && $0.startDate <= date + early && $0.endDate > date && $0.attendees?.first(where: \.isCurrentUser)?.participantStatus != .declined }
            .min { abs($0.startDate.timeIntervalSince(date)) < abs($1.startDate.timeIntervalSince(date)) }
    }
}

@Observable final class RecordingStore {
    /// The library: the folder chosen in Settings, or Movies › Reprise. Changes only with the
    /// choice, never under a recording. `REPRISE_ROOT` points a development build at a scratch library.
    private(set) static var root = chosenRoot()
    nonisolated static let defaultRoot = URL.moviesDirectory.appending(path: "Reprise", directoryHint: .isDirectory)
    /// A bookmark, as Finder's aliases: the folder moved or renamed in Finder is still the library.
    nonisolated private static let rootKey = "libraryFolder"

    /// The app's own folder, always on this Mac: the library may be synced to a cloud, and what isn't
    /// saved mustn't get there. Beside a scratch library, not in it.
    nonisolated static let local: URL = {
        guard let scratch = ProcessInfo.processInfo.environment["REPRISE_ROOT"] else {
            return .applicationSupportDirectory.appending(path: "Reprise", directoryHint: .isDirectory)
        }
        let library = URL(filePath: scratch, directoryHint: .isDirectory)
        return library.deletingLastPathComponent().appending(path: "\(library.lastPathComponent)-app", directoryHint: .isDirectory)
    }()
    /// In `local`: the calls being recorded, asked about, or waiting for the library to take them.
    nonisolated static let unsavedFolder = "unsaved"
    /// In `local`: the calls "Don't Save" was chosen for.
    nonisolated fileprivate static let discardedFolder = "discarded"

    nonisolated private static func chosenRoot() -> URL {
        if let scratch = ProcessInfo.processInfo.environment["REPRISE_ROOT"] { return URL(filePath: scratch, directoryHint: .isDirectory) }
        guard let bookmark = UserDefaults.standard.data(forKey: rootKey) else { return defaultRoot }
        // On a disk that isn't there now: still the library. The calls wait for it in the app's folder.
        guard let (folder, isStale) = resolve(bookmark) else { return lastPath(of: bookmark) ?? defaultRoot }
        if isStale, let fresh = try? folder.bookmarkData() { UserDefaults.standard.set(fresh, forKey: rootKey) }
        return folder
    }

    /// Where the bookmarked folder is now, if it's there. Stale: it moved, and the bookmark should say where to.
    nonisolated static func resolve(_ bookmark: Data) -> (folder: URL, isStale: Bool)? {
        var isStale = false
        guard let folder = try? URL(resolvingBookmarkData: bookmark, options: .withoutUI, bookmarkDataIsStale: &isStale),
              FileManager.default.fileExists(atPath: folder.path),
              // A bookmark follows its folder to the Trash too: calls saved there would go with it.
              Set(folder.pathComponents).isDisjoint(with: [".Trash", ".Trashes"]) else { return nil }
        return (folder, isStale)
    }

    /// Where the bookmarked folder was, whether it's there or not.
    nonisolated static func lastPath(of bookmark: Data) -> URL? {
        URL.resourceValues(forKeys: [.pathKey], fromBookmarkData: bookmark)?.path.map { URL(filePath: $0, directoryHint: .isDirectory) }
    }

    /// Looks for a library that wasn't there: its disk may be back, under another name even.
    func findLibrary() async {
        let current = Self.root
        let found = await Task.detached { FileManager.default.fileExists(atPath: current.path) ? current : Self.chosenRoot() }.value
        guard found != current, Self.root == current else { return }
        use(found)
    }

    /// Makes `root` the library, and reads its calls.
    private func use(_ root: URL) {
        guard root != Self.root else { reload(); return }
        Self.root = root
        // The old folder's read may never return (a cloud or a server gone): the new one doesn't wait for it.
        reading?.cancel()
        reading = nil
        unread = nil
        isFirstRead = true
        (older, apart, versions) = ([], [], [:])
        (latest, also) = (Self.batch, [])
        sweeping = nil
        recordings.removeAll { !$0.isUnsaved } // their folders are found by the root: they'd point into the new one
        reload()
    }

    /// Chosen in Settings: not the default folder, nor a development build's scratch one.
    nonisolated private static func isChosen(_ root: URL) -> Bool {
        root != defaultRoot && ProcessInfo.processInfo.environment["REPRISE_ROOT"] == nil
    }

    /// Makes the library's folder if it isn't there. One chosen in Settings, only where it was: without
    /// its disk or cloud, that would make a folder of the same path that isn't the library.
    nonisolated private static func makeLibrary(at root: URL) throws {
        guard !FileManager.default.fileExists(atPath: root.path) else { return }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: !isChosen(root))
    }

    /// Shows and saves the calls in `folder` from now on: the default folder for none. The calls
    /// recorded so far stay where they are.
    func useLibrary(at folder: URL?) throws {
        let bookmark = try folder.flatMap { $0.path == Self.defaultRoot.path ? nil : try $0.bookmarkData() }
        UserDefaults.standard.set(bookmark, forKey: Self.rootKey)
        use(Self.chosenRoot())
    }

    /// The library's calls, and those not in it yet.
    private(set) var recordings: [Recording] = [] {
        didSet {
            guard reading != nil else { return }
            changed.formUnion(recordings.difference(from: oldValue).map {
                switch $0 { case .insert(_, let call, _), .remove(_, let call, _): call.id }
            })
        }
    }
    /// The library's calls whose files couldn't be read now (a cloud's not downloaded yet). `nil` until
    /// the library itself was read.
    private(set) var unread: Set<Recording.ID>?
    /// The library's folders not read yet, older than the calls that are. Read only once they're needed:
    /// the library may be in a cloud, where each call takes a while.
    private(set) var older: Set<Recording.ID> = []
    /// The library couldn't be read the last time: the older calls aren't on their way.
    private(set) var readFailed = false
    /// Only then does an empty list mean there are no calls.
    var isLibraryRead: Bool { unread?.isEmpty == true && older.isEmpty }
    /// While a library is read for the first time, at launch or once it's chosen: its calls aren't known
    /// yet. Not while it's read again, nor once that read failed.
    private(set) var isFirstRead = true
    /// The calls "Don't Save" was chosen for last, the latest first. Out of the library: not searched,
    /// indexed, uploaded or transcribed. Their IDs begin with the folder they're in, so their
    /// files are found as any call's, and none is taken for a call in the library.
    private(set) var discarded: [Recording] = []
    /// The texts in the library and the prompt say how many too.
    static let discardedLimit = 5
    /// The calls recorded last, the latest first, whether they were saved or discarded.
    func recent(_ count: Int) -> [Recording] {
        // `recordings` are in this order already; `discarded` are by when they were discarded.
        Array((recordings.prefix(count) + discarded).sorted { $0.startedAt > $1.startedAt }.prefix(count))
    }
    /// Read once, not on every keystroke of a search. `nil` inside: there's no transcript.
    @ObservationIgnored private var transcripts: [Recording.ID: String?] = [:]
    @ObservationIgnored private var phrases: [Recording.ID: Transcript?] = [:]
    /// The calls on their way into the library. Their files are left alone; what's changed is written once they're there.
    @ObservationIgnored private var moving: Set<Recording.ID> = []
    var isMoving: Bool { !moving.isEmpty }
    /// The IDs calls got as they were saved, by the ones they had: a view may still hold those.
    @ObservationIgnored private var newIDs: [Recording.ID: Recording.ID] = [:]

    /// The library is read off the main thread: it may be in a cloud or on a server, slow to list and
    /// to read, and the app froze meanwhile.
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var readAgain = false
    /// Changed here while the library is read: what was read of them may be older.
    @ObservationIgnored private var changed: Set<Recording.ID> = []
    private let read: @concurrent @Sendable (URL, Wanted) async -> Files?
    /// How many calls are read at first, and more at a time as the list is scrolled to its end.
    static let batch = 30
    /// The calls to read: this many of the latest, and these.
    @ObservationIgnored private var latest = batch
    @ObservationIgnored private var also: Set<Recording.ID> = []
    /// When each call's `recording.json` was changed, as it was read last.
    @ObservationIgnored private var versions: [Recording.ID: Date] = [:]
    /// The library's folders that aren't among `recordings`: not read yet, or not readable.
    @ObservationIgnored private var apart: Set<Recording.ID> = []

    /// `read`: the library's files; the tests hold it back.
    init(read: @escaping @concurrent @Sendable (URL, Wanted) async -> Files? = RecordingStore.readLibrary(at:for:)) {
        self.read = read
        reload()
    }

    /// Reads the calls not in the library at once, they're on this Mac, and the library's in the
    /// background: the latest calls, and of those read before only what changed. Asked while it's read,
    /// it's read once more after, however often it's asked.
    @discardableResult func reload() -> Task<Void, Never> {
        forgetTranscripts()
        let kept = recordings.filter { !$0.isUnsaved || moving.contains($0.id) }
        recordings = (kept + Self.calls(inOwn: Self.unsavedFolder).filter { !moving.contains($0.id) })
            .sorted { $0.startedAt > $1.startedAt }
        reloadDiscarded()
        return readLibrary()
    }

    private func readLibrary() -> Task<Void, Never> {
        if let reading {
            readAgain = true
            return reading
        }
        let task = Task { await readCalls() }
        reading = task
        return task
    }

    private func readCalls() async {
        repeat {
            readAgain = false
            changed = []
            let known = recordings.filter { !$0.isUnsaved }.map { ($0.id, versions[$0.id] ?? .distantPast) }
            let wanted = Wanted(latest: latest, also: also, known: Dictionary(known) { first, _ in first })
            let found = await read(Self.root, wanted)
            guard !Task.isCancelled else { return } // another folder is the library now
            if isFirstRead { isFirstRead = false }
            readFailed = found == nil
            guard let found else { continue } // the calls shown stay as they were
            var calls: [Recording] = [], unread: Set<Recording.ID> = [], kept = found.unchanged.union(changed)
            versions = versions.filter { kept.contains($0.key) }
            for (id, json, modified) in found.read where !changed.contains(id) {
                if let json {
                    if let call = Self.decode(id, json) { calls.append(call); versions[id] = modified }
                } else if wanted.known[id] != nil {
                    kept.insert(id) // as it was read last
                } else {
                    unread.insert(id)
                }
            }
            recordings = (calls + recordings.filter { $0.isUnsaved || kept.contains($0.id) }).sorted { $0.startedAt > $1.startedAt }
            self.unread = unread
            apart = found.folders.subtracting(recordings.map(\.id)).subtracting(changed)
            older = found.older.intersection(apart)
            also.subtract(wanted.also)
            updateSpotlight()
        } while readAgain
        reading = nil
    }

    /// Waits for the library to be read the first time: until then, there seem to be no calls.
    func libraryRead() async {
        while unread == nil, let reading { await reading.value }
    }

    /// Reads the next of the older calls: the end of the list is in sight.
    func readMore() {
        guard !older.isEmpty else { return }
        // Asked again before they're read, the same ones. Folders that turn out not to be calls count too,
        // or enough of them would keep the calls after them from ever being read.
        latest = max(latest, apart.union(recordings.map(\.id)).count - older.count + Self.batch)
        _ = readLibrary()
    }

    /// Reads the calls `ids` among the older ones, which may be shown or asked for without the rest.
    func read(_ ids: Set<Recording.ID>) async {
        await libraryRead()
        let missing = ids.intersection(older)
        guard !missing.isEmpty else { return }
        also.formUnion(missing)
        await readLibrary().value
    }

    /// Reads all the older calls, for a search or a shortcut that asks for every call.
    func readAll() async {
        await libraryRead()
        guard !older.isEmpty else { return }
        latest = .max
        await readLibrary().value
    }

    /// The library's calls with `file` in their folder, recorded before `date`. Of the older ones only
    /// those are read. Looked for off the main thread: the library may be in a cloud or on a server.
    func calls(having file: String, before date: Date = .distantFuture) async -> [Recording] {
        await libraryRead()
        let root = Self.root
        let end = date == .distantFuture ? nil : Self.stamp(date + 86_400) // names are in the time zone of the call
        let ids = recordings.filter { !$0.isUnsaved && $0.startedAt < date }.map(\.id) + older.filter { name in end.map { name < $0 } ?? true }
        let found = await Task.detached { Set(ids.filter { FileManager.default.fileExists(atPath: root.appending(path: "\($0)/\(file)").path) }) }.value
        guard Self.root == root else { return [] } // another folder is the library now
        await read(found)
        return recordings.filter { found.contains($0.id) && $0.startedAt < date } // still there meanwhile
    }

    private func reloadDiscarded() {
        discarded = Self.calls(inOwn: Self.discardedFolder).sorted { ($0.discardedAt ?? 0) > ($1.discardedAt ?? 0) }
    }

    /// The call `id` was, under the ID it has now.
    func current(_ id: Recording.ID) -> Recording? {
        var id = id
        while !recordings.contains(where: { $0.id == id }), let new = newIDs[id] { id = new }
        return recordings.first { $0.id == id }
    }

    private static func calls(inOwn folder: String) -> [Recording] {
        let found = try? files(in: local.appending(path: folder, directoryHint: .isDirectory), for: Wanted(latest: .max))
        return (found?.read ?? []).compactMap { file in
            file.json.flatMap { decode("\(folder)/\(file.id)", $0) }
        }
    }

    /// What to read of a folder of calls: the `latest` by their names, `also` these, and of the `known`
    /// ones only those changed since.
    nonisolated struct Wanted: Sendable {
        var latest: Int
        var also: Set<Recording.ID> = []
        var known: [Recording.ID: Date] = [:]
    }

    nonisolated struct Files: Sendable {
        /// Each call's folder name and its `recording.json`: `nil` when it's there but can't be read now.
        var read: [(id: Recording.ID, json: Data?, modified: Date?)] = []
        var unchanged: Set<Recording.ID> = []
        /// There, and not read.
        var older: Set<Recording.ID> = []
        /// All that's there, calls or not.
        var folders: Set<Recording.ID> = []
    }

    /// Named as `create` does, "2026-10-06 21.30.12 …": when it was recorded is known without reading it.
    nonisolated private static func isDated(_ name: String) -> Bool {
        let pattern = "0000-00-00 00.00.00"
        return name.count >= pattern.count && zip(pattern, name).allSatisfy { $0 == "0" ? ("0"..."9").contains($1) : $0 == $1 }
    }

    nonisolated private static func files(in folder: URL, for wanted: Wanted) throws -> Files {
        // Not hidden ones: a call being trimmed or copied in is put together in one.
        let calls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
        var files = Files(folders: Set(calls.map(\.lastPathComponent)))
        let dated = files.folders.filter(isDated)
        // One named otherwise may be from any time: it's read with the latest.
        files.older = dated.subtracting(dated.sorted(by: >).prefix(wanted.latest)).subtracting(wanted.also).subtracting(wanted.known.keys)
        for call in calls where !files.older.contains(call.lastPathComponent) {
            let id = call.lastPathComponent, file = call.appending(path: "recording.json")
            do {
                let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
                if let modified, modified == wanted.known[id] {
                    files.unchanged.insert(id)
                } else {
                    files.read.append((id, try Data(contentsOf: file), modified))
                }
            } catch CocoaError.fileReadNoSuchFile {
                // Not a call.
            } catch {
                if call.hasDirectoryPath { files.read.append((id, nil, nil)) } // a stray file isn't a call
            }
        }
        return files
    }

    /// The library's files, read off the main thread. `nil`: the library couldn't be read.
    @concurrent static func readLibrary(at root: URL, for wanted: Wanted) async -> Files? {
        do {
            return try files(in: root, for: wanted)
        } catch CocoaError.fileReadNoSuchFile where !isChosen(root) {
            return Files() // made with the first call saved
        } catch {
            log.error("Could not read the library: \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("library", "Could not read the library \(root.path): \(error.logText)")
            return nil
        }
    }

    private static func decode(_ id: Recording.ID, _ json: Data) -> Recording? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        var recording = try? decoder.decode(Recording.self, from: json)
        recording?.id = id // a folder copied or renamed in Finder is that folder, not the one it came from
        if !id.contains("/") { recording?.parts = nil } // in the library: moved there just before a crash
        return recording
    }

    /// With its transcript read for it, not kept: Spotlight and Shortcuts ask in the background,
    /// and kept, the transcripts of every call they asked about stayed in memory.
    func entity(of recording: Recording) -> CallEntity {
        CallEntity(recording, transcript: transcripts[recording.id] ?? (try? String(contentsOf: recording.transcriptURL, encoding: .utf8)))
    }

    // MARK: Spotlight

    /// Not the tests' library or a development build's scratch one: Spotlight is for the user's calls.
    private static let indexesSpotlight = !isTesting && ProcessInfo.processInfo.environment["REPRISE_ROOT"] == nil
    /// The calls Spotlight has, so a launch indexes only what changed while Reprise wasn't running.
    /// A new number indexes the whole library again, for a change in what's indexed.
    private static let indexedKey = "spotlightIndexed.1"
    @ObservationIgnored private var spotlightWork: Task<Void, Never>?

    /// The calls Spotlight doesn't have yet, and those gone from the library. `nil` until the library is
    /// read: every call would seem gone. One whose folder is there isn't, not read yet or not readable now.
    func spotlightChanges(since indexed: Set<Recording.ID>) -> (new: [Recording], gone: Set<Recording.ID>)? {
        guard unread != nil else { return nil }
        let saved = recordings.filter { !$0.isUnsaved }
        return (saved.filter { !indexed.contains($0.id) }, indexed.subtracting(saved.map(\.id)).subtracting(apart))
    }

    /// Indexes the calls Spotlight doesn't have yet, and removes those gone from the library.
    private func updateSpotlight() {
        guard Self.indexesSpotlight else { return }
        spotlightWork = Task { [previous = spotlightWork] in
            // A discard can follow an index request before Spotlight has finished adding the call.
            await previous?.value
            let indexed = Set(UserDefaults.standard.stringArray(forKey: Self.indexedKey) ?? [])
            guard let changes = spotlightChanges(since: indexed), !changes.new.isEmpty || !changes.gone.isEmpty else { return }
            let (new, gone) = changes
            // Off the main thread: a new library has every call's transcript to read.
            let root = Self.root, transcriptURLs = new.map(\.transcriptURL)
            let transcripts = await Task.detached { transcriptURLs.map { try? String(contentsOf: $0, encoding: .utf8) } }.value
            guard Self.root == root else { return } // another folder is the library now
            let entities = zip(new, transcripts).map { CallEntity($0, transcript: $1) }
            // Noted once Spotlight has them: noted before, calls it failed to take were never offered again.
            do {
                if !gone.isEmpty { try await CSSearchableIndex.default().deleteAppEntities(identifiedBy: Array(gone), ofType: CallEntity.self) }
                if !entities.isEmpty { try await CSSearchableIndex.default().indexAppEntities(entities) }
                UserDefaults.standard.set(Array(indexed.subtracting(gone).union(new.map(\.id))), forKey: Self.indexedKey)
            } catch {
                log.error("Spotlight didn't take the calls: \(error.localizedDescription, privacy: .public)")
                DebugLog.shared.write("library", "Spotlight didn't take the calls: \(error.logText)")
            }
        }
    }

    /// The call as it is now: renamed, marked, finished or transcribed.
    private func index(_ recording: Recording) {
        guard Self.indexesSpotlight, !recording.isUnsaved else { return }
        let entity = entity(of: recording)
        spotlightWork = Task { [previous = spotlightWork] in
            await previous?.value
            guard (try? await CSSearchableIndex.default().indexAppEntities([entity])) != nil else { return }
            var indexed = UserDefaults.standard.stringArray(forKey: Self.indexedKey) ?? []
            if !indexed.contains(entity.id) { indexed.append(entity.id); UserDefaults.standard.set(indexed, forKey: Self.indexedKey) }
        }
    }

    /// "2026-10-06 21.30.12", as a call's folder begins.
    private static func stamp(_ date: Date) -> String {
        date.formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits) \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)).\(minute: .twoDigits).\(second: .twoDigits)", timeZone: .current, calendar: .current))
    }

    /// Creates the folder for a recording that is about to start; in the library only for one added from a file.
    func create(app: MeetingApp?, at date: Date, inLibrary: Bool = false) throws -> Recording {
        let name = "\(Self.stamp(date)) \((app?.folderName ?? "Recording").replacingOccurrences(of: "/", with: "-"))" // a "/" would nest folders
        let parent = inLibrary ? Self.root : Self.local.appending(path: Self.unsavedFolder, directoryHint: .isDirectory)
        if inLibrary { try Self.makeLibrary(at: parent) } else { try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true) }
        // Two recordings within one second get two folders: in one, each would write over the other's sound.
        var id = name
        for copy in 2... {
            do {
                try FileManager.default.createDirectory(at: parent.appending(path: id, directoryHint: .isDirectory), withIntermediateDirectories: false)
                break
            } catch CocoaError.fileWriteFileExists {
                id = "\(name) \(copy)"
            }
        }
        let event = CalendarEvents.event(at: date)
        let title = event?.title.flatMap { $0.isEmpty ? nil : $0 } ?? app?.provisionalTitle ?? Self.genericTitle(for: app)
        let participants = event.map(CalendarEvents.participants)
        return Recording(id: inLibrary ? id : "\(Self.unsavedFolder)/\(id)", title: title, app: app, startedAt: date, duration: 0, hasVideo: false,
                         participants: participants?.isEmpty == false ? participants : nil)
    }

    static func genericTitle(for app: MeetingApp?, in locale: Locale? = nil) -> String {
        var title: LocalizedStringResource = app.map { "\($0.name) call" } ?? "Recording"
        if let locale { title.locale = locale }
        return String(localized: title)
    }

    /// Also in another language: Reprise may have been in it when the call got its title.
    static func isGeneric(_ title: String, for app: MeetingApp?) -> Bool {
        title == genericTitle(for: app) || Bundle.main.localizations.contains { title == genericTitle(for: app, in: Locale(identifier: $0)) }
    }

    /// The folder's name once the call has a title of its own; none for the title it gets by itself.
    private static func name(_ folder: String, titled title: String, app: MeetingApp?) -> String? {
        let forbidden = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "/:"))
        let clean = String(String.UnicodeScalarView(title.unicodeScalars.map {
            forbidden.contains($0) ? "-" : $0
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        return isGeneric(title, for: app) || clean.isEmpty ? nil : "\(folder)(\(clean))"
    }

    /// Saves the title chosen after a call and carries its files over to the named folder, beside the one it had.
    func moveFolder(of recording: Recording, named title: String) -> Recording {
        guard let index = recordings.firstIndex(where: { $0.id == recording.id }), !title.isEmpty else { return recording }
        var named = recordings[index]
        named.title = title
        guard let base = Self.name(recording.id, titled: title, app: named.app) else {
            save(named)
            return named
        }

        let files = FileManager.default
        var moved = named
        moved.id = base
        do {
            for copy in 2... {
                if !files.fileExists(atPath: moved.folder.path) {
                    // Carry the updated metadata into the destination with the folder. If interrupted
                    // here, reload still gets the ID from the folder's actual name.
                    try Self.write(moved, into: recording.folder)
                    do {
                        try files.moveItem(at: recording.folder, to: moved.folder)
                        break
                    } catch CocoaError.fileWriteFileExists {
                        // Another folder appeared after the check above.
                    }
                }
                moved.id = "\(base) \(copy)"
            }
        } catch {
            log.error("Could not move call folder \(recording.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("library", "Could not move call folder \(recording.id): \(error.logText)")
            save(named)
            return named
        }

        recordings[index] = moved
        newIDs[recording.id] = moved.id
        transcripts.removeValue(forKey: recording.id)
        phrases.removeValue(forKey: recording.id)
        try? files.removeItem(at: recording.copiesFolder)
        updateSpotlight()
        return moved
    }

    /// Until they're asked for again: a search kept every call's transcript in memory.
    func forgetTranscripts() {
        transcripts.removeAll()
        phrases.removeAll()
    }

    func transcript(of recording: Recording) -> String? {
        if let cached = transcripts[recording.id] { return cached }
        let text = try? String(contentsOf: recording.transcriptURL, encoding: .utf8)
        transcripts[recording.id] = text
        return text
    }

    /// `transcript.json`: the phrases with their times and who said them.
    func phrases(of recording: Recording) -> Transcript? {
        if let cached = phrases[recording.id] { return cached }
        let read = try? JSONDecoder().decode(Transcript.self, from: Data(contentsOf: recording.segmentsURL))
        phrases[recording.id] = read
        return read
    }

    /// Names a voice of the transcript, or gives it back its label with `nil` or a blank name: in
    /// `transcript.json`, and in the text that search, Copy, Spotlight and the shortcut read.
    func rename(voice speaker: String, to name: String?, in recording: Recording) {
        guard var transcript = phrases(of: recording) else { return }
        var names = transcript.names ?? [:]
        let name = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        names[speaker] = name?.isEmpty == false ? name : nil
        transcript.names = names.isEmpty ? nil : names
        guard (try? JSONEncoder().encode(transcript).write(to: recording.segmentsURL, options: .atomic)) != nil else { return }
        try? transcript.text.write(to: recording.transcriptURL, atomically: true, encoding: .utf8)
        save(recordings.first { $0.id == recording.id } ?? recording) // read again, shown, and indexed again
    }

    /// The call as Markdown, for Copy with Details: what and when it was, the moments marked, who
    /// said what and when, and the folder, for an AI agent that can open the files.
    func brief(of recording: Recording) -> String {
        var lines = [
            "# \(recording.title)",
            "",
            [recording.app?.name ?? String(localized: "Recording"), recording.startedAt.formatted(date: .long, time: .shortened), recording.duration.clock].joined(separator: " · "),
            String(localized: "Files: `\(recording.folder.path)`"),
        ]
        if let participants = recording.participants {
            lines.append(String(localized: "Participants: \(participants.formatted(.list(type: .and)))"))
        }
        if let marks = recording.marks, !marks.isEmpty {
            lines.append(String(localized: "Marked moments: \(marks.map(\.clock).joined(separator: ", "))"))
        }
        lines += ["", "## \(String(localized: "Transcript"))", ""]
        if let transcript = phrases(of: recording) {
            lines += transcript.turns.map { turn in
                "[\(turn.start.clock)] " + (transcript.name(of: turn.speaker).map { "\($0): " } ?? "") + turn.text + "\n"
            }
        } else {
            lines.append(transcript(of: recording) ?? String(localized: "Not transcribed. The call's audio is in its folder."))
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
    }

    func save(_ recording: Recording) {
        var recording = recording
        if let known = recordings.first(where: { $0.id == recording.id }) { recording.parts = known.parts } // the copy may be from before a part was saved
        transcripts.removeValue(forKey: recording.id) // saved after a transcript is written
        phrases.removeValue(forKey: recording.id)
        do {
            if !moving.contains(recording.id) { try Self.write(recording, into: recording.folder) }
        } catch {
            DebugLog.shared.write("library", "Recording metadata save failed for \(recording.id): \(error.logText)")
            return
        }
        if let index = recordings.firstIndex(where: { $0.id == recording.id }) {
            recordings[index] = recording
        } else {
            recordings.insert(recording, at: recordings.firstIndex { $0.startedAt < recording.startedAt } ?? recordings.endIndex)
        }
        index(recording)
    }

    private static func write(_ recording: Recording, into folder: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(recording).write(to: folder.appending(path: "recording.json"), options: .atomic)
    }

    // MARK: Parts of a call

    /// The part of the call within `range`, in seconds, as a file of its own under the title: the
    /// movie when there is one, else the sound. Cut without re-encoding.
    func clip(of recording: Recording, _ range: ClosedRange<TimeInterval>) async throws -> URL {
        let source = recording.hasVideo ? recording.videoURL : recording.audioURL
        let folder = recording.copiesFolder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // "Standup 12.30–13.45": a colon would show as a slash in Finder.
        let times = [range.lowerBound, range.upperBound].map { $0.clock.replacingOccurrences(of: ":", with: ".") }.joined(separator: "–")
        let clip = folder.appending(path: "\(recording.title.replacingOccurrences(of: "/", with: "-")) \(times).\(source.pathExtension)")
        try await Self.cut(source, to: range, into: clip)
        return clip
    }

    /// The call's whole folder (sound, tracks, screen, transcript) as one ZIP under the call's title,
    /// zipped by the system as Finder's Compress does. Made as it's shared: the file can be large.
    nonisolated static func archive(_ folder: URL, title: String, into copies: URL) throws -> URL {
        let zip = copies.appending(path: UUID().uuidString).appending(path: "\(title.replacingOccurrences(of: "/", with: "-")).zip")
        try FileManager.default.createDirectory(at: zip.deletingLastPathComponent(), withIntermediateDirectories: true)
        var failure: NSError?, moved: Error?
        NSFileCoordinator().coordinate(readingItemAt: folder, options: .forUploading, error: &failure) { zipped in
            do { try FileManager.default.moveItem(at: zipped, to: zip) } catch { moved = error } // gone once this returns
        }
        if let error = failure ?? moved { throw error }
        return zip
    }

    /// Cuts the call down to `range`: each of its files, its marks and its transcript. The call as
    /// it was goes to the Trash; returns where, for Undo, if the Trash said.
    func trim(_ recording: Recording, to range: ClosedRange<TimeInterval>) async throws -> URL? {
        let files = FileManager.default
        let folder = recording.folder
        let trimmed = folder.deletingLastPathComponent().appending(path: ".\(folder.lastPathComponent) trimmed", directoryHint: .isDirectory) // hidden from the library
        try? files.removeItem(at: trimmed)
        try files.createDirectory(at: trimmed, withIntermediateDirectories: false)
        var cut = recording
        do {
            for name in ["audio.m4a", "you.m4a", "them.m4a", "you.wav", "them.wav", "screen.mov"] {
                let file = recording.folder.appending(path: name)
                guard files.fileExists(atPath: file.path) else { continue }
                try await Self.cut(file, to: range, into: trimmed.appending(path: name))
            }
            cut.duration = range.upperBound - range.lowerBound
            cut.marks = recording.marks?.compactMap { range.contains($0) ? $0 - range.lowerBound : nil }
            cut.movieStart = recording.movieStart.map { max(0, $0 - range.lowerBound) }
            // The phrases within it, timed from its start. A transcript without times can't be cut:
            // it stays with the call as it was, and the cut one can be transcribed again.
            if var kept = phrases(of: recording) {
                let time = { (seconds: TimeInterval) in (seconds * 1000).rounded() / 1000 } // to the millisecond, as the transcriber writes them
                kept.segments = kept.segments.compactMap { segment -> Transcript.Segment? in
                    guard segment.end > range.lowerBound, segment.start < range.upperBound else { return nil }
                    var segment = segment
                    (segment.start, segment.end) = (time(max(0, segment.start - range.lowerBound)), time(min(segment.end, range.upperBound) - range.lowerBound))
                    return segment
                }
                try JSONEncoder().encode(kept).write(to: trimmed.appending(path: "transcript.json"))
                try kept.text.write(to: trimmed.appending(path: "transcript.txt"), atomically: true, encoding: .utf8)
            }
            try Self.write(cut, into: trimmed)
        } catch {
            try? files.removeItem(at: trimmed)
            throw error
        }
        var trashed: NSURL?
        do {
            try files.trashItem(at: recording.folder, resultingItemURL: &trashed) // a server's folder has no Trash
            try files.moveItem(at: trimmed, to: recording.folder)
        } catch {
            if let trashed { try? files.moveItem(at: trashed as URL, to: recording.folder) } // the call as it was, back in the library
            try? files.removeItem(at: trimmed)
            throw error
        }
        try? files.removeItem(at: recording.copiesFolder) // clones of the files as they were
        save(cut)
        return trashed as URL?
    }

    nonisolated static func cut(_ source: URL, to range: ClosedRange<TimeInterval>, into destination: URL) async throws {
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough) else {
            throw CocoaError(.fileWriteUnknown)
        }
        export.timeRange = CMTimeRange(start: CMTime(seconds: range.lowerBound, preferredTimescale: 48_000),
                                       end: CMTime(seconds: range.upperBound, preferredTimescale: 48_000))
        let type: AVFileType = switch destination.pathExtension {
        case "wav": .wav
        case "mov": .mov
        default: .m4a
        }
        try await export.export(to: destination, as: type)
    }

    /// Deletes the early capture of calls nobody chose to record (Reprise quit while it asked):
    /// a folder with an audio stream but no `recording.json`. In the library too, where Reprise
    /// recorded once: there off the main thread, as the library may be slow to list. The app's own
    /// folders at once, before a new recording begins.
    func deleteUnanswered() {
        for own in [Self.unsavedFolder, Self.discardedFolder] { Self.deleteUnanswered(in: Self.local.appending(path: own, directoryHint: .isDirectory)) }
        let root = Self.root
        sweeping = Task.detached { Self.deleteUnanswered(in: root) }
    }

    /// The library's left-overs being deleted.
    @ObservationIgnored private var sweeping: Task<Void, Never>?

    /// Once the library's left-overs are deleted.
    func swept() async {
        await sweeping?.value
    }

    nonisolated private static func deleteUnanswered(in parent: URL) {
        let files = FileManager.default
        for folder in (try? files.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [] {
            let name = folder.lastPathComponent
            if [Self.silenceTrimPrefix, Self.movePrefix].contains(where: { name.hasPrefix($0) && UUID(uuidString: String(name.dropFirst($0.count))) != nil }) {
                // A quit during the cut or just after the swap can leave a staging folder, and so can one during a move.
                try? files.removeItem(at: folder)
            } else if !files.fileExists(atPath: folder.appending(path: "recording.json").path),
                      files.fileExists(atPath: folder.appending(path: "audio.aac").path) {
                try? files.removeItem(at: folder)
            }
        }
    }

    /// Repackages the crash-safe ADTS stream into a regular `.m4a` (no re-encoding), gives the
    /// movie its sound, and saves.
    @discardableResult
    func finalize(_ recording: Recording) async -> Recording {
        var recording = recording
        // Before the mix's stream goes: while that's there, the next launch repairs the sides too.
        for track in recording.tracks where FileManager.default.fileExists(atPath: track.partial.path) {
            do {
                try await Self.remux(track.partial, to: track.final)
                try? FileManager.default.removeItem(at: track.partial)
            } catch {
                DebugLog.shared.write("library", "Could not finalize \(track.partial.lastPathComponent) for \(recording.id): \(error.logText)")
            }
        }
        var remuxed = false
        if FileManager.default.fileExists(atPath: recording.partialAudioURL.path) {
            do {
                try await Self.remux(recording.partialAudioURL, to: recording.finalAudioURL)
                remuxed = true
            } catch {
                DebugLog.shared.write("library", "Could not finalize audio for \(recording.id): \(error.logText)")
            }
        }
        if let cut = await trimSilence(from: recording, remuxed: remuxed) {
            recording = cut
        } else {
            recording.hasVideo = await finishVideo(for: recording, at: recording.videoURL,
                                                   with: remuxed ? recording.finalAudioURL : recording.audioURL)
            // The stream goes last: a crash before this repeats the whole repair on the next launch.
            if remuxed { try? FileManager.default.removeItem(at: recording.partialAudioURL) }
        }
        if recording.duration == 0, let seconds = try? await AVURLAsset(url: recording.audioURL).load(.duration).seconds {
            recording.duration = seconds // a recording cut short by a crash
        }
        if let saved = recordings.first(where: { $0.id == recording.id }) { // renamed or starred while saving
            (recording.title, recording.favorite, recording.parts) = (saved.title, saved.favorite, saved.parts)
        }
        save(recording)
        return recording
    }

    nonisolated private static let silenceTrimPrefix = ".silence-trim-"

    private func trimSilence(from recording: Recording, remuxed: Bool) async -> Recording? {
        let files = FileManager.default
        let folder = recording.folder
        let staged = folder.deletingLastPathComponent().appending(path: "\(Self.silenceTrimPrefix)\(UUID())", directoryHint: .isDirectory)
        let mix = recording.finalAudioURL
        let streams = recording.tracks.map(\.partial) + (remuxed ? [] : [recording.partialAudioURL])
        guard files.fileExists(atPath: mix.path), !streams.contains(where: { files.fileExists(atPath: $0.path) }) else {
            DebugLog.shared.write("recording", "Silence trim skipped for \(recording.id): audio remux incomplete or mix missing")
            return nil
        }

        do {
            guard let (range, duration) = try await SilenceTrim.keepRange(in: mix) else {
                DebugLog.shared.write("recording", "Silence trim skipped for \(recording.id): no sustained speech or negligible cut")
                return nil
            }
            let hasPhrases = files.fileExists(atPath: recording.segmentsURL.path)
            if !hasPhrases, files.fileExists(atPath: recording.transcriptURL.path) {
                DebugLog.shared.write("recording", "Silence trim skipped for \(recording.id): transcript has no phrase times")
                return nil
            }
            try files.createDirectory(at: staged, withIntermediateDirectories: false)
            defer { try? files.removeItem(at: staged) }
            let audio = [mix] + recording.tracks.map(\.final) + recording.losslessTracks
            for source in audio where source == mix || files.fileExists(atPath: source.path) {
                try await Self.cut(source, to: range, into: staged.appending(path: source.lastPathComponent))
            }

            let video = recording.videoURL
            let stagedVideo = staged.appending(path: video.lastPathComponent)
            if let offset = recording.movieStart, files.fileExists(atPath: video.path) {
                let asset = AVURLAsset(url: video)
                // A recovery can find a movie that already got its sound in an earlier save.
                let raw = try await asset.loadTracks(withMediaType: .audio).isEmpty
                let movieStart = raw ? offset : 0
                let start = max(0, range.lowerBound - movieStart)
                let end = min(try await asset.load(.duration).seconds, range.upperBound - movieStart)
                guard end > start else { throw CocoaError(.fileReadCorruptFile) }
                try await Self.cut(video, to: start...end, into: stagedVideo)
            }

            if hasPhrases {
                var transcript = try JSONDecoder().decode(Transcript.self, from: Data(contentsOf: recording.segmentsURL))
                let time = { (seconds: TimeInterval) in (seconds * 1000).rounded() / 1000 }
                transcript.segments = transcript.segments.compactMap { segment in
                    guard segment.end > range.lowerBound, segment.start < range.upperBound else { return nil }
                    var segment = segment
                    segment.start = time(max(0, segment.start - range.lowerBound))
                    segment.end = time(min(segment.end, range.upperBound) - range.lowerBound)
                    return segment
                }
                try JSONEncoder().encode(transcript).write(to: staged.appending(path: recording.segmentsURL.lastPathComponent))
                try transcript.text.write(to: staged.appending(path: recording.transcriptURL.lastPathComponent), atomically: true, encoding: .utf8)
            }

            var replaced = Set(audio.map(\.lastPathComponent) + ["recording.json", "transcript.json", "transcript.txt"])
            if remuxed { replaced.insert(recording.partialAudioURL.lastPathComponent) }
            if recording.movieStart != nil { replaced.insert(video.lastPathComponent) }
            for file in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                where !replaced.contains(file.lastPathComponent) {
                try files.copyItem(at: file, to: staged.appending(path: file.lastPathComponent))
            }

            var cut = recording
            cut.duration = range.upperBound - range.lowerBound
            cut.marks = recording.marks?.compactMap { range.contains($0) ? $0 - range.lowerBound : nil }
            cut.movieStart = recording.movieStart.map { max(0, $0 - range.lowerBound) }
            // Finish the staged movie before dropping the stream used for crash recovery.
            let stagedMix = staged.appending(path: mix.lastPathComponent)
            if cut.hasVideo, let offset = cut.movieStart {
                try await Self.replaceSound(of: stagedVideo, with: stagedMix, from: offset)
            } else {
                cut.hasVideo = await finishVideo(for: cut, at: stagedVideo, with: stagedMix)
            }
            if let saved = recordings.first(where: { $0.id == recording.id }) {
                (cut.title, cut.favorite, cut.parts) = (saved.title, saved.favorite, saved.parts)
            }
            try Self.write(cut, into: staged)
            // Swap the whole folder so no partial cut can be published.
            guard renamex_np(staged.path, folder.path, UInt32(RENAME_SWAP)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            DebugLog.shared.write("recording", "Silence trimmed for \(recording.id): kept \(range.lowerBound)...\(range.upperBound)s (\(cut.duration)s of \(duration)s)")
            return cut
        } catch {
            DebugLog.shared.write("recording", "Silence trim skipped for \(recording.id): \(error.logText)")
            return nil
        }
    }

    private func finishVideo(for recording: Recording, at movie: URL, with audio: URL) async -> Bool {
        guard recording.hasVideo else { return false }
        if let offset = recording.movieStart, (try? await Self.replaceSound(of: movie, with: audio, from: offset)) != nil {
            return true
        }
        // A movie that won't open, or one without the call's sound: the library plays the audio
        // instead of a silent movie. The movie stays in the folder.
        log.error("The movie couldn't get the call's sound; the library plays the audio instead")
        DebugLog.shared.write("library", "Could not add the call audio to the movie for \(recording.id); playback will use the audio file")
        return false
    }

    /// The sound of a call recorded elsewhere as `audio`: the file itself when it's an `.m4a`, else
    /// encoded into one, as the transcriber uploads it (a WAV's sound as it is would be ten times
    /// the size). A movie gives its sound.
    @concurrent static func importSound(of file: URL, to audio: URL) async throws {
        guard file.pathExtension.lowercased() != "m4a" else { return try FileManager.default.copyItem(at: file, to: audio) }
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: file), presetName: AVAssetExportPresetAppleM4A) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try await export.export(to: audio, as: .m4a)
    }

    nonisolated private static func remux(_ source: URL, to destination: URL) async throws {
        try? FileManager.default.removeItem(at: destination)
        guard let export = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetPassthrough) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try await export.export(to: destination, as: .m4a)
    }

    /// Gives the movie all of `audio`'s sound, without re-encoding. Its picture starts `offset`
    /// seconds in, where the screen recording began, so the movie plays the call from its first second.
    nonisolated private static func replaceSound(of movie: URL, with audio: URL, from offset: TimeInterval) async throws {
        let video = AVURLAsset(url: movie), sound = AVURLAsset(url: audio)
        // Done already: a crash before the stream went repeats the save, and the picture would move again.
        guard try await video.loadTracks(withMediaType: .audio).isEmpty else { return }
        guard let picture = try await video.loadTracks(withMediaType: .video).first,
              let voice = try await sound.loadTracks(withMediaType: .audio).first else { throw CocoaError(.fileReadCorruptFile) }
        let length = try await video.load(.duration), soundLength = try await sound.load(.duration)
        let start = CMTime(seconds: max(0, offset), preferredTimescale: 48_000) // the audio always starts first
        guard soundLength > start else { throw CocoaError(.fileReadCorruptFile) }
        let range = try await picture.load(.timeRange)

        let composition = AVMutableComposition()
        let screen = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        try screen?.insertTimeRange(range, of: picture, at: .zero)
        // Until the screen recording began, its first frame stays on: the library opens a
        // call on its screen, and Finder still makes a thumbnail. Added mid-call, the recorder made it
        // a black one. Only that frame gets longer.
        let firstFrame = picture.makeSampleCursor(presentationTimeStamp: range.start).map { cursor in
            let shown = cursor.presentationTimeStamp
            return cursor.stepInPresentationOrder(byCount: 1) == 1 ? cursor.presentationTimeStamp - shown : range.duration
        }
        if let firstFrame {
            screen?.scaleTimeRange(CMTimeRange(start: .zero, duration: firstFrame), toDuration: firstFrame + start)
        } else { // black until then
            screen?.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: start))
        }
        try composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)?
            .insertTimeRange(CMTimeRange(start: .zero, duration: min(start + length, soundLength)), of: voice, at: .zero)

        let temporary = movie.deletingLastPathComponent().appending(path: "screen-call.mov")
        try? FileManager.default.removeItem(at: temporary)
        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try await export.export(to: temporary, as: .mov)
        _ = try FileManager.default.replaceItemAt(movie, withItemAt: temporary)
    }

    /// Settings' "Keep screen recordings": days, or none for forever.
    static let keepScreenKey = "keepScreenDays"

    /// Moves the screen recordings of calls older than Settings keep them to the Trash. The calls
    /// stay, with their sound: the movie takes most of a call's space.
    func trashOldScreens() async {
        let days = UserDefaults.standard.integer(forKey: Self.keepScreenKey)
        guard days > 0 else { return }
        let cutoff = Date.now.addingTimeInterval(-Double(days) * 86_400)
        for var recording in await calls(having: "screen.mov", before: cutoff) {
            guard (try? FileManager.default.trashItem(at: recording.videoURL, resultingItemURL: nil)) != nil else { continue }
            log.notice("Moved the screen recording of \(recording.id, privacy: .public) to the Trash")
            DebugLog.shared.write("library", "Moved the screen recording of \(recording.id) to the Trash")
            recording.hasVideo = false
            save(recording)
        }
    }

    /// The space the library takes on disk.
    @concurrent static func size(of folder: URL) async -> Int64 {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.totalFileAllocatedSizeKey])
        var total: Int64 = 0
        while let file = files?.nextObject() as? URL {
            total += Int64((try? file.resourceValues(forKeys: [.totalFileAllocatedSizeKey]))?.totalFileAllocatedSize ?? 0)
        }
        return total
    }

    /// Moves the recording to the Trash, so it can be recovered. Returns where it is in the Trash.
    func delete(_ recording: Recording) -> URL? {
        var trashed: NSURL?
        let parts = recordings.first { $0.id == recording.id }?.parts
        guard (try? FileManager.default.trashItem(at: recording.folder, resultingItemURL: &trashed)) != nil else { return nil }
        if let parts { Task.detached { try? Self.removeParts(parts, toTrash: true) } } // the library may be slow
        try? FileManager.default.removeItem(at: recording.copiesFolder) // or they'd keep its space after the Trash is emptied
        recordings.removeAll { $0.id == recording.id }
        updateSpotlight()
        return trashed as URL?
    }

    /// Takes back a call whose file couldn't be added: its folder, with what was copied in.
    func remove(_ recording: Recording) {
        try? FileManager.default.removeItem(at: recording.folder)
        recordings.removeAll { $0.id == recording.id }
        updateSpotlight()
    }

    // MARK: In and out of the library

    /// Moves a call from the app's own folder into the library: one just saved, waiting, or discarded.
    /// Returns it as it is there. A call that can't be moved stays where it was, whole.
    func moveToLibrary(_ recording: Recording) async throws -> Recording {
        moving.insert(recording.id)
        defer { moving.remove(recording.id) }
        await findLibrary()
        await swept() // a call being copied in is under a hidden name the sweep would take for a left-over
        let source = recording.folder, library = Self.root
        let parts = recordings.first { $0.id == recording.id }?.parts ?? recording.parts
        let id: Recording.ID
        do {
            id = try await Task.detached { // a screen recording copied to another disk takes a while
                try Self.makeLibrary(at: library)
                guard let parts else { return try Self.move(source, into: library) }
                return try Self.finish(parts, with: source, in: library)
            }.value
        } catch {
            if let kept = recordings.first(where: { $0.id == recording.id }) { try? Self.write(kept, into: source) } // changed meanwhile
            log.error("Could not move \(recording.id, privacy: .public) to the library, kept in \(source.path, privacy: .public): \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("library", "Could not move \(recording.id) to the library \(library.path), kept in \(source.path): \(error.logText)")
            throw error
        }
        var saved = recordings.first { $0.id == recording.id } ?? recording // renamed or starred meanwhile
        saved.id = id
        saved.discardedAt = nil
        saved.parts = nil
        newIDs[recording.id] = id
        discarded.removeAll { $0.id == recording.id }
        recordings.removeAll { $0.id == recording.id || $0.id == id }
        recordings.insert(saved, at: recordings.firstIndex { $0.startedAt < saved.startedAt } ?? recordings.endIndex)
        transcripts.removeValue(forKey: recording.id)
        phrases.removeValue(forKey: recording.id)
        try? FileManager.default.removeItem(at: recording.copiesFolder)
        save(saved)
        DebugLog.shared.write("library", "Moved \(recording.id) to the library as \(id)")
        return saved
    }

    // MARK: Saved while it goes on

    /// Saved now, while it's recorded, under the title it has: it isn't asked about at the end. Nothing
    /// gets into the library yet.
    func saveDuringCall(_ id: Recording.ID) {
        guard let recording = recordings.first(where: { $0.id == id }), recording.parts == nil else { return }
        let own = recording.folder.lastPathComponent
        var folder = Self.name(own, titled: recording.title, app: recording.app) ?? own
        // A title too long for a file name: under its default one, as after a call.
        if Darwin.access(recording.folder.deletingLastPathComponent().appending(path: folder).path, F_OK) != 0, errno == ENAMETOOLONG { folder = own }
        do { try keep(.init(folder: folder), of: id) } catch {
            DebugLog.shared.write("parts", "Could not note that \(id) is saved: \(error.logText)")
        }
        DebugLog.shared.write("parts", "Saved during the call: \(id) as \(folder)")
    }

    /// Known here even if it can't be written.
    private func keep(_ parts: Recording.Parts, of id: Recording.ID) throws {
        guard let index = recordings.firstIndex(where: { $0.id == id }) else { throw CocoaError(.fileNoSuchFile) }
        recordings[index].parts = parts
        try Self.write(recordings[index], into: recordings[index].folder)
    }

    /// Adds the call's sound within `range`, in seconds, to its folder in the library, as a file that's
    /// there only once it's whole. Returns where the next part begins. Nothing changes if it throws.
    func addPart(of id: Recording.ID, from place: ADTSPlace, _ range: ClosedRange<TimeInterval>) async throws -> ADTSPlace {
        guard let recording = recordings.first(where: { $0.id == id }), var parts = recording.parts else { throw CocoaError(.fileNoSuchFile) }
        let stream = recording.partialAudioURL
        // Not in the call's folder, which goes to the library with all that's in it.
        let scratch = FileManager.default.temporaryDirectory.appending(path: "reprise-part-\(UUID())", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let part = scratch.appending(path: "part.m4a")
        let end = try await Task.detached(priority: .utility) {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let piece = scratch.appending(path: "part.aac")
            let (end, seconds) = try place.copy(stream, until: range.upperBound, into: piece)
            try await Self.remux(piece, to: part)
            guard abs(try await AVURLAsset(url: part).load(.duration).seconds - seconds) < 0.1 else { throw CocoaError(.fileWriteUnknown) }
            return end
        }.value

        await findLibrary()
        let library = Self.root, before = parts
        parts = try await Task.detached(priority: .utility) { [parts] in try Self.locate(parts, in: library) }.value
        let folder = URL(filePath: parts.library ?? library.path, directoryHint: .isDirectory).appending(path: parts.folder, directoryHint: .isDirectory)
        let name = await Task.detached(priority: .utility) { [count = parts.files.count] in
            var number = count + 1
            while FileManager.default.fileExists(atPath: folder.appending(path: PartSaver.fileName(number, range)).path) { number += 1 } // not one of ours
            return PartSaver.fileName(number, range)
        }.value
        try Task.checkCancellation() // the call ended: all of it goes there now
        parts.files.append(name)
        do {
            try keep(parts, of: id) // first, so that a crash leaves no part nobody knows of
            try await Task.detached(priority: .utility) {
                if !FileManager.default.fileExists(atPath: folder.path) { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
                try Self.put(part, into: folder, as: name, by: scratch)
            }.value
        } catch {
            parts.files = before.files
            try? keep(parts, of: id)
            throw error
        }
        DebugLog.shared.write("parts", "Added \(name) to \(folder.path)")
        return end
    }

    /// Where the call's folder is, or where to make it: in the library, or in the one it was made in.
    nonisolated private static func locate(_ parts: Recording.Parts, in library: URL) throws -> Recording.Parts {
        var parts = parts
        let files = FileManager.default
        if let made = parts.library, let home = [library.path, made].first(where: { files.fileExists(atPath: "\($0)/\(parts.folder)") }) {
            parts.library = home
            return parts
        }
        try makeLibrary(at: library)
        let name = parts.folder
        var copy = 2
        while files.fileExists(atPath: library.appending(path: parts.folder).path) {
            parts.folder = "\(name) \(copy)"
            copy += 1
        }
        parts.library = library.path
        return parts
    }

    /// Puts a copy of `file` into `folder`, never over another one: under a hidden name until it's whole and
    /// read back. On the same disk that's in `scratch`, so a cloud's folder never sees it.
    nonisolated private static func put(_ file: URL, into folder: URL, as name: String, by scratch: URL) throws {
        let files = FileManager.default
        let disks = try [scratch, folder].map { try files.attributesOfItem(atPath: $0.path)[.systemNumber] as? Int }
        let copy = (disks[0] == disks[1] ? scratch : folder).appending(path: "\(movePrefix)\(UUID())")
        do {
            try files.copyItem(at: file, to: copy)
            guard files.contentsEqual(atPath: file.path, andPath: copy.path) else { throw CocoaError(.fileReadCorruptFile) }
            try flush(copy)
            let failure = rename(copy, to: folder.appending(path: name))
            guard failure == 0 else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
        } catch {
            try? files.removeItem(at: copy)
            throw error
        }
    }

    /// Moves the finished call to where its parts are, and only then deletes them. `recording.json` comes
    /// last: until then the library doesn't take the folder for a call, and it can all be done again.
    nonisolated private static func finish(_ parts: Recording.Parts, with call: URL, in library: URL) throws -> String {
        let files = FileManager.default
        let folder = library.appending(path: parts.folder, directoryHint: .isDirectory)
        guard parts.library != nil, files.fileExists(atPath: folder.path), !holdsAnotherCall(folder, than: call) else {
            // Never made, gone since, or in the library before this one.
            let name: String
            do { name = try move(call, into: library, as: parts.folder) } catch let error as POSIXError where error.code == .ENAMETOOLONG { name = try move(call, into: library) }
            if let made = parts.library, made != library.path, hasSound(library.appending(path: name)) {
                do { try removeParts(parts) } catch { // the call is saved, whatever becomes of them
                    DebugLog.shared.write("parts", "Could not delete the parts of \(name) in \(made): \(error.logText)")
                }
            }
            return name
        }
        let metadata = "recording.json"
        for left in try files.contentsOfDirectory(atPath: folder.path) where left.hasPrefix(movePrefix) { try? files.removeItem(at: folder.appending(path: left)) }
        let names = try files.contentsOfDirectory(atPath: call.path).filter { $0 != metadata && $0 != ".DS_Store" }
        for name in names {
            let file = call.appending(path: name), there = folder.appending(path: name)
            if files.fileExists(atPath: there.path) {
                if files.contentsEqual(atPath: file.path, andPath: there.path) { continue } // from a try before
                try files.trashItem(at: there, resultingItemURL: nil) // the call was trimmed since
            }
            try put(file, into: folder, as: name, by: call.deletingLastPathComponent())
        }
        for name in names {
            let sizes = try [call, folder].map { try files.attributesOfItem(atPath: $0.appending(path: name).path)[.size] as? Int }
            guard sizes[0] == sizes[1] else { throw CocoaError(.fileWriteUnknown) }
        }
        if hasSound(folder) {
            try? flush(folder)
            try removeParts(.init(folder: parts.folder, library: library.path, files: parts.files))
        } else {
            DebugLog.shared.write("parts", "Kept the parts in \(folder.path): the finished call has no sound to play")
        }
        try Data(contentsOf: call.appending(path: metadata)).write(to: folder.appending(path: metadata), options: .atomic)
        try? flush(folder.appending(path: metadata))
        try? flush(folder)
        let gone = call.deletingLastPathComponent().appending(path: "\(movePrefix)\(UUID())", directoryHint: .isDirectory)
        do { // hidden first, as in `move`
            try files.moveItem(at: call, to: gone)
            try files.removeItem(at: gone)
        } catch { // the next launch tries again
            DebugLog.shared.write("library", "Could not delete \(call.path) after it was copied to \(folder.path): \(error.logText)")
        }
        return parts.folder
    }

    /// A call that isn't this one is in the folder.
    nonisolated private static func holdsAnotherCall(_ folder: URL, than call: URL) -> Bool {
        let file = folder.appending(path: "recording.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return false }
        let started = [file, call.appending(path: "recording.json")].map { file in
            (try? JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])?["startedAt"] as? String
        }
        return started[0] == nil || started[0] != started[1]
    }

    /// The whole call's sound is in the folder, and it opens.
    nonisolated private static func hasSound(_ folder: URL) -> Bool {
        ["audio.m4a", "audio.aac"].contains { ((try? AVAudioFile(forReading: folder.appending(path: $0)))?.length ?? 0) > 0 }
    }

    /// Deletes the parts, only those noted as Reprise's own, and their folder if nothing else is in it.
    nonisolated private static func removeParts(_ parts: Recording.Parts, toTrash: Bool = false) throws {
        guard let library = parts.library else { return }
        let files = FileManager.default
        let folder = URL(filePath: library, directoryHint: .isDirectory).appending(path: parts.folder, directoryHint: .isDirectory)
        for name in parts.files where name.hasPrefix(PartSaver.filePrefix) && !name.contains("/") {
            let part = folder.appending(path: name)
            guard files.fileExists(atPath: part.path) else { continue }
            if toTrash { try files.trashItem(at: part, resultingItemURL: nil) } else { try files.removeItem(at: part) }
        }
        if (try? files.contentsOfDirectory(atPath: folder.path)) == [".DS_Store"] { try? files.removeItem(at: folder.appending(path: ".DS_Store")) }
        rmdir(folder.path) // only when it's empty
    }

    /// The discarded calls were in the hidden `.discarded` folder of the library once: moves them to
    /// the app's own. All of them, even over the limit, which the next discarded call applies.
    func moveOldDiscarded() async {
        let old = Self.root.appending(path: ".discarded", directoryHint: .isDirectory)
        let new = Self.local.appending(path: Self.discardedFolder, directoryHint: .isDirectory)
        let found = await Task.detached {
            let files = FileManager.default
            guard let folders = try? files.contentsOfDirectory(at: old, includingPropertiesForKeys: [.isDirectoryKey]) else { return false }
            for folder in folders where (try? folder.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
                if folder.lastPathComponent.hasPrefix(Self.movePrefix) { // moved already, and not deleted to the end
                    try? files.removeItem(at: folder)
                    continue
                }
                do {
                    try files.createDirectory(at: new, withIntermediateDirectories: true)
                    let name = try Self.move(folder, into: new, comparing: true)
                    DebugLog.shared.write("library", "Moved discarded recording \(folder.lastPathComponent) out of the library as \(name)")
                } catch {
                    log.error("Could not move discarded \(folder.path, privacy: .public) out of the library: \(error.localizedDescription, privacy: .public)")
                    DebugLog.shared.write("library", "Could not move discarded recording \(folder.path) out of the library: \(error.logText)")
                }
            }
            if (try? files.contentsOfDirectory(atPath: old.path)) == [".DS_Store"] { try? files.removeItem(at: old.appending(path: ".DS_Store")) }
            rmdir(old.path) // only when it's empty
            return true
        }.value
        if found { reloadDiscarded() }
    }

    /// Moves the call to the calls discarded last, and deletes those over the limit for good. A call
    /// that can't be moved stays where it was, marked, and is discarded at the next try.
    func discard(_ recording: Recording) {
        let files = FileManager.default
        if files.fileExists(atPath: recording.folder.path) { // else it's already gone
            var call = recordings.first { $0.id == recording.id } ?? recording // renamed or starred while asked
            // After the latest one even if the clock was set back: as the oldest, it would be deleted at once.
            call.discardedAt = max(Date.now.timeIntervalSince1970, (discarded.first?.discardedAt ?? 0) + 0.001)
            do {
                let folder = Self.local.appending(path: Self.discardedFolder, directoryHint: .isDirectory)
                try files.createDirectory(at: folder, withIntermediateDirectories: true)
                // Before the move: interrupted after it, the call would have no place in the order.
                try Self.write(call, into: call.folder)
                let name = try Self.rename(call.folder, into: folder, as: call.folder.lastPathComponent)
                DebugLog.shared.write("library", "Moved discarded recording \(call.id) to \(Self.discardedFolder)/\(name)")
            } catch {
                if let index = recordings.firstIndex(where: { $0.id == call.id }) { recordings[index] = call }
                log.error("Could not discard \(call.id, privacy: .public), kept where it was: \(error.localizedDescription, privacy: .public)")
                DebugLog.shared.write("library", "Could not discard \(call.id), kept where it was: \(error.logText)")
                return
            }
        }
        try? files.removeItem(at: recording.copiesFolder)
        recordings.removeAll { $0.id == recording.id }
        transcripts.removeValue(forKey: recording.id)
        phrases.removeValue(forKey: recording.id)
        updateSpotlight()
        reloadDiscarded()
        for old in discarded.filter({ !moving.contains($0.id) }).dropFirst(Self.discardedLimit) { deleteDiscarded(old) }
    }

    /// Deletes a discarded call for good, not to the Trash.
    func deleteDiscarded(_ recording: Recording) {
        // Never a call in the library, nor one being restored.
        guard discarded.contains(where: { $0.id == recording.id }), !moving.contains(recording.id) else { return }
        do {
            try FileManager.default.removeItem(at: recording.folder)
        } catch CocoaError.fileNoSuchFile {
            // Already gone.
        } catch {
            log.error("Could not delete \(recording.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("library", "Could not delete discarded recording \(recording.id): \(error.logText)")
            return
        }
        discarded.removeAll { $0.id == recording.id }
        DebugLog.shared.write("library", "Deleted discarded recording \(recording.id) for good")
    }

    nonisolated private static let movePrefix = ".reprise-move-"

    /// Moves a call's folder into `parent` under its name, or the first free one after it: never over
    /// another call. Returns the name it got. To another disk it's copied under a hidden name, and gets
    /// its own once it's all there; only then does the original go. `comparing`: always copied, and read
    /// back first, for files a cloud may have only the names of.
    nonisolated static func move(_ folder: URL, into parent: URL, as name: String? = nil, comparing: Bool = false) throws -> String {
        let name = name ?? folder.lastPathComponent
        if !comparing, let moved = try? rename(folder, into: parent, as: name) { return moved }
        let files = FileManager.default
        let copy = parent.appending(path: "\(movePrefix)\(UUID())", directoryHint: .isDirectory)
        let moved: String
        do {
            try files.copyItem(at: folder, to: copy)
            if comparing, !files.contentsEqual(atPath: folder.path, andPath: copy.path) { throw CocoaError(.fileReadCorruptFile) }
            // On the disk, not in its cache: the original goes next, and the power may too.
            for file in try files.subpathsOfDirectory(atPath: copy.path) { try flush(copy.appending(path: file)) }
            try flush(copy)
            moved = try rename(copy, into: parent, as: name)
        } catch {
            try? files.removeItem(at: copy)
            throw error
        }
        try? flush(parent)
        // Hidden first: deleted halfway, it would be taken for a call.
        let gone = folder.deletingLastPathComponent().appending(path: "\(movePrefix)\(UUID())", directoryHint: .isDirectory)
        do { try files.moveItem(at: folder, to: gone) } catch {
            try? files.removeItem(at: parent.appending(path: moved, directoryHint: .isDirectory)) // or the call would be there twice
            throw error
        }
        do { try files.removeItem(at: gone) } catch { // the next launch tries again
            log.error("Could not delete \(folder.path, privacy: .public) after it was copied: \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("library", "Could not delete \(folder.path) after it was copied to \(parent.path): \(error.logText)")
        }
        return moved
    }

    /// Renames within a disk, at once and whole, to the first free name. Fails to another disk.
    nonisolated private static func rename(_ folder: URL, into parent: URL, as name: String) throws -> String {
        var free = name, copy = 2
        while true {
            let failure = rename(folder, to: parent.appending(path: free, directoryHint: .isDirectory))
            if failure == 0 { return free }
            guard failure == EEXIST || failure == ENOTEMPTY else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
            free = "\(name) \(copy)"
            copy += 1
        }
    }

    /// Renames a file or a folder, never over another one. Returns what went wrong, or 0.
    nonisolated private static func rename(_ item: URL, to target: URL) -> Int32 {
        if renamex_np(item.path, target.path, UInt32(RENAME_EXCL)) == 0 { return 0 }
        guard errno == ENOTSUP || errno == EINVAL else { return errno } // a server or an old format: looked at first, then renamed
        return Darwin.access(target.path, F_OK) == 0 ? EEXIST : Darwin.rename(item.path, target.path) == 0 ? 0 : errno
    }

    nonisolated private static func flush(_ file: URL) throws {
        let descriptor = open(file.path, O_RDONLY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(descriptor) }
        // Not every server or format can; the copy itself went through.
        guard fcntl(descriptor, F_FULLFSYNC) == 0 || fsync(descriptor) == 0 || [ENOTSUP, EINVAL].contains(errno) else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func revealInFinder(_ recording: Recording? = nil) {
        if let recording {
            NSWorkspace.shared.activateFileViewerSelecting([recording.hasVideo ? recording.videoURL : recording.audioURL])
        } else {
            try? Self.makeLibrary(at: Self.root)
            NSWorkspace.shared.open(Self.root)
        }
    }
}
