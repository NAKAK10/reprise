import AVFoundation
import OSLog
import SwiftUI

nonisolated let log = Logger(subsystem: "dev.nikiomori.reprise", category: "app")

/// Unit tests run inside the app.
nonisolated let isTesting = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

/// What the floating island at the top of the screen is showing.
enum IslandState: Equatable {
    case hidden
    case prompt(MeetingApp)
    case recording
    case saved(Recording)
    case problem(String)
    /// A moment of the call was marked, this many seconds in.
    case marked(TimeInterval)
    /// The screen recording switched to the display with this name.
    case switched(String)
}

/// A display to choose in the menu bar.
struct ScreenOption: Identifiable {
    let id: Display.ID
    let title: String
    var detail: String?
    let isOn: Bool
    let choose: () -> Void
}

/// The app's brain: listens for calls, runs recordings, owns the library.
@Observable final class AppModel {
    static let shared = AppModel()

    let store = RecordingStore()
    let detector = MeetingDetector()
    private let names = CallNamePrompts()
    private let passedOver = PassedOverCalls()
    private var quitting = false
    @ObservationIgnored private var afterTranscribing: [Recording.ID: [(Recording) -> Void]] = [:]
    private(set) var island = IslandState.hidden {
        // The prompt went away without a Record: nobody wanted that early audio.
        didSet {
            if let app = preroll?.recording.app, island != .prompt(app) { discardPreroll() }
            // Nor the screen of the next call, if it was switched on for this one.
            if case .prompt = oldValue, island != oldValue, !promptAccepted { recordScreen = recordScreenByDefault }
        }
    }
    private(set) var session: Session? {
        didSet { if (session == nil) != (oldValue == nil) { RecordingControl.show(recording: session != nil) } }
    }
    /// Recordings stopped but not saved yet: their files are still being finished.
    private(set) var saving: Set<Recording.ID> = []
    /// The call captured from its first second while the prompt asks whether to keep it.
    private(set) var preroll: Session?
    /// The floating pill is tucked away for the rest of this recording.
    private(set) var pillHidden = false
    private(set) var transcribing: [Recording.ID: Double] = [:]
    private(set) var transcriptionErrors: [Recording.ID: String] = [:]
    var selection: Recording.ID?

    /// Whether the next recording begins with the screen. Only that one: switched on once, it used to
    /// stay on for every call after it. Another begins with what Settings say.
    var recordScreen = UserDefaults.standard.bool(forKey: "recordScreenByDefault") {
        didSet {
            // Asked as it's switched on, not when the next call starts: the permission takes a
            // relaunch, and mid-call that splits the recording in two.
            if recordScreen, !oldValue, !isTesting, !ScreenRecorder.hasPermission {
                UserDefaults.standard.set(true, forKey: "screenAccessRequested") // Settings offers the relaunch
                CGRequestScreenCaptureAccess()
            }
        }
    }

    /// Settings': every recording begins with the screen. Off unless it's switched on there.
    var recordScreenByDefault = UserDefaults.standard.bool(forKey: "recordScreenByDefault") {
        didSet {
            UserDefaults.standard.set(recordScreenByDefault, forKey: "recordScreenByDefault")
            recordScreen = recordScreenByDefault
        }
    }

    let displays = Displays()

    struct Session {
        var recording: Recording
        let audio: AudioRecorder
        /// Once the screen has been recorded, also while it isn't: it goes on in the same movie.
        var screen: ScreenRecorder?
        /// The display being recorded: none while the screen isn't, or once macOS stopped the capture.
        var display: Display.ID?
        /// The display asked for last, while the recording switches to it.
        var nextDisplay: Display.ID?
        /// It was picked in the menu bar: the pill moves there once it's recorded.
        var movesPill = false
        /// The screen recording switched on or off mid-call, while it starts or stops.
        var addingScreen: Task<Void, Never>?
        /// Saves the call while it goes on. None for an early capture.
        var saver: PartSaver?
    }

    private init() {
        detector.onStart = { [unowned self] app in Task { await callStarted(app) } }
        detector.onEnd = { [unowned self] app in callEnded(app) }
        guard !isTesting else { return } // no calls and no repairs: the tests drive the pieces themselves
        UserDefaults.standard.removeObject(forKey: "recordedDisplay") // chosen in Settings before the pill's screen was recorded
        UserDefaults.standard.removeObject(forKey: "recordScreen") // stayed on for all calls once it was switched on for one
        detector.start()
        // Otherwise the recording goes on through sleep: the room all night long.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [unowned self] _ in
            MainActor.assumeIsolated { passedOver.stopAll() }
            Task { @MainActor in await stopRecording() }
        }
        // So a call still on after the wake is recorded anew. Not at sleep: a check before the Mac
        // is asleep would find the call again and record it.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [unowned self] _ in
            MainActor.assumeIsolated {
                passedOver.stopAll()
                detector.forgetCalls()
            }
        }
        // The library's disk may be the one connected.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main) { [unowned self] note in
            let disk = (note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL)?.path
            MainActor.assumeIsolated {
                if let disk, "\(RecordingStore.root.path)/".hasPrefix("\(disk)/") { store.reload() }
                saveWaiting(quietly: true)
            }
        }
        recover()
    }

    /// At launch: deletes the early capture nobody answered, finishes what was cut short last time, and
    /// saves the calls that didn't get to the library.
    func recover() {
        store.deleteUnanswered()
        // Finish recordings that were cut short last time (crash, force quit, power loss). Until then
        // they're being saved: not shared, trashed or transcribed mid-save. Quitting mid-save is fine,
        // the next launch does it again. The unsaved ones at once: they're on this Mac.
        let cut = store.recordings.filter { $0.isUnsaved && FileManager.default.fileExists(atPath: $0.partialAudioURL.path) }
        saving.formUnion(cut.map(\.id))
        savingWaiting = Task {
            for recording in cut { await recover(recording) }
            // Then those in the library, where Reprise recorded once: once it's read and swept, and
            // looked for off the main thread, as the library may be in a cloud or on a server.
            await store.swept()
            let inLibrary = await store.calls(having: "audio.aac").filter { !isLive($0) }
            saving.formUnion(inLibrary.map(\.id))
            for recording in inLibrary { await recover(recording) }
            await store.trashOldScreens()
        }
        saveWaiting()
    }

    private func recover(_ recording: Recording) async {
        DebugLog.shared.write("recording", "Recovering unfinished recording: \(recording.id)")
        let recovered = await store.finalize(recording)
        saving.remove(recording.id)
        hidePillOnceSaved()
        await saveWaiting(recovered.id) // unless it's in the library already
    }

    /// The calls being saved that waited for it, one after another.
    @ObservationIgnored private(set) var savingWaiting: Task<Void, Never>?

    /// Saves the calls the library didn't take, or that Reprise quit before saving, under the titles they
    /// have. At launch, once another call is saved, and when the library's folder or a disk changes.
    /// `quietly`: a failure is only logged and shown in the library.
    func saveWaiting(quietly: Bool = false) {
        savingWaiting = Task { [previous = savingWaiting] in
            await previous?.value
            await store.findLibrary()
            await store.moveOldDiscarded()
            for id in store.recordings.filter(\.isUnsaved).map(\.id) { await saveWaiting(id, quietly: quietly) }
        }
    }

    /// `anyway`: also a call "Don't Save" was chosen for, cut short.
    private func saveWaiting(_ id: Recording.ID, anyway: Bool = false, quietly: Bool = false) async {
        // Not one that something works on, or that's gone since.
        // Quitting, the next launch does it.
        guard !quitting, var recording = store.recordings.first(where: { $0.id == id }), recording.isUnsaved, !isLive(recording),
              transcribing[id] == nil, !trimming.contains(id) else { return }
        if recording.discardedAt != nil {
            guard anyway else { return discardSaved(recording) }
            recording.discardedAt = nil
            store.save(recording) // wanted now, even if the library doesn't take it this time either
        }
        DebugLog.shared.write("library", "Saving \(id), which waited for the library")
        let saved = await moveToLibrary(recording, quietly: quietly)
        hidePillOnceSaved()
        if let saved { processSaved(saved) }
    }

    /// "Try Again" on a call the library didn't take.
    func saveAgain(_ recording: Recording) {
        savingWaiting = Task { [previous = savingWaiting] in
            await previous?.value
            await saveWaiting(recording.id, anyway: true)
        }
    }

    /// Quitting: a call on its way to the library gets there, with what was changed meanwhile.
    func finishMoves() async {
        while store.isMoving { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// Moves the call into the library. One that can't be stays in the app's folder and in the list, and
    /// is tried again. Live meanwhile: its files aren't to be touched.
    private func moveToLibrary(_ recording: Recording, quietly: Bool = false) async -> Recording? {
        saving.insert(recording.id)
        defer { saving.remove(recording.id) }
        do {
            let saved = try await store.moveToLibrary(recording)
            if selection == recording.id { selection = saved.id }
            return saved
        } catch {
            if case .prompt = island { return nil } // the next call's prompt still waits for an answer; the library shows it
            if !quietly {
                show(.problem(String(localized: "Couldn't move the call to the library. Reprise keeps it and tries again later. \(error.localizedDescription)")), for: .seconds(8))
            }
            return nil
        }
    }

    // MARK: Calls

    /// False if the call was passed over, its browser being on an excluded site.
    @discardableResult private func callStarted(_ app: MeetingApp) async -> Bool {
        log.notice("Call started in \(app.id, privacy: .public), rule: \(app.rule.rawValue, privacy: .public)")
        DebugLog.shared.write("call", "Call started in \(app.id), rule: \(app.rule.rawValue)")
        guard session == nil, app.rule != .never else { return true }
        let (named, page) = await app.namedAfterCallSite() // a web call under its site: "Google Meet call"
        guard case .excluded(let site) = page else {
            await offer(named)
            return true
        }
        log.notice("Call in \(app.id, privacy: .public) passed over: excluded site")
        DebugLog.shared.write("call", "Call in \(app.id) passed over: excluded site \(site.text)")
        // Not once it ended, or a recording started, while the browser was asked.
        if session == nil, !starting, detector.active.contains(app) {
            passedOver.watch(app, look: app.namedAfterCallSite) { [unowned self] named in
                DebugLog.shared.write("call", "\(app.id) left the excluded site for a call site")
                await offer(named)
            }
        }
        return false
    }

    private func offer(_ app: MeetingApp) async {
        // The call ended, or a recording started, while the browser was asked.
        guard session == nil, detector.active.contains(app) else { return }
        switch app.rule {
        case .always: await startRecording(app: app)
        case .ask:
            show(.prompt(app), for: .seconds(Self.promptSeconds))
            if UserDefaults.standard.bool(forKey: "recordFromStart") { startPreroll(app) }
        case .never: break
        }
    }

    private func callEnded(_ app: MeetingApp) {
        log.notice("Call ended in \(app.id, privacy: .public)")
        DebugLog.shared.write("call", "Call ended in \(app.id), rule: \(app.rule.rawValue)")
        passedOver.stop(app)
        if session?.recording.app == app {
            Task { // after this tick, so a call that ended in it too isn't offered
                stop()
                // A call joined while this one was recorded got no prompt then: it gets one now.
                // Another one, if that's on an excluded site.
                for next in detector.active { if await callStarted(next) { break } }
            }
        } else if island == .prompt(app) {
            if !promptAccepted {
                DebugLog.shared.write("prompt", "Record prompt ignored for \(app.id): call ended")
            }
            show(.hidden)
        }
    }

    // MARK: Recording

    static let promptSeconds: TimeInterval = 20

    @ObservationIgnored private var starting = false
    /// The call starting: in the list before the screen starts, and live already.
    @ObservationIgnored private var startingID: Recording.ID?
    @ObservationIgnored private var prerolling: Task<Void, Never>?
    @ObservationIgnored private var promptAccepted = false

    func startRecording(app: MeetingApp?) async {
        if let app, island == .prompt(app), !promptAccepted {
            promptAccepted = true
            DebugLog.shared.write("prompt", "Record prompt answered for \(app.id): record")
        }
        await prerolling?.value // Record was pressed while the early capture was still starting
        guard session == nil, !starting else { return } // a double-click must not start two recorders
        starting = true
        passedOver.stopAll()
        defer {
            (starting, startingID) = (false, nil)
            recordScreen = recordScreenByDefault // it was for this recording
        }
        do {
            var recording: Recording
            let audio: AudioRecorder
            if let kept = takePreroll(for: app) {
                (recording, audio) = (kept.recording, kept.audio)
            } else {
                guard await AVCaptureDevice.requestAccess(for: .audio) else {
                    DebugLog.shared.write("recording", "Recording failed to start: microphone access denied")
                    return show(.problem(String(localized: "Reprise needs microphone access")), for: .seconds(6))
                }
                recording = try store.create(app: app, at: .now)
                audio = recorder(for: recording)
                // Off the main thread: the first start blocks while macOS shows its permission prompt.
                do { try await Task.detached { try audio.start() }.value } catch {
                    try? FileManager.default.removeItem(at: recording.folder) // nothing went into it
                    throw error
                }
            }
            // Saved before the screen starts, which takes a while: a crash meanwhile left sound
            // without recording.json, an unanswered prompt's to the next launch, which deleted it.
            startingID = recording.id
            store.save(recording)

            pillHidden = !UserDefaults.standard.bool(forKey: "showRecordingPill")
            pillDrop = nil
            // Keep the audio going without the screen; a call is more important than its picture.
            var screen: ScreenRecorder?
            var display: Display.ID?
            var screenProblem: Error?
            if recordScreen {
                startsScreen = true
                defer { startsScreen = false }
                IslandPanel.pickScreen(for: recording.id) // now, as the pill's is the one recorded
                do {
                    (screen, display) = try await startScreen(of: recording, on: pillsDisplay)
                    recording.hasVideo = true
                } catch { screenProblem = error }
            }
            session = Session(recording: recording, audio: audio, screen: screen, display: display,
                              saver: saver(of: recording, audio, minutes: UserDefaults.standard.integer(forKey: PartSaver.key)))
            log.notice("Recording started: \(recording.id, privacy: .public), screen: \(screen != nil)")
            DebugLog.shared.write("recording", "Recording started: \(recording.id), screen: \(screen != nil)")
            if recording.hasVideo { store.save(recording) }
            pillHidden ? show(.recording, for: .seconds(2)) : show(.recording)
            if let display { join(pillAndScreen: display) }
            if let screenProblem {
                DebugLog.shared.write("recording", "Screen capture unavailable for \(recording.id): \(screenProblem.logText)")
                show(.problem(screenProblem.localizedDescription), for: .seconds(8))
            }
            Task { await watch(recording.id, audio) }
            if let app, !detector.active.contains(app) { stop() } // the call ended while starting
        } catch {
            log.error("Recording failed to start: \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("recording", "Recording failed to start: \(error.logText)")
            show(.problem(error.localizedDescription), for: .seconds(6))
        }
    }

    /// Starts recording the screen into the call's folder. What it throws says why there's no picture.
    private func startScreen(of recording: Recording, on asked: Display.ID?, midCall: Bool = false) async throws -> (ScreenRecorder, Display.ID) {
        let recorder = newScreenRecorder()
        recorder.startsBlack = midCall
        guard type(of: recorder).hasPermission else {
            UserDefaults.standard.set(true, forKey: "screenAccessRequested") // Settings offers the relaunch
            CGRequestScreenCaptureAccess()
            throw midCall ? Failure("Recording without the screen. Allow Screen Recording, then relaunch Reprise after this recording ends.")
                : Failure("Recording without the screen. Allow Screen Recording, then relaunch Reprise.")
        }
        recorder.onStop = { [weak self] error in // macOS ended it mid-call: the movie would go black unnoticed
            let message = error.localizedDescription, logged = error.logText
            Task { @MainActor in
                log.error("The screen recording stopped: \(message, privacy: .public)")
                DebugLog.shared.write("recording", "The screen recording stopped: \(logged)")
                if self?.session?.recording.id == recording.id {
                    self?.session?.display = nil
                    self?.session?.nextDisplay = nil
                }
                self?.show(.problem(String(localized: "Recording without the screen: \(message)")), for: .seconds(8))
            }
        }
        do {
            let display = try await recorder.start(url: recording.videoURL, showing: recording.app, on: asked)
            DebugLog.shared.write("recording", "Screen of \(recording.id): \(name(of: display)), \(asked == nil ? "automatic" : "the pill's or chosen")")
            return (recorder, display)
        } catch {
            try? FileManager.default.removeItem(at: recording.videoURL) // what the failed start left
            throw Failure("Recording without the screen: \(error.localizedDescription)", english: "Recording without the screen: \(error.logText)")
        }
    }

    /// The tests' own don't record the screen.
    @ObservationIgnored var newScreenRecorder: () -> ScreenRecorder = { ScreenRecorder() }

    /// A recording goes on without the screen, which can be added, for the first time or again.
    var canAddScreen: Bool { session.map { $0.display == nil && $0.addingScreen == nil } ?? false }

    func toggleScreen() { session?.display == nil ? addScreen() : removeScreen() }

    /// Stops recording the screen; the sound goes on. The movie is black until the screen is added again.
    func removeScreen() {
        guard let session, let screen = session.screen, session.display != nil, session.addingScreen == nil else { return }
        let id = session.recording.id
        DebugLog.shared.write("recording", "Screen recording of \(id) switched off \(Int(position(in: session)))s in")
        self.session?.display = nil
        self.session?.nextDisplay = nil
        self.session?.addingScreen = Task {
            await screen.pause()
            if self.session?.recording.id == id { self.session?.addingScreen = nil }
        }
    }

    /// Records the screen too, from now until it's switched off or the recording ends. Only this
    /// recording's. `chosen`: the display to record, otherwise the pill's.
    func addScreen(on chosen: Display.ID? = nil) {
        guard canAddScreen, let session else { return } // a double-click must not start two recorders
        let recording = session.recording
        pillDrop = nil
        self.session?.addingScreen = Task {
            var screen: ScreenRecorder?
            var display: Display.ID?
            var problem = "", logged = ""
            do {
                if let paused = session.screen { // the same movie goes on
                    do { display = try await paused.resume(showing: recording.app, on: chosen ?? pillsDisplay) } catch {
                        throw Failure("Recording without the screen: \(error.localizedDescription)", english: "Recording without the screen: \(error.logText)")
                    }
                    screen = paused
                } else {
                    (screen, display) = try await startScreen(of: recording, on: chosen ?? pillsDisplay, midCall: true)
                }
            } catch { (problem, logged) = (error.localizedDescription, error.logText) }
            // The recording ended meanwhile: its save waits for this, and gets no movie of an instant.
            // One that already has a movie keeps it: the save stops it.
            guard self.session?.recording.id == recording.id else {
                if session.screen == nil, let screen {
                    await screen.stop()
                    try? FileManager.default.removeItem(at: recording.videoURL)
                }
                DebugLog.shared.write("recording", "Screen recording not added to \(recording.id): the recording ended while it started. \(logged)")
                return
            }
            self.session?.addingScreen = nil
            let at = Int(position(in: session))
            guard let screen else {
                log.error("The screen recording wasn't added: \(problem, privacy: .public)")
                DebugLog.shared.write("recording", "Screen recording not added to \(recording.id) \(at)s in: \(logged)")
                return show(.problem(problem), for: .seconds(8))
            }
            self.session?.screen = screen
            self.session?.display = display
            self.session?.recording.hasVideo = true
            store.save(self.session!.recording)
            log.notice("Screen recording added \(at)s in")
            DebugLog.shared.write("recording", "Screen recording added to \(recording.id) \(at)s in")
            if let display { join(pillAndScreen: display) }
            try? await Task.sleep(for: .seconds(1)) // as the watch's first look
            saveMovieStart(of: recording.id)
        }
    }

    /// Goes on with another display in the same movie. Picked again while it switches, the last one
    /// picked wins. The stop doesn't wait for this: what comes after it changes nothing. `movingPill`: the
    /// pill goes there too, once it's recorded.
    func switchScreen(to display: Display.ID, movingPill: Bool = false) {
        guard let session, let screen = session.screen, session.display != nil else { return }
        self.session?.nextDisplay = display
        self.session?.movesPill = movingPill
        guard session.nextDisplay == nil else { return } // the switch going on sees to it
        let id = session.recording.id
        Task {
            while let now = self.session, now.recording.id == id, let from = now.display, let next = now.nextDisplay {
                guard next != from else {
                    if now.movesPill { movePill(next) }
                    break
                }
                var problem: Error?
                do { try await screen.move(to: next) } catch { problem = error }
                // The recording ended meanwhile, or macOS stopped the capture and that's been said.
                guard self.session?.recording.id == id, self.session?.display != nil, self.session?.nextDisplay != nil else {
                    DebugLog.shared.write("recording", "Screen of \(id) not switched to \(name(of: next)): it ended meanwhile")
                    break
                }
                if let problem {
                    log.error("The screen recording didn't switch: \(problem.localizedDescription, privacy: .public)")
                    DebugLog.shared.write("recording", "Screen of \(id) not switched from \(name(of: from)) to \(name(of: next)): \(problem.logText)")
                    guard self.session?.nextDisplay == next else { continue } // another one was picked since
                    show(.problem(String(localized: "Couldn't switch the display. Still recording \(name(of: from)).")), for: .seconds(8))
                    break
                }
                self.session?.display = next
                DebugLog.shared.write("recording", "Screen of \(id) switched from \(name(of: from)) to \(name(of: next)) \(Int(position(in: now)))s in")
                if self.session?.nextDisplay == next { show(.switched(name(of: next)), for: .seconds(2)) }
            }
            if self.session?.recording.id == id { self.session?.nextDisplay = nil }
        }
    }

    /// Where the pill is, and what takes it to another display. The tests have their own.
    @ObservationIgnored var pillDisplay: () -> Display.ID? = { IslandPanel.display }
    @ObservationIgnored var movePill: (Display.ID) -> Void = { IslandPanel.move(to: $0) }
    /// A recording is starting, with the screen.
    @ObservationIgnored private var startsScreen = false
    /// The display the pill was dropped on while the screen recording was starting.
    @ObservationIgnored private var pillDrop: Display.ID?

    /// The pill's display is the one recorded, while the pill shows. Nil: the one with the call.
    private var pillsDisplay: Display.ID? { pillHidden || displays.all.count < 2 ? nil : pillDisplay() }

    /// The screen is recorded, or about to be, and goes where the pill goes.
    var screenFollowsPill: Bool {
        guard !pillHidden, displays.all.count > 1 else { return false }
        return session.map { $0.display != nil || $0.addingScreen != nil } ?? startsScreen
    }

    /// The user dragged the pill to another display and let go of it there. Not for a move of Reprise's own.
    func pillDropped(on display: Display.ID) {
        guard screenFollowsPill else { return }
        DebugLog.shared.write("recording", "Pill dragged to \(name(of: display)): recording that display")
        if session?.display == nil { pillDrop = display } else { switchScreen(to: display) }
    }

    /// Once the screen recording has started: the pill may have been dropped elsewhere meanwhile, or
    /// the display was picked in the menu bar.
    private func join(pillAndScreen display: Display.ID) {
        if let pillDrop, pillDrop != display { switchScreen(to: pillDrop) } else { movePill(display) }
        pillDrop = nil
    }

    func name(of display: Display.ID) -> String { displays.names[display] ?? String(localized: "display \(display)") }

    /// The call the displays are chosen for.
    var callToShow: MeetingApp? {
        if let session { return session.recording.app }
        if case .prompt(let app) = island { return app }
        return detector.active.first
    }

    /// The name of the display being recorded, when there are others.
    var recordedDisplay: String? { displays.all.count > 1 ? session?.display.map(name) : nil }

    /// The displays to choose from for this recording. None with a single display.
    var screenOptions: [ScreenOption] {
        guard let session, displays.all.count > 1 else { return [] }
        let names = displays.names
        return displays.all.map { display in
            ScreenOption(id: display.id, title: names[display.id] ?? display.name,
                         detail: display.id == displays.call ? String(localized: "Shows the call") : nil,
                         isOn: display.id == session.display) { [self] in
                session.display == nil ? addScreen(on: display.id) : switchScreen(to: display.id, movingPill: true)
            }
        }
    }

    /// Saved once known, so a movie cut short by a crash still gets its sound.
    private func saveMovieStart(of id: Recording.ID) {
        guard let session, session.recording.id == id, session.recording.movieStart == nil, let start = Self.movieStart(in: session) else { return }
        self.session?.recording.movieStart = start
        store.save(self.session!.recording)
    }

    // ponytail: notices a lost microphone within 10 s; listen to the device list if that's too late.
    /// Keeps the sound coming: a recording that stopped getting it, usually because the microphone
    /// went away (it also carries the clock for the Mac's sound), goes on with the one there is now.
    /// Warns once when that doesn't help (a full disk), no sound comes at all, or a call goes on
    /// without the other side (both usually a missing permission).
    private func watch(_ id: Recording.ID, _ audio: AudioRecorder) async {
        var captured = -1
        var shown: LocalizedStringResource? // each warning once while it lasts, so another one still gets through
        var stalledBefore = false
        var healAfter = Self.healAfter
        for tick in 0... {
            // The first look comes early: until the movie's start is saved, a crash leaves it without sound.
            try? await Task.sleep(for: .seconds(tick == 0 ? 1 : 5))
            guard let session, session.recording.id == id else { return }
            saveMovieStart(of: id)
            let now = audio.framesCaptured
            let stalled = tick > 0 && now == captured
            let diskFull = audio.isWaitingForDisk
            var problem: LocalizedStringResource?
            if tick == 0 {
                problem = nil
            } else if !audio.hasHeardSound {
                problem = "No sound is coming in. Check Privacy & Security."
            } else if diskFull {
                problem = "The disk is full. Reprise keeps the call's sound until there's space."
            } else if stalled && stalledBefore {
                problem = "The recording stopped getting sound. Check the microphone and the free disk space."
            } else if tick >= 36 && session.recording.app != nil && !audio.hasHeardThem { // three minutes in: a waiting room is silent too
                problem = "No sound from the other side yet. Check System Audio Recording in Privacy & Security."
            }
            if let problem, problem != shown {
                log.notice("Warned: \(problem.english, privacy: .public)")
                DebugLog.shared.write("recording", "Recording \(id) warning: \(problem.english)")
                show(.problem(String(localized: problem)), for: .seconds(8))
            }
            shown = problem
            if stalled, !diskFull { // a new microphone wouldn't make room
                log.notice("The recording stopped getting sound; restarting it on the current microphone")
                DebugLog.shared.write("recording", "The recording stopped getting sound; restarting it on the current microphone")
                do { try await Task.detached { try audio.restart() }.value } catch {
                    log.error("Restart failed: \(error.localizedDescription, privacy: .public)")
                    DebugLog.shared.write("recording", "Capture restart failed for \(id): \(error.logText)")
                }
            }
            stalledBefore = stalled
            captured = now
            // The other side went quiet while the call app still plays: a tap that stopped delivering
            // (macOS 26.5 loses one now and then), or one on audio processes the app has since replaced.
            // A new tap on the app's processes as they are now; less and less often while that doesn't help.
            let quiet = audio.secondsWithoutThem ?? 0
            if quiet < Self.healAfter { healAfter = Self.healAfter }
            if quiet >= healAfter, let app = session.recording.app, MeetingDetector.isPlaying(app) {
                healAfter = quiet * 2
                log.notice("No sound from the other side for \(Int(quiet))s while \(app.id, privacy: .public) plays; restarting the capture")
                DebugLog.shared.write("recording", "No sound from the other side for \(Int(quiet))s while \(app.id) plays; restarting the capture")
                let processes = tapped(app)
                do { try await Task.detached { try audio.restart(processes: processes) }.value } catch {
                    log.error("Restart failed: \(error.localizedDescription, privacy: .public)")
                    DebugLog.shared.write("recording", "Capture restart failed for \(id): \(error.logText)")
                }
            }
        }
    }

    /// Silence from the other side this long, while the call app plays, gets the capture a new tap.
    static let healAfter: TimeInterval = 60

    /// Records the call's sound into its folder, as Settings have it.
    private func recorder(for recording: Recording) -> AudioRecorder {
        let sides = !UserDefaults.standard.bool(forKey: "separateTracks") ? []
            : UserDefaults.standard.string(forKey: Self.sideFormatKey) == "wav" ? recording.losslessTracks : recording.tracks.map(\.partial)
        return AudioRecorder(url: recording.partialAudioURL, processes: tapped(recording.app), sides: sides)
    }

    /// Saves the call every so many minutes while it goes on; never, with 0.
    private func saver(of recording: Recording, _ audio: AudioRecorder, minutes: Int) -> PartSaver {
        PartSaver(recording, minutes: minutes, store: store, names: names,
                  position: { audio.position ?? Date.now.timeIntervalSince(recording.startedAt) },
                  rename: { [unowned self] in rename(recording, to: $0) },
                  failed: { [unowned self] error in
                      show(.problem(String(localized: "Couldn't save the call so far. The recording goes on, and Reprise tries again. \(error.localizedDescription)")), for: .seconds(8))
                  })
    }

    /// Settings' format of the sides: "m4a", or "wav" uncompressed.
    static let sideFormatKey = "sideFormat"

    /// The call app's processes when Settings limit the audio to it. None, the whole Mac: a
    /// recording without a call, or an app whose audio processes aren't there.
    private func tapped(_ app: MeetingApp?) -> [AudioObjectID] {
        guard let app, UserDefaults.standard.bool(forKey: "callAppAudioOnly") else { return [] }
        return MeetingDetector.processes(of: app)
    }

    /// Starts capturing as the prompt shows, so Record keeps the call from its first second.
    private func startPreroll(_ app: MeetingApp) {
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            DebugLog.shared.write("recording", "Early capture skipped for \(app.id): microphone access unavailable")
            return
        }
        prerolling = Task {
            do {
                let recording = try store.create(app: app, at: .now)
                let audio = recorder(for: recording)
                do { try await Task.detached { try audio.start() }.value } catch {
                    try? FileManager.default.removeItem(at: recording.folder)
                    throw error
                }
                let early = Session(recording: recording, audio: audio, screen: nil)
                DebugLog.shared.write("recording", "Early capture started: \(recording.id)")
                // Dismissed, the call ended, or another call took the prompt while starting.
                guard island == .prompt(app) else { return discard(early) }
                discardPreroll() // never drop a running capture without stopping it
                preroll = early
            } catch {
                DebugLog.shared.write("recording", "Early capture failed to start for \(app.id): \(error.logText)")
            }
        }
    }

    /// The early capture of this call, if there is one. An early capture of any other call is dropped.
    private func takePreroll(for app: MeetingApp?) -> Session? {
        guard let preroll, app != nil, preroll.recording.app == app else {
            discardPreroll()
            return nil
        }
        self.preroll = nil
        return preroll
    }

    private func discardPreroll() {
        guard let preroll else { return }
        self.preroll = nil
        discard(preroll)
    }

    /// Deletes it for good, not to the Trash: it was never a recording anyone asked for.
    private func discard(_ early: Session) {
        let (audio, folder) = (early.audio, early.recording.folder)
        Task.detached { // see finish(_:)
            audio.stop()
            try? FileManager.default.removeItem(at: folder)
        }
        log.notice("Discarded the early capture of an unanswered prompt")
        DebugLog.shared.write("recording", "Discarded early capture: \(early.recording.id)")
    }

    /// Quitting while the prompt asks: the early capture goes now, not on the next launch.
    func discardPrerollBeforeQuit() {
        guard let preroll else { return }
        self.preroll = nil
        preroll.audio.stop()
        try? FileManager.default.removeItem(at: preroll.recording.folder)
        DebugLog.shared.write("recording", "Discarded early capture on quit: \(preroll.recording.id)")
    }

    /// The stops in progress, and the calls being added from files, so quitting can wait until the
    /// files are written.
    @ObservationIgnored private var stopping: Task<Void, Never>?

    func stopRecording() async {
        stop()
        let task = stopping
        await task?.value
        if stopping == task { stopping = nil }
    }

    /// Stops at once; the files are finished in `stopping`.
    private func stop() {
        guard let session else { return }
        DebugLog.shared.write("recording", "Recording stop requested: \(session.recording.id)")
        self.session = nil
        session.saver?.stop(asking: shouldAskForName)
        saving.insert(session.recording.id)
        // Ends after the stops before it too: the call that ended a moment ago may still be saving.
        stopping = Task { [previous = stopping] in
            await finish(session)
            await previous?.value
        }
    }

    private func finish(_ session: Session) async {
        let ended = Date.now // the stop may only finish after the Mac wakes from sleep
        let audio = session.audio
        // Going on or pausing just now: a capture that starts after the stop would never end. The
        // microphone doesn't wait for that.
        if session.screen != nil, let changing = session.addingScreen {
            await Task.detached { audio.stop() }.value
            await changing.value
        }
        // The screen first: the movie lasts until it stops, and the audio's stop may take seconds.
        await session.screen?.stop()
        // Off the main thread: when Reprise is the last one on a Bluetooth mic, stopping waits for
        // the headphones to leave their call mode, which can take seconds.
        await Task.detached { audio.stop() }.value
        await session.addingScreen?.value // one still starting is stopped, and its movie deleted, before the files are finished
        if audio.hasHeardThem { UserDefaults.standard.set(true, forKey: "systemAudioHeard") } // Settings shows it as allowed
        var recording = session.recording
        recording.duration = ended.timeIntervalSince(recording.startedAt)
        recording.movieStart = recording.movieStart ?? Self.movieStart(in: session)
        recording = await store.finalize(recording)
        await session.saver?.finished() // a part on its way to the library, which may be slow, held up nothing so far
        if let now = store.current(recording.id) { (recording.title, recording.parts) = (now.title, now.parts) }
        // Saved during the call, it's in the library by its name already.
        let decision = recording.parts == nil && shouldAskForName
            ? await names.ask(title: recording.title, recordingID: recording.id, app: session.recording.app)
            : names.settle(recording.id)
        let oldID = recording.id
        switch decision {
        case .discard:
            saving.remove(oldID)
            discardSaved(recording)
            return
        case .save(let title?) where !title.isEmpty && recording.parts == nil:
            recording = store.moveFolder(of: recording, named: title)
            if selection == oldID, recording.id != oldID { selection = recording.id }
        case .save, .atTheEnd: break
        }
        if recording.id != oldID { saving.remove(oldID) }
        guard let named = await moveToLibrary(recording) else { return hidePillOnceSaved() }
        Task { await store.trashOldScreens() } // what follows doesn't wait for the library's disk
        log.notice("Recording saved: \(named.id, privacy: .public), \(Int(named.duration))s")
        DebugLog.shared.write("recording", "Recording saved: \(named.id), \(named.duration)s")
        if self.session == nil {
            switch island {
            case .prompt: break // the next call's prompt still waits for an answer
            default: show(.saved(named), for: .seconds(5))
            }
        }
        processSaved(named)
        if store.recordings.contains(where: { $0.isUnsaved && !isLive($0) }) { saveWaiting() } // the library takes calls again
    }

    /// The pill of a call stopped, once none is being saved.
    private func hidePillOnceSaved() {
        if island == .recording, session == nil, saving.isEmpty { show(.hidden) }
    }

    /// What follows once a call is in the library to stay, just saved or restored: the echo taken out,
    /// the transcription, the shortcut and the upload, as Settings have them.
    private func processSaved(_ recording: Recording) {
        guard !isTesting else { return } // the user's own settings: their shortcut, service and Drive
        DriveUploads.shared.retryPending()
        let folder = recording.folder
        let afterTranscription: (Recording) -> Void = { _ in
            Task {
                await Shortcut.runAfterCall(in: folder)
                DriveUploads.shared.enqueue(folder)
            }
        }
        cancelEcho(in: recording) { [self] in
            if UserDefaults.standard.bool(forKey: TranscriptionSettings.autoKey), TranscriptionSettings.service != nil {
                transcribe(recording, then: afterTranscription)
            } else {
                afterTranscription(recording)
            }
        }
    }

    private func discardSaved(_ recording: Recording) {
        store.discard(recording)
        switch island {
        case .saved(let shown) where shown.id == recording.id: show(.hidden)
        default: hidePillOnceSaved()
        }
        guard !store.recordings.contains(where: { $0.id == recording.id }) else { return }
        if selection == recording.id { selection = nil }
        log.notice("Recording discarded: \(recording.id, privacy: .public)")
        DebugLog.shared.write("recording", "Recording discarded: \(recording.id)")
    }

    private var shouldAskForName: Bool {
        if case .prompt = island { return false }
        return !quitting && UserDefaults.standard.bool(forKey: CallNamePrompts.key)
    }

    func prepareToQuit() {
        quitting = true
        names.keepDefaults()
    }

    /// Your side being cleaned of the others' echo, by call. Observed, for `isBusy`.
    private var echoes: [Recording.ID: Task<Void, Never>] = [:]

    // ponytail: a quit mid-cleaning leaves you-cleaned.m4a in the folder and your side as recorded;
    // nothing cleans it again. Redo it at launch if that turns out to matter.
    /// Takes the others' voices out of your side, where the microphone heard them from the speakers.
    /// At background priority, on the efficiency cores: measured, a seventh of the energy at utility's,
    /// for three times as long. Waiting for it (a trim, a transcription asked for) raises it.
    /// `then`: once it's done, at default priority. Not by waiting for it, which would raise it.
    private func cancelEcho(in recording: Recording, then done: @escaping () -> Void) {
        let id = recording.id
        guard let sides = recording.sides else {
            DebugLog.shared.write("echo", "Echo cancellation skipped for \(id): separate tracks unavailable")
            return done()
        }
        echoes[id] = Task(priority: .background) {
            let started = ContinuousClock.now
            DebugLog.shared.write("echo", "Echo cancellation started for \(id)")
            do {
                if let recorded = try await Task.detached(priority: .background, operation: { try EchoCanceller.clean(sides[0], against: sides[1]) }).value {
                    log.notice("Took the others' echo out of your side of \(id, privacy: .public) in \(ContinuousClock.now - started); as recorded, it's at \(recorded.path, privacy: .public)")
                    DebugLog.shared.write("echo", "Took the others' echo out of your side of \(id) in \(ContinuousClock.now - started); as recorded, it's at \(recorded.path)")
                } else {
                    DebugLog.shared.write("echo", "Echo cancellation finished for \(id) in \(ContinuousClock.now - started): no echo detected")
                }
            } catch {
                log.error("Couldn't clean your side of the echo: \(error.localizedDescription, privacy: .public)")
                DebugLog.shared.write("echo", "Couldn't clean your side of the echo for \(id): \(error.logText)")
            }
            Task(priority: .medium) {
                done()
                echoes[id] = nil // after: a transcription asked for by `done` has started, so `isBusy` never lapses
            }
        }
    }

    /// Seconds into the audio where the movie starts.
    private static func movieStart(in session: Session) -> TimeInterval? {
        guard let audio = session.audio.startHostTime, let movie = session.screen?.startHostTime else { return nil }
        return (Double(AudioConvertHostTimeToNanos(movie)) - Double(AudioConvertHostTimeToNanos(audio))) / 1e9
    }

    /// Seconds into the recording now.
    private func position(in session: Session) -> TimeInterval {
        session.audio.position ?? Date.now.timeIntervalSince(session.recording.startedAt)
    }

    /// Marks this moment of the recording, to find it on the call's wave later.
    func mark() {
        guard let session else { return }
        let at = position(in: session)
        self.session?.recording.marks = (session.recording.marks ?? []) + [at]
        store.save(self.session!.recording) // kept even if Reprise quits mid-call
        log.notice("Marked \(Int(at))s")
        DebugLog.shared.write("recording", "Marked \(Int(at))s")
        show(.marked(at), for: .seconds(1.5))
    }

    /// Records the call Reprise is asking about, or the one going on; otherwise a recording without a call.
    func record() async {
        if case .prompt(let app) = island { await startRecording(app: app) } else { await startRecording(app: detector.active.first) }
    }

    func toggleRecording() {
        Task { session == nil ? await record() : await stopRecording() }
    }

    func dismissPrompt() {
        if case .prompt(let app) = island {
            DebugLog.shared.write("prompt", "Record prompt answered for \(app.id): ignore")
        }
        show(.hidden)
    }

    func hidePill() {
        pillHidden = true
        show(.hidden)
    }

    func showPill() {
        pillHidden = false
        if let display = session?.nextDisplay ?? session?.display { movePill(display) } // it may have been picked while the pill was hidden
        if session != nil { show(.recording) }
    }

    #if DEBUG
    func debugShow(_ state: IslandState) { island = state }
    /// A recording that captures nothing, for the tests.
    func debugRecord(_ recording: Recording, savingEvery minutes: Int = 0) {
        let audio = AudioRecorder(url: recording.partialAudioURL)
        session = Session(recording: recording, audio: audio, saver: saver(of: recording, audio, minutes: minutes))
        show(.recording)
    }
    #endif

    /// Each side's level for the pill's two dots, 0...1.
    func voices() -> (you: Float, them: Float) {
        #if DEBUG
        if session == nil, DebugSnapshots.isRunning { return (.random(in: 0...0.2), .random(in: 0.02...0.45)) }
        #endif
        return session?.audio.readVoices() ?? (0, 0)
    }

    // MARK: Island

    @ObservationIgnored private var islandTimeout: Task<Void, Never>?

    private func show(_ state: IslandState, for duration: Duration? = nil) {
        islandTimeout?.cancel()
        island = state
        if case .prompt(let app) = state {
            promptAccepted = false
            DebugLog.shared.write("prompt", "Record prompt shown for \(app.id), rule: \(app.rule.rawValue)")
            names.keepDefaults()
        }
        // The panel never takes focus, so VoiceOver wouldn't notice it.
        let spoken: String? = switch state {
        case .prompt(let app): String(localized: "\(app.name): Record this call?")
        case .problem(let message): message
        case .marked(let at): String(localized: "Marked at \(at.clock)")
        case .switched(let display): String(localized: "Recording \(display)")
        default: nil
        }
        if let spoken {
            NSAccessibility.post(element: NSApplication.shared, notification: .announcementRequested,
                                 userInfo: [.announcement: spoken, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        }
        guard let duration else { return }
        islandTimeout = Task {
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            if case .prompt(let app) = island, !promptAccepted {
                DebugLog.shared.write("prompt", "Record prompt ignored for \(app.id): timed out")
            }
            island = session == nil || pillHidden ? .hidden : .recording
        }
    }

    // MARK: Library

    func rename(_ recording: Recording, to title: String) {
        // The library's own: the detail may hold it from before the save set its duration.
        // It may also hold the ID from before the save.
        guard var recording = store.current(recording.id) else { return } // trashed
        recording.title = title
        store.save(recording)
        if session?.recording.id == recording.id { session?.recording.title = title }
    }

    /// Adds the call to Favorites, or takes it out. Also while it's recorded or saved, as a rename.
    func toggleFavorite(_ recording: Recording) {
        guard var recording = store.current(recording.id) else { return }
        recording.favorite = recording.favorite == true ? nil : true
        store.save(recording)
        if session?.recording.id == recording.id { session?.recording.favorite = recording.favorite }
    }

    /// Something is writing into a call's folder: the library mustn't move to another folder now, or
    /// it would write to the folder of the same name there, which isn't.
    var isBusy: Bool { session != nil || preroll != nil || !saving.isEmpty || names.isPending || !echoes.isEmpty || !transcribing.isEmpty }

    /// Being recorded or saved: its files aren't done yet.
    func isLive(_ recording: Recording) -> Bool {
        session?.recording.id == recording.id || startingID == recording.id || saving.contains(recording.id)
    }

    /// `shown`: the library's list as it's shown, maybe searched.
    func delete(_ recording: Recording, shown: [Recording], undo: UndoManager?) {
        guard !isLive(recording) else { return } // stop first; otherwise capture continues into the Trash
        let kept = store.recordings.first { $0.id == recording.id } ?? recording
        guard let trashed = store.delete(recording) else { return }
        if selection == recording.id { selection = Self.next(after: recording.id, in: shown.map(\.id)) }
        // Edit > Undo puts it back, as in Finder and Mail.
        undo?.registerUndo(withTarget: self) { model in
            guard (try? FileManager.default.moveItem(at: trashed, to: recording.folder)) != nil else { return }
            model.store.save(kept) // back in the list at once
            model.selection = recording.id
        }
        undo?.setActionName(String(localized: "Move to Trash"))
    }

    /// Puts a discarded call back in the library, and goes on as if it had been saved.
    func restore(_ recording: Recording) {
        guard !isLive(recording) else { return } // on its way already
        saving.insert(recording.id)
        Task {
            defer {
                saving.remove(recording.id)
                hidePillOnceSaved()
            }
            do {
                let restored = try await store.moveToLibrary(recording)
                log.notice("Recording restored: \(restored.id, privacy: .public)")
                DebugLog.shared.write("library", "Restored discarded recording \(recording.id) as \(restored.id)")
                selection = restored.id
                processSaved(restored)
            } catch {
                show(.problem(String(localized: "Couldn't restore the call: \(error.localizedDescription)")), for: .seconds(6))
            }
        }
    }

    func deleteDiscarded(_ recording: Recording) {
        guard !isLive(recording) else { return } // being restored
        let next = Self.next(after: recording.id, in: store.discarded.map(\.id))
        store.deleteDiscarded(recording)
        if selection == recording.id, !store.discarded.contains(where: { $0.id == recording.id }) { selection = next }
    }

    /// The calls being trimmed: one that waits for the library isn't moved there meanwhile.
    @ObservationIgnored private var trimming: Set<Recording.ID> = []

    /// Cuts the call down to `range`; Edit > Undo puts the call as it was back.
    func trim(_ recording: Recording, to range: ClosedRange<TimeInterval>, undo: UndoManager?) async {
        guard !isLive(recording), transcribing[recording.id] == nil else { return }
        trimming.insert(recording.id)
        defer { trimming.remove(recording.id) }
        await echoes[recording.id]?.value // not under the echo canceller's feet
        do {
            let trashed = try await store.trim(recording, to: range)
            log.notice("Trimmed \(recording.id, privacy: .public) to \(range.lowerBound)...\(range.upperBound)")
            DebugLog.shared.write("recording", "Trimmed \(recording.id) to \(range.lowerBound)...\(range.upperBound)")
            guard let trashed else { return }
            undo?.registerUndo(withTarget: self) { model in
                guard let now = model.store.current(recording.id), model.isLive(now) else { return model.untrim(recording, from: trashed) }
                Task { // on its way to the library: once it's there, or its folder would go with the call as it was
                    await model.savingWaiting?.value
                    model.untrim(recording, from: trashed)
                }
            }
            undo?.setActionName(String(localized: "Trim"))
        } catch {
            log.error("Couldn't trim: \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("recording", "Couldn't trim: \(error.logText)")
            show(.problem(String(localized: "Couldn't trim the call: \(error.localizedDescription)")), for: .seconds(6))
        }
    }

    /// Puts the call as it was before the trim back from the Trash, to where the call is now.
    private func untrim(_ recording: Recording, from trashed: URL) {
        guard let now = store.current(recording.id), !isLive(now) else { return }
        var original = recording
        original.id = now.id
        let files = FileManager.default
        guard (try? files.removeItem(at: now.folder)) != nil, (try? files.moveItem(at: trashed, to: now.folder)) != nil else { return }
        try? files.removeItem(at: now.copiesFolder)
        store.save(original)
        selection = original.id
    }

    /// Adds calls recorded elsewhere, dropped onto the library or opened with Reprise: each sound file
    /// or movie becomes a call of its own under the file's name, with its sound copied in. The file stays
    /// where it was. `transcribing`: right away, whatever Settings say, as for a file handed over to be transcribed.
    func add(_ files: [URL], transcribing: Bool = false) {
        // Not the library's own calls dragged back in, which would then be in it twice.
        let own = [RecordingStore.root, RecordingStore.local, Recording.copies].map { $0.resolvingSymlinksInPath().path + "/" }
        for file in files where UTType(filenameExtension: file.pathExtension)?.conforms(to: .audiovisualContent) == true
            && !own.contains(where: file.resolvingSymlinksInPath().path.hasPrefix) {
            // A quit waits for it, as for a call being saved: otherwise the call would stay without its sound.
            stopping = Task { [previous = stopping] in
                await add(file, transcribing: transcribing)
                await previous?.value
            }
        }
    }

    private func add(_ file: URL, transcribing: Bool) async {
        let name = file.deletingPathExtension().lastPathComponent
        var added: Recording?
        do {
            // Recorded when the file says, or else when the file was made.
            let date = try? await AVURLAsset(url: file).load(.creationDate)?.load(.dateValue)
            var recording = try store.create(app: nil, at: date ?? (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .now, inLibrary: true)
            recording.title = name
            added = recording
            saving.insert(recording.id) // until its sound is in: not played, shared or trashed
            store.save(recording)
            selection = recording.id
            try await RecordingStore.importSound(of: file, to: recording.finalAudioURL)
            let duration = try await AVURLAsset(url: recording.finalAudioURL).load(.duration).seconds
            guard duration > 0 else { throw Failure("The file has no sound to play.") }
            recording = store.recordings.first { $0.id == recording.id } ?? recording // renamed or starred meanwhile
            recording.duration = duration
            store.save(recording)
            saving.remove(recording.id)
            log.notice("Added \(recording.id, privacy: .public) from a file, \(Int(recording.duration))s")
            DebugLog.shared.write("recording", "Added \(recording.id) from a file, \(Int(recording.duration))s")
            if transcribing || UserDefaults.standard.bool(forKey: TranscriptionSettings.autoKey) { transcribe(recording) }
        } catch {
            log.error("Couldn't add a file: \(error.localizedDescription, privacy: .public)")
            DebugLog.shared.write("recording", "Couldn't add a file: \(error.logText)")
            if let added {
                store.remove(added) // only what was copied in
                saving.remove(added.id)
            }
            show(.problem(String(localized: "Couldn't add “\(name)”: \(error.localizedDescription)")), for: .seconds(6))
        }
    }

    /// Selected once `id` is trashed: the call after it, or the one before when it was the last, as in
    /// Mail and Voice Memos. While searching, the next match, not a call the search hides: ⌫ would trash that next.
    static func next(after id: Recording.ID, in list: [Recording.ID]) -> Recording.ID? {
        let rest = list.filter { $0 != id }
        return rest.dropFirst(list.firstIndex(of: id) ?? 0).first ?? rest.last
    }

    /// `then`: once it's done, whether it worked or not.
    func transcribe(_ recording: Recording, then done: @escaping (Recording) -> Void = { _ in }) {
        if transcribing[recording.id] != nil {
            afterTranscribing[recording.id, default: []].append(done)
            return
        }
        guard !isLive(recording), let service = TranscriptionSettings.service else { return done(recording) }
        transcribing[recording.id] = 0
        transcriptionErrors[recording.id] = nil
        let apiKey = TranscriptionSettings.apiKey
        let language = UserDefaults.standard.string(forKey: TranscriptionSettings.languageKey)
        let report: @Sendable (Double) async -> Void = { value in await MainActor.run { self.transcribing[recording.id] = value } }
        Task {
            await echoes[recording.id]?.value // your side is being cleaned of the echo
            DebugLog.shared.write("transcription", "Transcription started for \(recording.id)")
            do {
                // With each side in a file of its own, the transcript knows who said what, and when;
                // without, only a service that tells voices apart does.
                let transcript = if let sides = recording.sides {
                    try await Transcriber.transcribe(you: sides[0], them: sides[1], service: service, apiKey: apiKey, language: language, progress: report)
                } else {
                    // A call has you and at least one other. Untold, a diarizer took two people for one
                    // when one of them spoke little. Not a recording without a call, which may be one voice.
                    try await Transcriber.diarize(recording.audioURL, service: service, apiKey: apiKey, language: language,
                                                  minSpeakers: recording.app != nil ? 2 : nil, progress: report)
                }
                if let transcript {
                    try JSONEncoder().encode(transcript).write(to: recording.segmentsURL, options: .atomic)
                    try transcript.text.write(to: recording.transcriptURL, atomically: true, encoding: .utf8)
                } else {
                    let text = try await Transcriber.transcribe(recording.audioURL, service: service, apiKey: apiKey, language: language, progress: report)
                    try? FileManager.default.removeItem(at: recording.segmentsURL) // an earlier one would no longer match the text
                    try text.write(to: recording.transcriptURL, atomically: true, encoding: .utf8)
                }
                DebugLog.shared.write("transcription", "Transcription completed for \(recording.id)")
            } catch {
                transcriptionErrors[recording.id] = error.localizedDescription
                // A transcription server can echo credentials in its error text.
                let failure = error as NSError
                DebugLog.shared.write("transcription", "Transcription failed for \(recording.id): \(failure.domain) (\(failure.code))")
            }
            transcribing[recording.id] = nil
            store.save(store.recordings.first { $0.id == recording.id } ?? recording) // nudge observers
            let waiting = afterTranscribing.removeValue(forKey: recording.id) ?? []
            done(recording)
            for resume in waiting { resume(recording) }
        }
    }
}

/// A shortcut from the Shortcuts app that gets each call's folder once it's saved: to move the
/// files, run a script on them, or send them on. What Reprise itself doesn't do, the user's own tools can.
enum Shortcut {
    nonisolated static let key = "afterCallShortcut"

    @concurrent static func runAfterCall(in folder: URL) async {
        guard let name = UserDefaults.standard.string(forKey: key), !name.isEmpty else { return }
        DebugLog.shared.write("shortcut", "Shortcut \(name) started for \(folder.lastPathComponent)")
        await withCheckedContinuation { (finished: CheckedContinuation<Void, Never>) in
            let run = Process()
            run.executableURL = URL(filePath: "/usr/bin/shortcuts")
            run.arguments = ["run", name, "--input-path", folder.path]
            run.terminationHandler = { run in
                log.notice("Shortcut after the call ended with \(run.terminationStatus)")
                DebugLog.shared.write("shortcut", "Shortcut \(name) finished for \(folder.lastPathComponent), exit status \(run.terminationStatus)")
                finished.resume()
            }
            do { try run.run() } catch {
                log.error("Shortcut after the call didn't start: \(error.localizedDescription, privacy: .public)")
                DebugLog.shared.write("shortcut", "Shortcut \(name) failed to start for \(folder.lastPathComponent): \(error.logText)")
                finished.resume()
            }
        }
    }

    /// The user's shortcuts, by name.
    @concurrent static func all() async -> [String] {
        let list = Process(), pipe = Pipe()
        list.executableURL = URL(filePath: "/usr/bin/shortcuts")
        list.arguments = ["list"]
        list.standardOutput = pipe
        guard (try? list.run()) != nil, let data = try? pipe.fileHandleForReading.readToEnd() else { return [] }
        return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
    }
}

/// An error that is only its message.
nonisolated struct Failure: LoggedError {
    let errorDescription: String?
    let english: String

    /// `english`: for a message with another error's text in it, which is in Reprise's language.
    init(_ message: LocalizedStringResource, english: String? = nil) {
        errorDescription = String(localized: message)
        self.english = english ?? message.english
    }
}
