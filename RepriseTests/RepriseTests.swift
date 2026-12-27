import AVFoundation
import Accelerate
import AppIntents
import CoreAudio
import CoreSpotlight
import EventKit
import SwiftUI
import Synchronization
import Testing
@testable import Reprise

/// What your side goes by in a transcript, in the language of the Mac.
private let you = String(localized: "You")

@MainActor struct MeetingAppTests {
    @Test(arguments: [
        ("us.zoom.xos", "Zoom"),
        ("com.google.Chrome.helper", "Google Chrome"),
        ("company.thebrowser.dia", "Dia"),
        ("company.thebrowser.browser.helper", "Arc"),
        ("com.apple.WebKit.GPU", "Safari"),
        ("com.microsoft.teams2", "Microsoft Teams"),
        ("com.apple.mobilephone", String(localized: "Phone")),
        ("ru.yandex.desktop.telemost", "Yandex Telemost"),
    ])
    func matchesCallApps(bundleID: String, name: String) {
        #expect(MeetingApp.matching(processBundleID: bundleID)?.name == name)
    }

    @Test(arguments: ["com.apple.CoreSpeech", "com.google.Chromecast", "com.microsoft.teams2x"])
    func ignoresEverythingElse(bundleID: String) {
        #expect(MeetingApp.matching(processBundleID: bundleID) == nil)
    }

    @Test func findsTheCallSiteAmongTabs() {
        let meet = MeetingApp.callSite(in: [("https://mail.google.com/", "Inbox"), ("https://meet.google.com/abc-defg-hij", "Meet – Weekly sync")])
        #expect(meet?.name == "Google Meet" && meet?.title == "Meet – Weekly sync")
        #expect(MeetingApp.callSite(in: [("https://us02web.zoom.us/wc/123/join", "")])?.name == "Zoom")
        #expect(MeetingApp.callSite(in: [("missing value", ""), ("https://notzoom.us/", ""), ("https://google.com/meet", "")]) == nil)
    }

    @Test(arguments: [
        ("https://meet.google.com/abc-defg-hij", "Meet – Weekly sync", "Weekly sync"),
        ("https://meet.google.com/abc-defg-hij", "Weekly sync - Google Meet", "Weekly sync"),
        ("https://meet.google.com/abc-defg-hij", "Meet - abc-defg-hij", nil),
        ("https://meet.google.com/abc-defg-hij", "abc-defg-hij", nil),
        ("https://meet.google.com/abc-defg-hij", "Meet", nil),
        ("https://meet.google.com/abc-defg-hij", "Google Meet", nil),
        ("https://zoom.us/wc/123/join", "Weekly sync - Zoom", "Weekly sync"),
        ("https://zoom.us/wc/123/join", "Weekly sync | Zoom", "Weekly sync"),
        ("https://zoom.us/wc/123/join", "Weekly sync - Zoom - Google Chrome", "Weekly sync"),
        ("https://zoom.us/wc/123/join", "Zoomミーティング", nil),
        ("https://zoom.us/wc/123/join", "Zoom", nil),
        ("https://teams.microsoft.com/", "Weekly sync | Microsoft Teams", "Weekly sync"),
        ("https://teams.microsoft.com/", "Microsoft Teams", nil),
        ("https://teams.microsoft.com/", "Teams", nil),
        ("https://teams.microsoft.com/", "会議 | Microsoft Teams", nil),
        ("https://example.webex.com/", "Weekly sync - Webex - Safari", "Weekly sync"),
        ("https://meet.jit.si/weekly", "Weekly sync — Jitsi Meet — Mozilla Firefox", "Weekly sync"),
        ("https://app.slack.com/", "Weekly sync | Slack - Microsoft Edge", "Weekly sync"),
        ("https://discord.com/", "Weekly sync", "Weekly sync"),
        ("https://facetime.apple.com/", "FaceTime", nil),
        ("https://whereby.com/weekly", "ミーティング", nil),
        ("https://app.chime.aws/", "Weekly sync | Amazon Chime", "Weekly sync"),
    ] as [(String, String, String?)])
    func namesWebCallsFromTheirTabs(url: String, page: String, title: String?) throws {
        let site = try #require(MeetingApp.callSite(in: [(url, page)]))
        #expect(MeetingApp(id: "com.google.Chrome", name: site.name, page: site.title).provisionalTitle == title)
    }

    @Test(arguments: [
        (["Zoom Workplace", "Zoom Meeting", "  Weekly sync  ", "Sync"], "Weekly sync"),
        (["Zoom Workplace", "Zoom Meeting", "Zoomミーティング", "Zoom", "Meeting", "Call", "通話", " \n"], nil),
        ([], nil),
    ] as [([String], String?)])
    func selectsTheMostSpecificWindowTitle(windows: [String], title: String?) {
        let zoom = MeetingApp(id: "us.zoom.xos", name: "Zoom")
        #expect(zoom.bestWindowTitle(in: windows) == title)
    }

    @Test func keepsTheCallPageOutOfSavedMetadata() throws {
        let app = MeetingApp(id: "us.zoom.xos", name: "Zoom", page: "Weekly sync")
        let decoded = try JSONDecoder().decode(MeetingApp.self, from: JSONEncoder().encode(app))
        #expect(decoded.id == app.id && decoded.name == app.name)
        #expect(decoded.page == nil)
    }

    /// A call in `avconferenced` is FaceTime's when it's in front or open alone, else the Phone's.
    @Test func conferenceDaemonGoesToTheCallApp() {
        let (faceTime, phone) = (MeetingApp.faceTime.id, MeetingApp.phone.id)
        #expect(MeetingApp.conferenceApp(frontmost: nil, running: []) == .phone) // answered from the notification
        #expect(MeetingApp.conferenceApp(frontmost: nil, running: [faceTime]) == .faceTime)
        #expect(MeetingApp.conferenceApp(frontmost: nil, running: [faceTime, phone]) == .phone)
        #expect(MeetingApp.conferenceApp(frontmost: faceTime, running: [faceTime, phone]) == .faceTime)
    }
}

@MainActor struct ExcludedSiteTests {
    @Test(arguments: [
        ("example.com", "https://example.com/", true),
        ("example.com", "http://App.Example.COM/any?x#y", true),
        ("example.com", "https://example.com:8443/", true),
        ("example.com", "https://notexample.com/", false),
        ("example.com", "https://example.com.evil.com/", false),
        ("example.com", "https://example.com@evil.com/", false),
        ("example.com", "https://evil.com/?u=https://example.com/", false),
        ("example.com", "missing value", false),
        ("example.com/app", "https://example.com/app", true),
        ("example.com/app", "https://sub.example.com/app/x", true),
        ("example.com/app", "https://example.com/app?x", true),
        ("example.com/app", "https://example.com/app#x", true),
        ("example.com/app", "https://example.com/apple", false),
        ("example.com/app", "https://example.com/App", false),
        ("example.com/app", "https://example.com/", false),
        ("example.com/会議", "https://example.com/%E4%BC%9A%E8%AD%B0/1", true),
        ("日本語.jp", "https://xn--wgv71a119e.jp/", true),
        ("localhost:3000", "http://localhost:3000/x", true),
        ("localhost:3000", "http://localhost:3001/", false),
        ("localhost", "http://localhost:3001/", true),
        ("example.com:443", "https://example.com/", true),
        ("example.com:443", "http://example.com/", false),
        ("[::1]:3000", "http://[::1]:3000/", true),
    ])
    func matchesHostAndPath(site: String, page: String, matches: Bool) throws {
        #expect(try #require(ExcludedSite(site)).matches(page) == matches)
    }

    @Test(arguments: [
        ("  Example.COM \n", "example.com"),
        ("https://example.com/", "example.com"),
        ("HTTP://example.com/App/", "example.com/App"),
        ("*.example.com", "example.com"),
        ("https://*.example.com/*", "example.com"),
        ("example.com/app/*", "example.com/app"),
        ("example.com/app/?q=1#top", "example.com/app"),
        ("example.com?q=/a", "example.com"),
        ("localhost:3000/", "localhost:3000"),
    ])
    func normalizesInput(input: String, text: String) throws {
        let site = try #require(ExcludedSite(input))
        #expect(site.text == text)
        #expect(ExcludedSite(site.text) == site) // as saved and read back
    }

    @Test(arguments: ["", "  ", "*", "/app", "https://", "exa mple.com", "example..com", ".example.com", "a*b.com",
                      "example.com:", "example.com:port", "example.com:99999", "me@example.com", "ftp://example.com", "a%20b.com"])
    func rejectsWhatIsNoHost(input: String) {
        #expect(ExcludedSite(input) == nil)
    }

    @Test func knowsTheSameSite() {
        #expect(ExcludedSite("https://Example.com/app/") == ExcludedSite("example.com/app"))
        #expect(ExcludedSite("example.com/App") != ExcludedSite("example.com/app"))
        #expect(ExcludedSite("example.com:3000") != ExcludedSite("example.com"))
    }

    @Test func decidesByTheFrontTabs() throws {
        let example = try #require(ExcludedSite("example.com")), discord = try #require(ExcludedSite("discord.com"))
        let meetTab = ("https://meet.google.com/abc-defg-hij", "Weekly sync"), exampleTab = ("https://example.com/", "Example")
        let discordTab = ("https://discord.com/channels/1", "Discord"), mailTab = ("https://mail.google.com/", "Inbox")
        let meet = MeetingApp.CallPage.call(name: "Google Meet", title: "Weekly sync")
        #expect(MeetingApp.callPage(in: [exampleTab, meetTab], excluding: [example]) == meet)
        #expect(MeetingApp.callPage(in: [mailTab, exampleTab], excluding: [example]) == .excluded(example))
        #expect(MeetingApp.callPage(in: [mailTab], excluding: [example]) == .other)
        #expect(MeetingApp.callPage(in: [], excluding: [example]) == .unknown)
        // A call site can be excluded too, and doesn't hide another one.
        #expect(MeetingApp.callPage(in: [discordTab], excluding: [discord]) == .excluded(discord))
        #expect(MeetingApp.callPage(in: [discordTab, meetTab], excluding: [discord]) == meet)
        // Without excluded sites, as ever.
        #expect(MeetingApp.callPage(in: [exampleTab, meetTab], excluding: []) == meet)
        #expect(MeetingApp.callPage(in: [exampleTab], excluding: []) == .other)
    }
}

@MainActor struct PassedOverCallsTests {
    let chrome = MeetingApp.known.first { $0.id == "com.google.Chrome" }!
    let meet = MeetingApp.CallPage.call(name: "Google Meet", title: "Weekly sync")

    @Test func startsOnceACallSiteIsInFront() async throws {
        let example = try #require(ExcludedSite("example.com"))
        let calls = PassedOverCalls(checkingEvery: .milliseconds(5))
        var pages: [MeetingApp.CallPage] = [.excluded(example), .unknown, .other, .other, meet, meet]
        var started = 0
        await confirmation { left in
            await withCheckedContinuation { done in
                calls.watch(chrome, look: { [chrome] in (chrome, pages.removeFirst()) }) { _ in
                    calls.stopAll() // as the recording's start does
                    #expect(!Task.isCancelled)
                    started += 1
                    left()
                    done.resume()
                }
            }
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(started == 1 && pages.count == 1) // no more looks
    }

    /// Mail or a search in front, with the excluded page behind it still using the microphone.
    @Test func keepsLookingWhileAnotherPageIsInFront() async {
        let calls = PassedOverCalls(checkingEvery: .milliseconds(5))
        var looks = 0, started = 0
        await withCheckedContinuation { done in
            calls.watch(chrome, look: { [chrome] in
                looks += 1
                if looks == 10 { done.resume() }
                return (chrome, .other)
            }) { _ in
                started += 1
                if looks < 10 { done.resume() } // no more looks would come: fail, not hang
            }
        }
        calls.stopAll()
        #expect(looks >= 10 && started == 0)
    }

    @Test func stopsForGoodAndChecksEachBrowserOnce() async throws {
        let calls = PassedOverCalls(checkingEvery: .milliseconds(20))
        var started: [String] = []
        let look = { [chrome, meet] in (app: chrome, page: meet) }
        calls.watch(chrome, look: look) { _ in started.append("stopped") }
        calls.stop(chrome)
        calls.watch(chrome, look: look) { _ in started.append("all stopped") }
        calls.stopAll()
        calls.watch(chrome, look: look) { _ in started.append("replaced") }
        calls.watch(chrome, look: look) { _ in started.append("last") }
        try await Task.sleep(for: .milliseconds(300))
        #expect(started == ["last"])
    }
}

struct MixDownTests {
    /// Mixes interleaved Float32 streams through `AudioRecorder.mixDown`, each side into its own buffer too with `sides`.
    private func mix(_ streams: [(channels: Int, samples: [Float])], micChannels: Int, sides: Bool = false, gains: (you: Float, them: Float) = (1, 1)) -> (samples: [Float], you: Float, them: Float, sides: [[Float]]) {
        let list = AudioBufferList.allocate(maximumBuffers: streams.count)
        let samples = streams.map { stream in
            let pointer = UnsafeMutablePointer<Float>.allocate(capacity: stream.samples.count)
            pointer.initialize(from: stream.samples, count: stream.samples.count)
            return pointer
        }
        let out = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        let you = UnsafeMutablePointer<Float>.allocate(capacity: 64), them = UnsafeMutablePointer<Float>.allocate(capacity: 64)
        defer {
            samples.forEach { $0.deallocate() }
            [out, you, them].forEach { $0.deallocate() }
            free(list.unsafeMutablePointer)
        }
        for (i, stream) in streams.enumerated() {
            list[i] = AudioBuffer(mNumberChannels: UInt32(stream.channels), mDataByteSize: UInt32(stream.samples.count * 4), mData: samples[i])
        }
        let (frames, youPeak, themPeak, _) = AudioRecorder.mixDown(list, micChannels: micChannels, into: out, sides: sides ? (you, them) : nil, gains: gains, capacity: 64)
        let read = { (buffer: UnsafeMutablePointer<Float>) in Array(UnsafeBufferPointer(start: buffer, count: frames)) }
        return (read(out), youPeak, themPeak, sides ? [read(you), read(them)] : [])
    }

    @Test func sumsMicAndSystem() {
        #expect(mix([(1, [0.5, -0.5]), (1, [0.25, 0.25])], micChannels: 1).samples == [0.75, -0.25])
    }

    @Test func measuresEachSideSeparately() {
        let result = mix([(2, [0.2, -0.6, 0, 0]), (1, [0.1, 0.3])], micChannels: 2)
        #expect(result.you == 0.6)
        #expect(result.them == 0.3)
    }

    @Test func averagesChannelsWithinEachSource() {
        // Stereo interleaved mic (L, R, L, R) + mono system.
        #expect(mix([(2, [0.2, 0.4, 0, 0]), (1, [0.1, 0.5])], micChannels: 2).samples == [0.3 + 0.1, 0.5])
    }

    @Test func clipsInsteadOfWrapping() {
        #expect(mix([(1, [0.9]), (1, [0.9])], micChannels: 1).samples == [1])
    }

    @Test func keepsEachSideOnItsOwn() {
        let result = mix([(2, [0.2, 0.4, 0.9, 0.9]), (1, [0.1, 0.5])], micChannels: 2, sides: true)
        #expect(result.sides == [[0.3, 0.9], [0.1, 0.5]])
        #expect(result.samples == [0.3 + 0.1, 1]) // the same mix as without the sides
    }

    /// The gains level the mix; the sides keep the sound as it came.
    @Test func levelsTheMixNotTheSides() {
        #expect(mix([(1, [0.2]), (1, [0.1])], micChannels: 1, gains: (0.5, 2)).samples == [0.1 + 0.2])
        let result = mix([(1, [0.2]), (1, [0.1])], micChannels: 1, sides: true, gains: (0.5, 2))
        #expect(result.sides == [[0.2], [0.1]])
        #expect(result.samples == [0.1 + 0.2])
    }

    @Test func staysInsideAShortBuffer() {
        #expect(mix([(1, [0.5, 0.5]), (1, [0.25])], micChannels: 1).samples == [0.75, 0.5])
    }

    /// A headset microphone at 24 kHz going into a 48 kHz file, 40 ms at a time.
    @Test func resamplesAMicrophoneAtAnotherRate() throws {
        let mic = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
        let converter = AVAudioConverter(from: mic, to: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!)!
        let cycle = AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: 960)!
        cycle.frameLength = 960
        let out = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 4096)!
        var total = 0
        for _ in 0..<25 {
            try AudioRecorder.convert(cycle, with: converter, into: out)
            total += Int(out.frameLength)
        }
        #expect(abs(total - 48_000) < 200) // a second in, a second out: the sound keeps its speed
    }
}

struct LevelerTests {
    private let cycle = 0.04

    /// A minute of the two sides taking turns: you at −20 dBFS, a guest at −38.
    @Test func bringsAQuietGuestUpAndALoudMicDown() {
        var leveler = Leveler()
        for n in 0..<1500 {
            let yours = n / 50 % 2 == 0 // two seconds each
            leveler.listen(you: (yours ? 0.01 : 1e-7, 0.3), them: (yours ? 1e-7 : 1.6e-4, 0.05), seconds: cycle)
        }
        let decibels = { (gain: Float) in 20 * log10(gain) }
        #expect(abs(decibels(leveler.gains.you) - -3) < 0.5) // to −23
        #expect(abs(decibels(leveler.gains.them) - 9) < 0.5) // as far up as it goes
    }

    /// No speech, no judgment: silence and the other side's echo leave the gains alone.
    @Test func leavesPausesAndEchoAlone() {
        var leveler = Leveler()
        for _ in 0..<1500 { leveler.listen(you: (1e-6, 0.01), them: (1e-4, 0.05), seconds: cycle) } // you only hear their echo
        #expect(leveler.gains.you == 1)
    }

    /// Never into clipping: a shout brings the gain down at once.
    @Test func neverClips() {
        var leveler = Leveler()
        for _ in 0..<1500 { leveler.listen(you: (1e-5, 0.05), them: (1e-7, 0), seconds: cycle) } // quiet: up to +9 dB
        leveler.listen(you: (1e-2, 0.9), them: (1e-7, 0), seconds: cycle)
        #expect(leveler.gains.you * 0.9 <= 1)
    }
}

@MainActor struct MeetingDetectorTests {
    let zoom = MeetingApp.known.first { $0.id == "us.zoom.xos" }!
    let chrome = MeetingApp.known.first { $0.id == "com.google.Chrome" }!

    typealias Step = (after: TimeInterval, microphone: Set<MeetingApp>, audible: Set<MeetingApp>)

    /// `wakingAt`: the step the Mac wakes up before.
    private func events(_ steps: [Step], wakingAt wake: Int? = nil) -> [String] {
        let detector = MeetingDetector()
        var events: [String] = []
        detector.onStart = { events.append("start \($0.name)") }
        detector.onEnd = { events.append("end \($0.name)") }
        let start = Date.now
        for (index, step) in steps.enumerated() {
            if index == wake { detector.forgetCalls() }
            detector.update(now: start + step.after, microphone: step.microphone, audible: step.audible)
        }
        return events
    }

    @Test func callAppSurvivesALongMuteAndEndsWhenSilent() {
        let muted: [Step] = [
            (0, [zoom], [zoom]),
            (1, [zoom], [zoom]), // a quick mic check isn't a call yet
            (2, [zoom], [zoom]),
            (200, [], [zoom]), // muted for minutes with the mic closed, still playing the others
        ]
        #expect(events(muted) == ["start Zoom"])
        #expect(events(muted + [(201, [], [])]) == ["start Zoom", "end Zoom"]) // silent: the call is over
        #expect(events(muted + [(303, [], [zoom])]) == ["start Zoom", "end Zoom"]) // sound left running after the call
    }

    /// The recording stopped at sleep, so a call that goes on after the wake gets its prompt again.
    @Test func callGoingOnAfterSleepStartsAgain() {
        let call: [Step] = [(0, [zoom], [zoom]), (2, [zoom], [zoom])]
        let reconnected: [Step] = [(600, [zoom], [zoom]), (602, [zoom], [zoom])]
        #expect(events(call + reconnected) == ["start Zoom"])
        #expect(events(call + reconnected, wakingAt: 2) == ["start Zoom", "start Zoom"])
    }

    /// A call joined while another was recorded is still going on as that one ends, so it can be offered then.
    @Test func callJoinedDuringAnotherIsOnWhenThatEnds() {
        let detector = MeetingDetector()
        var goingOn: Set<MeetingApp>?
        detector.onEnd = { _ in goingOn = detector.active }
        let start = Date.now
        let steps: [(after: TimeInterval, microphone: Set<MeetingApp>)] = [(0, [zoom]), (2, [zoom]), (60, [zoom, chrome]), (62, [zoom, chrome]), (100, [chrome])]
        for step in steps { detector.update(now: start + step.after, microphone: step.microphone, audible: step.microphone) }
        #expect(goingOn == [chrome])
    }

    @Test func browserEndsSoonAfterTheMicCloses() {
        #expect(events([
            (0, [chrome], [chrome]),
            (2, [chrome], [chrome]),
            (5, [], [chrome]), // a video still playing after the call
            (13, [], [chrome]),
        ]) == ["start Google Chrome", "end Google Chrome"])
    }
}

@MainActor struct PlayerTests {
    /// Made at the first play: a seek before it only says where that play starts.
    @Test func firstPlayStartsWhereItWasSeeked() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-player-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 480_000)!
        silence.frameLength = 480_000
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: silence)
        let player = Player(url: url)
        player.seek(to: 4)
        #expect(player.time == 4)
        player.avPlayer.volume = 0
        player.toggle()
        try await Task.sleep(for: .milliseconds(300))
        #expect(abs(player.avPlayer.currentTime().seconds - 4) < 1)
        player.toggle()
    }
}

struct WaveformTests {
    /// A short, silent file (what missing permissions produce) still fills every bar.
    @Test func silentShortFileHasAllBars() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-silent-\(UUID()).caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 50)!
        buffer.frameLength = 50
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let peaks = await Waveform.peaks(of: url, count: 120)
        #expect(peaks.count == 120)
    }

    /// A bar longer than a read is put together from several, and is its own part's loudness.
    @Test func longBarsAreTheirOwnPartsLoudness() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-bars-\(UUID()).caf")
        defer { [url, url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).waveform")].forEach { try? FileManager.default.removeItem(at: $0) } }
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 200_001)!
        buffer.frameLength = 200_001 // a frame past the bars, left out
        for i in 0..<200_001 { buffer.floatChannelData![0][i] = (i < 100_000 ? 0.1 : 0.4) * sin(Float(i) * 0.05) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let peaks = await Waveform.peaks(of: url, count: 2)
        #expect(peaks.count == 2 && abs(peaks[0] - 0.5) < 0.01 && peaks[1] == 1) // a quarter as loud, under the square root
    }
}

struct EncoderDelayTests {
    /// A click written at 1 s plays `encoderDelay` frames later: the screen recording's sound is lined up by it.
    @Test func aacStartsLateByTheEncoderDelay() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-delay-\(UUID()).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        let file = try ADTSWriter(url: url, rate: 48_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.format, frameCapacity: 96_000)!
        buffer.frameLength = 96_000
        for i in 48_000..<48_096 { buffer.floatChannelData![0][i] = 0.9 * sin(Float(i) * 2 * .pi / 24) } // 2 kHz
        try file.encode(buffer)
        file.close()

        let back = try AVAudioFile(forReading: url)
        let read = AVAudioPCMBuffer(pcmFormat: back.processingFormat, frameCapacity: AVAudioFrameCount(back.length))!
        try back.read(into: read)
        let onset = UnsafeBufferPointer(start: read.floatChannelData![0], count: Int(read.frameLength)).firstIndex { abs($0) > 0.2 }
        #expect(onset.map { abs($0 - (48_000 + AudioRecorder.encoderDelay)) < 24 } == true)
    }

    /// A microphone at another rate, resampled to the file's as it's recorded: 5 s in, 5 s in the file.
    /// A headset's 24 kHz goes up to the file's 48; a studio interface's 192 kHz comes down to them.
    @Test(arguments: [(24_000, 48_000), (192_000, AudioRecorder.fileRate(for: 192_000))] as [(Double, Double)])
    func aMicrophoneAtAnotherRateKeepsItsLength(rate: Double, fileRate: Double) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-rate-\(UUID()).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try ADTSWriter(url: url, rate: fileRate)
        let mic = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
        let converter = AVAudioConverter(from: mic, to: writer.format)!
        let frames = Int(rate / 25)
        let cycle = AVAudioPCMBuffer(pcmFormat: mic, frameCapacity: AVAudioFrameCount(frames))!
        cycle.frameLength = AVAudioFrameCount(frames)
        let resampled = AVAudioPCMBuffer(pcmFormat: writer.format, frameCapacity: 4096)!
        for c in 0..<125 { // 40 ms each
            for i in 0..<frames { cycle.floatChannelData![0][i] = 0.3 * sin(Float(c * frames + i) * 0.1 * 24_000 / Float(rate)) }
            try AudioRecorder.convert(cycle, with: converter, into: resampled)
            try writer.encode(resampled)
            _ = writer.writeIfDue()
        }
        writer.close()
        let seconds = Double(try AVAudioFile(forReading: url).length) / fileRate
        #expect(abs(seconds - 5) < 0.1)
    }

    /// Every rate a microphone runs at gets files: AAC goes no higher than 96 kHz.
    @Test(arguments: [8_000.0, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000, 384_000])
    func everyMicrophoneRateIsRecorded(rate: Double) throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-rate-\(UUID()).aac")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try ADTSWriter(url: url, rate: AudioRecorder.fileRate(for: rate)).format.sampleRate <= 48_000)
    }

    /// The same bytes AVAudioFile writes, whatever the IO cycles' sizes and however often it writes.
    @Test(arguments: [48_000.0, 44_100, 24_000])
    func writesWhatAVAudioFileWrites(rate: Double) throws {
        let ours = FileManager.default.temporaryDirectory.appending(path: "reprise-ours-\(UUID()).aac")
        let theirs = FileManager.default.temporaryDirectory.appending(path: "reprise-theirs-\(UUID()).aac")
        defer { [ours, theirs].forEach { try? FileManager.default.removeItem(at: $0) } }
        let writer = try ADTSWriter(url: ours, rate: rate)
        let file = try AVAudioFile(forWriting: theirs, settings: AudioRecorder.fileSettings(rate: rate), commonFormat: .pcmFormatFloat32, interleaved: false)
        let cycle = AVAudioPCMBuffer(pcmFormat: writer.format, frameCapacity: 4096)!
        for c in 0..<200 {
            cycle.frameLength = [1920, 1764, 960, 4096, 37][c % 5]
            for i in 0..<Int(cycle.frameLength) { cycle.floatChannelData![0][i] = 0.3 * sin(Float(c * 4096 + i) * 0.02) }
            try writer.encode(cycle)
            _ = writer.writeIfDue()
            try file.write(from: cycle)
        }
        writer.close()
        file.close()
        #expect(try Data(contentsOf: ours) == Data(contentsOf: theirs))
    }
}

struct UpdaterTests {
    private func release(_ tag: String) -> Updater.Release {
        Updater.Release(tag_name: tag, html_url: URL(string: "https://github.com")!, assets: [])
    }

    @Test(arguments: [("v0.4.0", "0.3.0", true), ("v0.10.0", "0.9.0", true), ("0.3.1", "0.3.0", true),
                      ("v0.3.0", "0.3.0", false), ("v0.2.9", "0.3.0", false), ("v0.9.0", "0.10.0", false)])
    func comparesVersionsNumerically(tag: String, current: String, newer: Bool) {
        #expect(release(tag).isNewer(than: current) == newer)
    }

    /// This very app has its own signature, so it passes as an update only to an older version.
    @MainActor @Test func installsOnlyANewerVersion() throws {
        let app = Bundle.main.bundleURL
        try Updater.verify(app, newerThan: "0.0.1")
        #expect(throws: Failure.self) { try Updater.verify(app, newerThan: Updater.current) }
        #expect(throws: Failure.self) { try Updater.verify(app, newerThan: "99.0") }
    }
}

struct TranscriptionServiceTests {
    @Test(arguments: [("http://192.168.1.135:9001", "http://192.168.1.135:9001/v1/audio/transcriptions"),
                      ("http://localhost:8000/", "http://localhost:8000/v1/audio/transcriptions"),
                      ("https://api.groq.com/openai/v1", "https://api.groq.com/openai/v1/audio/transcriptions"),
                      ("http://localhost:8000/v1/audio/transcriptions", "http://localhost:8000/v1/audio/transcriptions")])
    func completesTheServerAddress(baseURL: String, endpoint: String) {
        #expect(TranscriptionService(baseURL: baseURL, model: "").endpoint?.absoluteString == endpoint)
    }

    @Test(arguments: [("http://localhost:8000/v1", true), ("http://127.0.0.1:8178/v1", true), ("http://[::1]:8000/v1", true),
                      ("http://192.168.1.135:9001", true), ("http://10.0.0.5:8000/v1", true), ("http://172.20.1.1/v1", true),
                      ("http://studio.local:8000/v1", true), ("http://[fd12::1]:8000/v1", true),
                      ("http://172.32.1.1/v1", false), ("http://10.0.0.5.nip.io/v1", false), ("https://api.openai.com/v1", false),
                      ("http://8.8.8.8/v1", false), ("http://[2001:db8::1]/v1", false), ("not a url", false)])
    func takesCallsWholeOnThisMacAndTheLocalNetwork(baseURL: String, isLocal: Bool) {
        #expect(TranscriptionService(baseURL: baseURL, model: "").isLocal == isLocal)
    }
}

/// Reads the library as a store does, and holds the reads numbered in `holding` (from 1) once they've
/// read it, until they're let through: what they give the store is what was there before.
private actor HeldReads {
    private let holding: Set<Int>
    private(set) var started = 0, mostAtOnce = 0
    private var reading = 0, haveRead = 0, haveReturned = 0
    private var held: [Int: CheckedContinuation<Void, Never>] = [:]
    private var released: Set<Int> = []
    private var waiting: [(returned: Bool, count: Int, continuation: CheckedContinuation<Void, Never>)] = []
    /// The calls the last read has read, not only seen unchanged or left for later.
    private(set) var lastRead: Set<Recording.ID> = []

    init(holding: Set<Int>) { self.holding = holding }

    func read(_ root: URL, _ wanted: RecordingStore.Wanted) async -> RecordingStore.Files? {
        started += 1
        let number = started
        reading += 1
        mostAtOnce = max(mostAtOnce, reading)
        let files = await RecordingStore.readLibrary(at: root, for: wanted)
        haveRead += 1
        lastRead = Set(files?.read.map(\.id) ?? [])
        wake()
        if holding.contains(number), !released.contains(number) { await withCheckedContinuation { held[number] = $0 } }
        reading -= 1
        haveReturned += 1
        wake()
        return files
    }

    func release(_ number: Int) {
        released.insert(number)
        held.removeValue(forKey: number)?.resume()
    }

    /// Once `count` reads have read the library: those held are holding.
    func reached(_ count: Int) async { await wait(returned: false, count) }
    /// Once `count` reads have given the store what they read.
    func returned(_ count: Int) async { await wait(returned: true, count) }

    private func wait(returned: Bool, _ count: Int) async {
        guard (returned ? haveReturned : haveRead) < count else { return }
        await withCheckedContinuation { waiting.append((returned, count, $0)) }
    }

    private func wake() {
        waiting.removeAll { waiter in
            guard (waiter.returned ? haveReturned : haveRead) >= waiter.count else { return false }
            waiter.continuation.resume()
            return true
        }
    }
}

nonisolated struct DisplayTests {
    static let two = [display(1, "Built-in", x: 0), display(2, "LG", x: -1920)]

    static func display(_ id: CGDirectDisplayID, _ name: String, x: CGFloat, y: CGFloat = 0) -> Display {
        Display(id: id, name: name, frame: CGRect(x: x, y: y, width: 1920, height: 1080))
    }

    @Test func automaticIsTheCallsDisplayThenTheMain() {
        #expect(Display.pick(nil, call: 2, main: 1, among: Self.two) == 2)
        #expect(Display.pick(nil, call: nil, main: 1, among: Self.two) == 1)
        #expect(Display.pick(nil, call: 9, main: 9, among: Self.two) == 1)
        #expect(Display.pick(nil, call: nil, main: 1, among: []) == nil)
    }

    @Test func theDisplayAskedForHasNoStandIn() {
        #expect(Display.pick(2, call: 1, main: 1, among: Self.two) == 2)
        #expect(Display.pick(2, call: 1, main: 1, among: [Self.two[0]]) == nil)
    }

    @Test func aSingleDisplayIsRecorded() {
        #expect(Display.pick(nil, call: nil, main: 1, among: [Self.two[0]]) == 1)
        #expect(Display.names(of: [Self.two[0]]) == [1: "Built-in"])
    }

    @Test func findsTheCallsDisplay() {
        let big = (title: "Docs" as String?, frame: CGRect(x: 0, y: 0, width: 1900, height: 1000))
        let call = (title: "Meet – Sync - Chrome" as String?, frame: CGRect(x: -900, y: 0, width: 1000, height: 500)) // mostly on the left one
        #expect(Display.showingCall(in: [big, call], tabTitle: "Meet – Sync", among: Self.two) == 2)
        #expect(Display.showingCall(in: [big, call], tabTitle: nil, among: Self.two) == 1)
        #expect(Display.showingCall(in: [], tabTitle: nil, among: Self.two) == nil)
    }

    @Test func sameNamesAreToldApart() {
        let left = String(localized: "\("LG") (Left)"), right = String(localized: "\("LG") (Right)")
        let top = String(localized: "\("LG") (Top)"), bottom = String(localized: "\("LG") (Bottom)")
        #expect(Display.names(of: [Self.display(1, "LG", x: 1920), Self.display(2, "LG", x: 0), Self.display(3, "Built-in", x: 5000)])
            == [1: right, 2: left, 3: "Built-in"])
        #expect(Display.names(of: [Self.display(1, "LG", x: 0), Self.display(2, "LG", x: 300, y: -1080)]) == [1: bottom, 2: top])
        #expect(Display.names(of: [Self.display(1, "LG", x: 1920), Self.display(2, "LG", x: 0), Self.display(3, "LG", x: 3840)])
            == [1: "LG (2)", 2: "LG (1)", 3: "LG (3)"])
    }
}

struct PanelSpotTests {
    private static let size = CGSize(width: 500, height: 100)
    /// The main screen, and another on its left, a bit lower.
    private static let main = screen(1, x: 0, y: 0), left = screen(2, x: -1920, y: -200)

    private static func screen(_ id: Display.ID, x: CGFloat, y: CGFloat) -> PanelSpot.Screen {
        PanelSpot.Screen(id: id, frame: CGRect(x: x, y: y, width: 1920, height: 1080), visibleFrame: CGRect(x: x, y: y + 50, width: 1920, height: 1000))
    }

    @Test func theCallsScreenThenThePointers() {
        let both = [Self.main, Self.left]
        #expect(PanelSpot.screen(call: 2, mouse: CGPoint(x: 10, y: 10), among: both)?.id == 2)
        #expect(PanelSpot.screen(call: nil, mouse: CGPoint(x: -10, y: -100), among: both)?.id == 2)
        #expect(PanelSpot.screen(call: 9, mouse: CGPoint(x: 10, y: 10), among: both)?.id == 1)
        #expect(PanelSpot.screen(call: nil, mouse: CGPoint(x: -10, y: 880), among: both)?.id == 2) // at its very top
        #expect(PanelSpot.screen(call: nil, mouse: CGPoint(x: 9999, y: 0), among: both)?.id == 1)
        #expect(PanelSpot.screen(call: 2, mouse: .zero, among: []) == nil)
    }

    @Test func theUsersSpotWinsWhileItsScreenIsConnected() {
        let saved = CGPoint(x: -1500, y: -100)
        for spot in [PanelSpot.top, .corner] {
            #expect(spot.origin(saved: saved, size: Self.size, on: Self.main, among: [Self.main, Self.left]) == saved)
            #expect(spot.origin(saved: saved, size: Self.size, on: Self.main, among: [Self.main])
                == spot.origin(saved: nil, size: Self.size, on: Self.main, among: [Self.main]))
        }
    }

    @Test func aSpotWithOnlyTheEdgeOnAScreenIsGone() {
        let saved = CGPoint(x: -400, y: 300) // the pill itself was on the left one
        for spot in [PanelSpot.top, .corner] {
            #expect(spot.origin(saved: saved, size: Self.size, on: Self.main, among: [Self.main, Self.left]) == saved)
            #expect(spot.origin(saved: saved, size: Self.size, on: Self.main, among: [Self.main]) != saved)
        }
        let bottom = CGPoint(x: 700, y: -20) // a pill at the bottom of the screen, its clear panel past it
        #expect(PanelSpot.top.origin(saved: bottom, size: Self.size, on: Self.main, among: [Self.main]) == bottom)
    }

    @Test func otherwiseAtTheTopOfTheScreen() {
        let both = [Self.main, Self.left]
        #expect(PanelSpot.top.origin(saved: nil, size: Self.size, on: Self.main, among: both) == CGPoint(x: 710, y: 950))
        #expect(PanelSpot.top.origin(saved: nil, size: Self.size, on: Self.left, among: both) == CGPoint(x: -1210, y: 750))
        #expect(PanelSpot.corner.origin(saved: nil, size: Self.size, on: Self.main, among: both) == CGPoint(x: 1408, y: 938))
        #expect(PanelSpot.corner.origin(saved: nil, size: Self.size, on: Self.left, among: both) == CGPoint(x: -512, y: 738))
    }

    /// Taken to a screen, or kept on it, the pill isn't put at a spot that only reaches into that screen.
    @Test func aSpotAcrossTheEdgeIsOnOneScreen() {
        let both = [Self.main, Self.left], saved = CGPoint(x: -240, y: 300) // its middle 10 points into the main one
        #expect(PanelSpot.top.origin(saved: saved, size: Self.size, on: Self.main, among: both, staying: true) == saved)
        #expect(PanelSpot.top.origin(saved: saved, size: Self.size, on: Self.left, among: both, staying: true) == CGPoint(x: -1210, y: 750))
        #expect(PanelSpot.top.origin(saved: saved, size: Self.size, on: Self.left, among: both) == saved)
    }

    /// The pill's screen is the one under the middle of its capsule, not of the clear panel around it.
    @Test func theCapsuleDecidesTheScreen() {
        let both = [Self.main, Self.left]
        /// A panel with its capsule's middle there.
        let screen = { (x: CGFloat, y: CGFloat, among: [PanelSpot.Screen]) in
            PanelSpot.top.screen(of: CGRect(x: x - 250, y: y + 24 - 100, width: 500, height: 100), among: among)?.id
        }
        #expect(screen(960, 500, both) == 1)
        #expect(screen(-960, -150, both) == 2) // below the main one's bottom
        #expect(screen(0, 500, both) == 1 && screen(-1, 500, both) == 2) // the edge, with most of the panel or half of it past it
        #expect(screen(100, 5, both) == 1) // most of the panel is below the screen
        #expect(screen(-10, 1000, both) == 1 && screen(-900, 1000, both) == 2) // over no screen: the nearest
        #expect(screen(-960, 500, [Self.main]) == 1)
        #expect(screen(0, 0, []) == nil)
    }

    /// Only the display the drag ends on counts, and only if it's another one.
    @Test func aDragCountsWhereItEnds() {
        var drag = PillDrag(from: 1)
        let isOver = { (pressed: Bool) in drag.isOver(isPressed: pressed) }
        drag.moved(to: 1)
        #expect(drag.target == nil) // within the screen
        drag.moved(to: 2)
        #expect(drag.target == 2)
        #expect(!isOver(true))
        drag.moved(to: 1)
        #expect(!isOver(false))
        drag.moved(to: 3) // the last of a quick flick, reported after the release
        #expect(!isOver(false))
        #expect(isOver(false) && drag.target == 3)

        drag = PillDrag(from: 1)
        drag.moved(to: 2)
        drag.moved(to: 1)
        #expect(drag.target == nil) // there and back
    }

    /// The display under the pill is disconnected during a drag: Reprise puts it on another one, which
    /// isn't the user's choice until they drag it on.
    @Test func reprisesOwnMoveIsNoDrop() {
        var drag = PillDrag(from: 1)
        drag.moved(to: 2)
        drag.restart(on: 3)
        #expect(drag.target == nil)
        drag.moved(to: 1)
        #expect(drag.target == 1)
    }

    @Test func theIslandKeepsItsScreenDuringARecording() {
        let prompt = IslandState.prompt(MeetingApp.known[0])
        #expect(IslandPanel.picksScreen(for: prompt, recording: nil, last: "a", isShown: true))
        #expect(IslandPanel.picksScreen(for: .recording, recording: "b", last: "a", isShown: true))
        #expect(IslandPanel.picksScreen(for: .problem(""), recording: "b", last: "a", isShown: true)) // it started without the screen
        #expect(!IslandPanel.picksScreen(for: .marked(1), recording: "b", last: "b", isShown: true))
        #expect(!IslandPanel.picksScreen(for: .recording, recording: "b", last: "b", isShown: false)) // hidden for a while
        #expect(!IslandPanel.picksScreen(for: .recording, recording: nil, last: "b", isShown: true)) // being saved
        #expect(IslandPanel.picksScreen(for: .problem(""), recording: nil, last: "b", isShown: false))
    }
}

struct ScreenRecorderTests {
    /// White, with the time a screen that stood still for a while may come with.
    private func white(at time: CMTime) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &pixels)
        let image = try #require(pixels)
        CVPixelBufferLockBaseAddress(image, [])
        for (plane, value) in [(0, 235), (1, 128)] as [(Int, Int32)] {
            memset(CVPixelBufferGetBaseAddressOfPlane(image, plane)!, value, CVPixelBufferGetBytesPerRowOfPlane(image, plane) * CVPixelBufferGetHeightOfPlane(image, plane))
        }
        CVPixelBufferUnlockBaseAddress(image, [])
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time, decodeTimeStamp: .invalid)
        var frame: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: try #require(format), sampleTiming: &timing, sampleBufferOut: &frame)
        return try #require(frame)
    }

    /// One movie: black first, the screen, black while it's paused, the screen again, and black to the end.
    @Test func aPauseIsBlackInTheSameMovie() async throws {
        let url = URL.temporaryDirectory.appending(path: "\(UUID()).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let recorder = ScreenRecorder()
        recorder.startsBlack = true
        try recorder.open(url, width: 320, height: 240)
        let now = { CMClockGetTime(CMClockGetHostTimeClock()) }
        let began = now()
        let first = try white(at: began)
        recorder.queue.sync { recorder.add(first) }
        try await Task.sleep(for: .milliseconds(600))
        let paused = now()
        recorder.queue.sync { recorder.goBlack() }
        let late = try white(at: now())
        recorder.queue.sync { recorder.add(late) } // one still on its way: not in the movie
        try await Task.sleep(for: .milliseconds(600))
        let resumed = now()
        let still = try white(at: paused + CMTime(value: 100, timescale: 1000)) // the screen last changed in the pause
        recorder.queue.sync { recorder.goOn() }
        recorder.queue.sync { recorder.add(still) }
        try await Task.sleep(for: .milliseconds(600))
        let pausedAgain = now()
        recorder.queue.sync { recorder.goBlack() }
        try await Task.sleep(for: .milliseconds(600))
        await recorder.stop()

        let movie = AVURLAsset(url: url)
        let start = CMTime(value: CMTimeValue(AudioConvertHostTimeToNanos(try #require(recorder.startHostTime))), timescale: 1_000_000_000)
        let length = try await movie.load(.duration)
        #expect(abs(length.seconds - (pausedAgain - start).seconds - 0.6) < 0.2)
        let frames = AVAssetImageGenerator(asset: movie)
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = .zero
        let half = CMTime(value: 300, timescale: 1000)
        let looks: [(CMTime, Bool)] = [(.zero, false), (began - start + half, true), (paused - start + half, false), (resumed - start + half, true), (pausedAgain - start + half, false)]
        for (time, isWhite) in looks {
            let image = try await frames.image(at: time).image
            let light = try #require(NSBitmapImageRep(cgImage: image).colorAt(x: 160, y: 120)?.usingColorSpace(.deviceRGB)).brightnessComponent
            #expect(isWhite ? light > 0.8 : light < 0.2, "\(light) at \(time.seconds)")
        }
    }
}

/// Records no screen: its start leaves a file, and lasts until the test ends it.
nonisolated private final class SlowScreen: ScreenRecorder, @unchecked Sendable {
    override class var hasPermission: Bool { true }
    private let counts = Mutex((starts: 0, stops: 0))
    private let (started, begin) = AsyncStream.makeStream(of: Void.self)
    private let (finished, finish) = AsyncThrowingStream.makeStream(of: Void.self)

    var starts: Int { counts.withLock { $0.starts } }
    var stops: Int { counts.withLock { $0.stops } }

    override func start(url: URL, showing app: MeetingApp?, on asked: Display.ID?) async throws -> Display.ID {
        counts.withLock { $0.starts += 1 }
        try Data([1]).write(to: url)
        begin.finish()
        for try await _ in finished {}
        return try #require(Display.pick(asked, call: nil, main: 1, among: DisplayTests.two))
    }

    private let switches = Mutex((asked: [Display.ID](), waiting: [CheckedContinuation<Void, Error>]()))
    /// The displays asked for, in order.
    var moves: [Display.ID] { switches.withLock { $0.asked } }

    /// Lasts until the test ends it.
    override func move(to display: Display.ID) async throws {
        try await withCheckedThrowingContinuation { done in
            switches.withLock { $0.asked.append(display); $0.waiting.append(done) }
        }
    }

    func hasMoves(_ count: Int) async { while moves.count < count { await Task.yield() } }
    func finishMove(throwing error: Error? = nil) {
        let done = switches.withLock { $0.waiting.removeFirst() }
        if let error { done.resume(throwing: error) } else { done.resume() }
    }

    override func stop() async { counts.withLock { $0.stops += 1 } }

    private let pausing = Mutex((pauses: 0, resumed: [Display.ID?](), waiting: [CheckedContinuation<Void, Error>]()))
    var pauses: Int { pausing.withLock { $0.pauses } }
    /// The displays asked for as it went on, in order.
    var resumed: [Display.ID?] { pausing.withLock { $0.resumed } }

    override func pause() async { pausing.withLock { $0.pauses += 1 } }

    /// Lasts until the test ends it.
    override func resume(showing app: MeetingApp?, on asked: Display.ID?) async throws -> Display.ID {
        try await withCheckedThrowingContinuation { done in
            pausing.withLock { $0.resumed.append(asked); $0.waiting.append(done) }
        }
        return try #require(Display.pick(asked, call: nil, main: 1, among: DisplayTests.two))
    }

    func hasResumed(_ count: Int) async { while resumed.count < count { await Task.yield() } }
    func finishResume(throwing error: Error? = nil) {
        let done = pausing.withLock { $0.waiting.removeFirst() }
        if let error { done.resume(throwing: error) } else { done.resume() }
    }

    func isStarting() async { for await _ in started {} }
    func finishStart(throwing error: Error? = nil) { finish.finish(throwing: error) }
}

/// One at a time: they look at what gets into the one scratch library, and lock it.
@MainActor @Suite(.serialized) struct RecordingStoreTests {
    let store = RecordingStore()

    @Test func testsGetAScratchLibrary() {
        #expect(isTesting)
        #expect(RecordingStore.root.path.contains("reprise-tests"))
        #expect(RecordingStore.local.path.contains("reprise-tests-app"))
        #expect(!RecordingStore.local.path.hasPrefix(RecordingStore.root.path + "/"))
    }

    @Test func recordingsInOneSecondGetTheirOwnFolders() throws {
        let date = Date(timeIntervalSince1970: 0)
        let first = try store.create(app: nil, at: date), second = try store.create(app: nil, at: date)
        defer { [first, second].forEach { try? FileManager.default.removeItem(at: $0.folder) } }
        #expect(first.id != second.id)
    }

    @Test(arguments: ["Weekly sync", "Zoom Meeting", nil] as [String?])
    func namesACallWithoutACalendarEvent(page: String?) throws {
        let app = MeetingApp(id: "us.zoom.xos", name: "Zoom", page: page)
        let recording = try store.create(app: app, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        let title = page == "Weekly sync" ? "Weekly sync" : String(localized: "\(app.name) call")
        #expect(recording.title == title)
    }

    @Test func chosenTitleMovesTheCallWithASanitizedUniqueID() throws {
        let files = FileManager.default
        let app = MeetingApp(id: "com.google.Chrome", name: "Google Meet")
        var recording = try store.create(app: app, at: .now)
        let base = "\(recording.id)(企画-定例-Zoom-お知らせ-)"
        let collisions = [base, "\(base) 2"].map { RecordingStore.local.appending(path: $0, directoryHint: .isDirectory) }
        defer { try? files.removeItem(at: recording.folder) }
        for folder in collisions { try files.createDirectory(at: folder, withIntermediateDirectories: false) }
        defer { for folder in collisions { try? files.removeItem(at: folder) } }

        recording.title = " 企画/定例:Zoom\nお知らせ\u{0001} " // a prefilled event title saved as-is
        store.save(recording)
        try Data([1]).write(to: recording.finalAudioURL)
        try "Hello".write(to: recording.transcriptURL, atomically: true, encoding: .utf8)
        let transcript = Transcript(segments: [.init(speaker: "you", start: 0, end: 1, text: "Hello")])
        try JSONEncoder().encode(transcript).write(to: recording.segmentsURL)
        try files.createDirectory(at: recording.copiesFolder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: recording.copiesFolder) }
        #expect(store.transcript(of: recording) == "Hello")
        #expect(store.phrases(of: recording) != nil)

        let moved = store.moveFolder(of: recording, named: recording.title)
        defer { try? files.removeItem(at: moved.folder) }
        #expect(moved.id == "\(base) 3")
        #expect(!files.fileExists(atPath: recording.folder.path))
        #expect(!files.fileExists(atPath: recording.copiesFolder.path))
        #expect(!store.recordings.contains { $0.id == recording.id })
        #expect(store.recordings.contains(moved))
        #expect(store.transcript(of: recording) == nil)
        #expect(store.phrases(of: recording) == nil)
        #expect(store.transcript(of: moved) == "Hello")
        #expect(store.phrases(of: moved) != nil)
        #expect(try Data(contentsOf: moved.finalAudioURL) == Data([1]))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let metadata = try decoder.decode(Recording.self, from: Data(contentsOf: moved.folder.appending(path: "recording.json")))
        #expect(metadata.id == moved.id)
        #expect(metadata.title == recording.title)
        store.reload()
        #expect(store.recordings.contains(metadata))
    }

    @Test(arguments: [false, true]) func genericTitleKeepsTheOriginalFolder(hasApp: Bool) throws {
        let app = hasApp ? MeetingApp(id: "com.google.Chrome", name: "Google Meet") : nil
        let recording = try store.create(app: app, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        store.save(recording)
        let title = app.map { String(localized: "\($0.name) call") } ?? String(localized: "Recording")
        #expect(recording.title == title)

        let named = store.moveFolder(of: recording, named: title)
        defer { try? FileManager.default.removeItem(at: named.folder) }
        #expect(named.id == recording.id)
        #expect(FileManager.default.fileExists(atPath: recording.folder.path))
        #expect(store.recordings.contains(named))
    }

    /// Reprise may have been in another language when the call got its title: that's still no name of its own.
    @Test(arguments: LocalizationTests.languages, [nil, "us.zoom.xos", "com.apple.mobilephone"])
    func genericTitleInAnyLanguageKeepsTheOriginalFolder(language: String, bundleID: String?) throws {
        let app = bundleID.flatMap(MeetingApp.matching)
        let recording = try store.create(app: app, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        store.save(recording)
        let title = RecordingStore.genericTitle(for: app, in: Locale(identifier: language))
        #expect(store.moveFolder(of: recording, named: title).id == recording.id)
    }

    /// Scripts read these: whatever language the Mac is in.
    @Test func fileNamesAreTheSameInEveryLanguage() throws {
        let date = try Date("2026-10-06T12:30:12Z", strategy: .iso8601)
        for (app, name) in [(nil, "Recording"), (.phone, "Phone"), (.faceTime, "FaceTime")] as [(MeetingApp?, String)] {
            let recording = try store.create(app: app, at: date)
            defer { try? FileManager.default.removeItem(at: recording.folder) }
            #expect(recording.folder.lastPathComponent.wholeMatch(of: /2026-10-0\d \d\d\.\d\d\.12 (.+)/)?.1 ?? "" == name)
            #expect(recording.finalAudioURL.lastPathComponent == "audio.m4a" && recording.videoURL.lastPathComponent == "screen.mov")
            #expect(recording.tracks.map(\.final.lastPathComponent) == ["you.m4a", "them.m4a"])
            #expect(recording.losslessTracks.map(\.lastPathComponent) == ["you.wav", "them.wav"])
            #expect(recording.transcriptURL.lastPathComponent == "transcript.txt" && recording.segmentsURL.lastPathComponent == "transcript.json")
            store.save(recording)
            #expect(FileManager.default.fileExists(atPath: recording.folder.appending(path: "recording.json").path))
        }
        #expect(PartSaver.fileName(1, 0...180) == "part-001 (0-3 min).m4a")
    }

    @Test func failedMoveKeepsTheFilesAndSavesTheTitle() throws {
        let recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        store.save(recording)
        try Data([1]).write(to: recording.finalAudioURL)
        let title = String(repeating: "a", count: 1024)

        let named = store.moveFolder(of: recording, named: title)
        #expect(named.id == recording.id)
        #expect(try Data(contentsOf: recording.finalAudioURL) == Data([1]))
        store.reload()
        #expect(store.recordings.first { $0.id == recording.id }?.title == title)
    }

    private var discardedFolder: URL { RecordingStore.local.appending(path: "discarded", directoryHint: .isDirectory) }

    /// A saved call with `sound` for its audio file.
    private func call(titled title: String = "Call", at date: Date = .now, sound: Data = Data([1])) throws -> Recording {
        var recording = try store.create(app: nil, at: date)
        recording.title = title
        try sound.write(to: recording.finalAudioURL)
        store.save(recording)
        return recording
    }

    @Test func discardingMovesTheRecordingAndRemovesItsCopies() throws {
        let files = FileManager.default
        try? files.removeItem(at: discardedFolder)
        store.reload()
        let recording = try call()
        defer {
            for folder in [recording.folder, recording.copiesFolder, discardedFolder] { try? files.removeItem(at: folder) }
        }
        try files.createDirectory(at: recording.copiesFolder, withIntermediateDirectories: true)
        try Data([1]).write(to: recording.copiesFolder.appending(path: "audio.m4a"))
        #expect(store.recordings.contains { $0.id == recording.id })

        store.discard(recording)
        store.discard(recording)
        #expect(!files.fileExists(atPath: recording.folder.path))
        #expect(!files.fileExists(atPath: recording.copiesFolder.path))
        #expect(!store.recordings.contains { $0.id == recording.id })
        #expect(store.discarded.count == 1)
        #expect(store.discarded.first?.folder.path == discardedFolder.appending(path: recording.folder.lastPathComponent).path)
        #expect(try Data(contentsOf: #require(store.discarded.first).audioURL) == Data([1]))
    }

    /// By when they were discarded, not when they were recorded: here the newest call goes first.
    @Test func onlyTheLastFiveDiscardedStay() throws {
        let files = FileManager.default
        try? files.removeItem(at: discardedFolder)
        store.reload()
        defer { try? files.removeItem(at: discardedFolder) }
        let calls = try (0..<7).map { try call(titled: "Call \($0)", at: Date(timeIntervalSince1970: 1_000_000 - Double($0) * 60)) }
        defer { for call in calls { try? files.removeItem(at: call.folder) } }
        for call in calls { store.discard(call) }

        let kept = ["Call 6", "Call 5", "Call 4", "Call 3", "Call 2"]
        #expect(store.discarded.map(\.title) == kept)
        #expect(try Set(files.contentsOfDirectory(atPath: discardedFolder.path)) == Set(calls.dropFirst(2).map(\.folder.lastPathComponent)))

        store.deleteUnanswered()
        store.reload()
        #expect(store.discarded.map(\.title) == kept)
        let relaunched = RecordingStore()
        #expect(relaunched.discarded.map(\.title) == kept)
        #expect(!relaunched.recordings.contains { recording in calls.contains { $0.id == recording.id } })
    }

    /// The menu bar's Recent: saved and discarded calls together, by when they were recorded.
    @Test func recentMixesSavedAndDiscardedCalls() async throws {
        let files = FileManager.default
        try? files.removeItem(at: discardedFolder)
        store.reload()
        // Later than any call another test left.
        let calls = try (0..<7).map { try call(titled: "Call \($0)", at: .now + 3600 - Double($0) * 60) }
        defer { for folder in calls.map(\.folder) + [discardedFolder] { try? files.removeItem(at: folder) } }
        for number in [3, 1, 6] { store.discard(calls[number]) } // not in the order they were recorded

        #expect(store.recent(5).map(\.title) == (0..<5).map { "Call \($0)" })
        #expect(store.recent(5).map(\.isDiscarded) == [false, true, false, true, false])
        #expect(store.recent(5).filter(\.isUnsaved).map(\.title) == ["Call 0", "Call 2", "Call 4"]) // not in the library yet

        let restored = try await store.moveToLibrary(#require(store.discarded.first { $0.title == "Call 1" }))
        defer { try? files.removeItem(at: restored.folder) }
        #expect(store.recent(5).map(\.title) == (0..<5).map { "Call \($0)" })
        #expect(!store.recent(5)[1].isDiscarded && !store.recent(5)[1].isUnsaved)

        try store.deleteDiscarded(#require(store.discarded.first { $0.title == "Call 3" }))
        #expect(store.recent(5).map(\.title) == [0, 1, 2, 4, 5].map { "Call \($0)" })
    }

    @Test func restoringPutsTheCallInTheLibrary() async throws {
        let files = FileManager.default
        try? files.removeItem(at: discardedFolder)
        store.reload()
        let recording = try call(titled: "Standup", sound: Data([1, 2, 3]))
        defer { try? files.removeItem(at: discardedFolder) }
        let saved = try #require(store.recordings.first { $0.id == recording.id })
        store.discard(recording)

        let restored = try await store.moveToLibrary(#require(store.discarded.first))
        defer { try? files.removeItem(at: restored.folder) }
        #expect(restored.id == recording.folder.lastPathComponent && restored.discardedAt == nil)
        #expect(restored.folder.deletingLastPathComponent().path == RecordingStore.root.path)
        #expect(store.discarded.isEmpty)
        #expect(store.recordings.first { $0.id == restored.id }?.title == saved.title)
        #expect(store.recordings.first { $0.id == restored.id }?.discardedAt == nil)
        #expect(try Data(contentsOf: restored.audioURL) == Data([1, 2, 3]))
        #expect(try files.contentsOfDirectory(atPath: discardedFolder.path).isEmpty)
    }

    /// Two calls of one ID, discarded and then restored: both ways, each keeps its own sound.
    @Test func callsOfTheSameIDAreAllKept() async throws {
        let files = FileManager.default
        try? files.removeItem(at: discardedFolder)
        store.reload()
        let first = try call(sound: Data([1]))
        defer { try? files.removeItem(at: discardedFolder); try? files.removeItem(at: first.folder) }
        store.discard(first)
        func again(_ sound: UInt8) throws {
            var same = first
            same.title = "Call \(sound)"
            try files.createDirectory(at: same.folder, withIntermediateDirectories: false)
            try Data([sound]).write(to: same.finalAudioURL)
            store.save(same)
        }
        try again(2)
        store.discard(first)
        #expect(try store.discarded.map { try Data(contentsOf: $0.audioURL) } == [Data([2]), Data([1])])

        try again(3)
        var restored: [Recording] = []
        for call in store.discarded { restored.append(try await store.moveToLibrary(call)) }
        defer { for recording in restored { try? files.removeItem(at: recording.folder) } }
        #expect(Set(restored.map(\.id) + [first.id]).count == 3)
        #expect(try Data(contentsOf: first.audioURL) == Data([3]))
        #expect(try restored.map { try Data(contentsOf: $0.audioURL) } == [Data([2]), Data([1])])
        #expect(restored.allSatisfy { call in store.recordings.contains { $0.id == call.id } })
    }

    @Test func aCallThatCannotBeDiscardedStaysOutOfTheLibrary() throws {
        let files = FileManager.default
        try? files.removeItem(at: discardedFolder)
        try files.createDirectory(at: discardedFolder, withIntermediateDirectories: true)
        store.reload()
        let recording = try call()
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: discardedFolder.path)
        defer {
            try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: discardedFolder.path)
            for folder in [recording.folder, discardedFolder] { try? files.removeItem(at: folder) }
        }

        store.discard(recording)
        #expect(try Data(contentsOf: recording.audioURL) == Data([1]))
        #expect(store.discarded.isEmpty)
        store.reload()
        let kept = try #require(store.recordings.first { $0.id == recording.id })
        #expect(kept.isUnsaved && kept.discardedAt != nil) // so the next launch discards it, not saves
    }

    private func inLibrary() throws -> Set<String> { try Set(FileManager.default.subpathsOfDirectory(atPath: RecordingStore.root.path)) }

    /// Recorded, finished with its silence cut, asked about and not saved: the library's folder, which
    /// may be synced, never has any of it.
    @Test func nothingGetsIntoTheLibraryUntilSaved() async throws {
        let files = FileManager.default
        try files.createDirectory(at: RecordingStore.root, withIntermediateDirectories: true)
        try? files.removeItem(at: discardedFolder)
        store.reload()
        let before = try inLibrary()
        files.createFile(atPath: RecordingStore.root.appending(path: "watched").path, contents: nil)
        defer { try? files.removeItem(at: RecordingStore.root.appending(path: "watched")); try? files.removeItem(at: discardedFolder) }
        let changed = try files.attributesOfItem(atPath: RecordingStore.root.path)[.modificationDate] as? Date

        var recording = try store.create(app: nil, at: .now)
        defer { try? files.removeItem(at: recording.folder) }
        try quietEnds(into: recording.partialAudioURL)
        store.save(recording)
        #expect(store.recordings.contains { $0.id == recording.id }) // in the list all the while
        recording = await store.finalize(recording)
        #expect(abs(recording.duration - 9) < 0.12)
        recording = store.moveFolder(of: recording, named: "Standup")
        store.discard(recording)

        #expect(store.discarded.map(\.title) == ["Standup"])
        #expect(try inLibrary() == before.union(["watched"]))
        #expect(try files.attributesOfItem(atPath: RecordingStore.root.path)[.modificationDate] as? Date == changed)
    }

    /// Both ways it gets there: renamed on one disk, copied to another.
    @Test(arguments: [false, true]) func movingKeepsEverythingAndNeverOverwrites(copied: Bool) throws {
        let files = FileManager.default
        let scratch = files.temporaryDirectory.appending(path: "reprise-move-\(UUID())", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: scratch) }
        let library = scratch.appending(path: "Library", directoryHint: .isDirectory)
        for taken in ["Call", "Call 2"] {
            let folder = library.appending(path: taken, directoryHint: .isDirectory)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(taken.utf8).write(to: folder.appending(path: "audio.m4a"))
        }
        let call = scratch.appending(path: "Call", directoryHint: .isDirectory)
        try files.createDirectory(at: call, withIntermediateDirectories: true)
        let contents = ["recording.json": Data("{}".utf8), "audio.m4a": Data([1, 2]), "screen.mov": Data(count: 100_000)]
        for (name, data) in contents { try data.write(to: call.appending(path: name)) }

        #expect(try RecordingStore.move(call, into: library, comparing: copied) == "Call 3")
        for (name, data) in contents { #expect(try Data(contentsOf: library.appending(path: "Call 3/\(name)")) == data) }
        for taken in ["Call", "Call 2"] { #expect(try Data(contentsOf: library.appending(path: "\(taken)/audio.m4a")) == Data(taken.utf8)) }
        #expect(try Set(files.contentsOfDirectory(atPath: library.path)) == ["Call", "Call 2", "Call 3"]) // and no copy half made
        #expect(try files.contentsOfDirectory(atPath: scratch.path) == ["Library"])
    }

    @Test func savingMovesTheCallToTheLibrary() async throws {
        let recording = try call(titled: "Standup", sound: Data([1, 2, 3]))
        try "Hello".write(to: recording.transcriptURL, atomically: true, encoding: .utf8)
        let saved = try await store.moveToLibrary(recording)
        defer { try? FileManager.default.removeItem(at: saved.folder) }
        #expect(saved.id == recording.folder.lastPathComponent && !saved.isUnsaved)
        #expect(!FileManager.default.fileExists(atPath: recording.folder.path))
        #expect(store.current(recording.id)?.id == saved.id) // for a view that still holds the call as it was
        #expect(store.recordings.filter { $0.title == "Standup" }.count == 1)
        await store.reload().value
        let read = try #require(store.recordings.first { $0.id == saved.id })
        #expect(read.title == "Standup" && store.transcript(of: read) == "Hello")
        #expect(try Data(contentsOf: read.audioURL) == Data([1, 2, 3]))
    }

    /// Renamed and reloaded while its files are on their way.
    @Test func changesDuringTheMoveStay() async throws {
        let recording = try call(titled: "Call")
        async let moving = store.moveToLibrary(recording)
        while store.recordings.first(where: { $0.id == recording.id })?.title == "Call" { // once the move has begun
            await Task.yield()
            var renamed = recording
            renamed.title = "Interview"
            store.save(renamed)
            store.reload()
        }
        let saved = try await moving
        defer { try? FileManager.default.removeItem(at: saved.folder) }
        await store.reload().value
        #expect(store.recordings.first { $0.id == saved.id }?.title == "Interview")
        #expect(!store.recordings.contains { $0.id == recording.id })
    }

    /// The library can't be written to: the call stays, whole and in the list, and gets there later.
    @Test func aCallTheLibraryDoesNotTakeWaits() async throws {
        let files = FileManager.default, model = AppModel.shared
        try files.createDirectory(at: RecordingStore.root, withIntermediateDirectories: true)
        let recording = try call(titled: "Waiting")
        defer { try? files.removeItem(at: recording.folder) }
        let before = try inLibrary()
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: RecordingStore.root.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: RecordingStore.root.path) }
        model.store.reload()
        model.selection = recording.id
        model.saveWaiting()
        await model.savingWaiting?.value
        #expect(try inLibrary() == before)
        #expect(try Data(contentsOf: recording.audioURL) == Data([1]))
        #expect(model.store.recordings.first { $0.id == recording.id }?.isUnsaved == true && !model.isLive(recording))
        if case .problem = model.island {} else { Issue.record("The failure isn't shown") }

        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: RecordingStore.root.path)
        model.saveWaiting()
        await model.savingWaiting?.value
        let saved = try #require(model.store.recordings.first { $0.title == "Waiting" })
        defer { try? files.removeItem(at: saved.folder) }
        #expect(!saved.isUnsaved && model.selection == saved.id)
        #expect(try Data(contentsOf: saved.audioURL) == Data([1]))
        #expect(!files.fileExists(atPath: recording.folder.path))
    }

    /// Trimmed while it waited for the library, moved there, and then the trim undone: at once, with the
    /// move still going on, or later.
    @Test(arguments: [false, true]) func undoingATrimFindsTheCallInTheLibrary(later: Bool) async throws {
        let files = FileManager.default, model = AppModel.shared, undo = UndoManager()
        var recording = try store.create(app: nil, at: .now)
        try twoSeconds(into: recording.finalAudioURL)
        (recording.title, recording.duration) = ("Trimmed \(later)", 2)
        store.save(recording)
        model.store.reload()
        await model.trim(recording, to: 0.5...1.5, undo: undo)
        model.saveAgain(recording)
        if later { await model.savingWaiting?.value } else { while !model.store.isMoving { await Task.yield() } }
        undo.undo()
        await model.savingWaiting?.value
        for _ in 0..<100 where model.store.current(recording.id)?.duration != 2 { try await Task.sleep(for: .milliseconds(10)) }
        let saved = try #require(model.store.current(recording.id))
        defer { try? files.removeItem(at: saved.folder) }
        #expect(!saved.isUnsaved && saved.duration == 2)
        #expect(abs(try await AVURLAsset(url: saved.finalAudioURL).load(.duration).seconds - 2) < 0.05)
    }

    /// What a crash leaves: a call being recorded, one asked about, one not saved, an early capture nobody
    /// answered, and a call being recorded in the library, as Reprise did once.
    @Test func launchSavesWhatACrashLeft() async throws {
        let files = FileManager.default, model = AppModel.shared
        try? files.removeItem(at: discardedFolder)
        let recorded = try store.create(app: nil, at: .now), old = try store.create(app: nil, at: .now, inLibrary: true)
        for call in [recorded, old] {
            try twoSeconds(into: call.partialAudioURL)
            store.save(call)
        }
        let asked = try call(titled: "Asked")
        var unwanted = try call(titled: "Unwanted")
        unwanted.discardedAt = 1
        store.save(unwanted)
        let early = try store.create(app: nil, at: .now)
        try Data([1]).write(to: early.partialAudioURL)
        let halfMoved = RecordingStore.root.appending(path: ".reprise-move-\(UUID())", directoryHint: .isDirectory)
        try files.createDirectory(at: halfMoved, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: discardedFolder) }

        await model.store.reload().value
        model.recover()
        await model.savingWaiting?.value
        let library = model.store.recordings
        let ids = [recorded, asked].map(\.folder.lastPathComponent)
        defer { for call in library { try? files.removeItem(at: call.folder) } }
        #expect(!library.contains(where: \.isUnsaved) && !library.contains { $0.title == "Unwanted" })
        #expect(ids.allSatisfy { id in library.contains { $0.id.hasPrefix(id) } })
        for call in [try #require(store.current(old.id)), try #require(model.store.current(recorded.id))] {
            #expect(!files.fileExists(atPath: call.partialAudioURL.path))
            #expect(abs(try await AVURLAsset(url: call.finalAudioURL).load(.duration).seconds - 2) < 0.1)
        }
        #expect(model.store.discarded.map(\.title) == ["Unwanted"])
        #expect(!files.fileExists(atPath: early.folder.path) && !files.fileExists(atPath: halfMoved.path))
    }

    /// The version before kept the discarded calls in the library.
    @Test func oldDiscardedCallsMoveOutOfTheLibrary() async throws {
        let files = FileManager.default
        try? files.removeItem(at: discardedFolder)
        defer { try? files.removeItem(at: discardedFolder) }
        let old = RecordingStore.root.appending(path: ".discarded", directoryHint: .isDirectory)
        try files.createDirectory(at: old, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: old) }
        for number in 1...6 {
            var recording = try call(titled: "Call \(number)", sound: Data([UInt8(number)]))
            recording.discardedAt = Double(number)
            store.save(recording)
            try files.moveItem(at: recording.folder, to: old.appending(path: "Call \(number)", directoryHint: .isDirectory))
        }
        try Data().write(to: old.appending(path: ".DS_Store"))
        store.reload()
        await store.moveOldDiscarded()
        #expect(store.discarded.map(\.title) == (1...6).reversed().map { "Call \($0)" }) // none lost, even over the limit
        #expect(try store.discarded.map { try Data(contentsOf: $0.audioURL) } == (1...6).reversed().map { Data([$0]) })
        #expect(!files.fileExists(atPath: old.path))
    }

    /// The movie plays the call from its first second: the sound from before the screen recording
    /// began too, over the first frame, then the picture where it was recorded.
    /// Also when the screen was added in the middle of the call.
    @Test(arguments: [(0.5, 1), (25.4, 15)]) func movieGetsTheCallsSound(movieStart: Double, seconds: Int) async throws {
        let recording = try await screenRecording(movieStart: movieStart, seconds: seconds)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        #expect(await store.finalize(recording).hasVideo)
        #expect(!FileManager.default.fileExists(atPath: recording.partialAudioURL.path))
        await store.finalize(recording) // again, as after a crash mid-save: nothing moves
        let movie = AVURLAsset(url: recording.videoURL)
        let sound = try await movie.loadTracks(withMediaType: .audio)
        #expect(sound.count == 1)
        let heard = try await #require(sound.first).load(.timeRange)
        #expect(heard.start == .zero && abs(heard.duration.seconds - movieStart - Double(seconds)) < 0.03) // from before the picture, then the picture's
        let frames = AVAssetImageGenerator(asset: movie)
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = .zero
        #expect(try await frames.image(at: .zero).actualTime == .zero) // the first frame, not black
        // The second frame and one near the end, as far into the sound as they were recorded.
        for frame in [1, 30 * seconds - 5] {
            let recorded = movieStart + Double(frame) / 30
            let shown = try await frames.image(at: CMTime(seconds: recorded + 0.015, preferredTimescale: 48_000)).actualTime.seconds
            #expect(abs(shown - recorded) < 0.002)
        }
    }

    /// A crash before the movie's start was known: the call's sound plays, not a silent movie.
    @Test func withoutTheMoviesStartTheAudioPlays() async throws {
        let recording = try await screenRecording(movieStart: nil)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        #expect(await store.finalize(recording).hasVideo == false)
        #expect(FileManager.default.fileExists(atPath: recording.videoURL.path)) // still in the folder
    }

    /// The screen added mid-call: once, however often it's asked for, and only to this recording.
    @Test func screenIsAddedOnce() async throws {
        let (model, screen, recording) = try recordingWithAScreenToAdd()
        defer { restore(model) }
        let setting = model.recordScreen
        #expect(model.canAddScreen)
        model.addScreen()
        #expect(!model.canAddScreen)
        model.addScreen()
        await screen.isStarting()
        #expect(model.session?.recording.hasVideo == false && model.session?.screen == nil)
        screen.finishStart()
        while model.session?.addingScreen != nil { await Task.yield() }
        #expect(model.session?.screen === screen && !model.canAddScreen)
        #expect(model.store.current(recording.id)?.hasVideo == true)
        model.addScreen()
        #expect(screen.starts == 1 && screen.stops == 0 && model.recordScreen == setting)

        await model.stopRecording()
        #expect(screen.stops == 1)
        let saved = try #require(model.store.current(recording.id))
        try FileManager.default.removeItem(at: saved.folder)
    }

    /// Switched off and on again, the same recorder goes on in the same movie. The sound isn't touched.
    @Test func screenGoesOffAndOnInOneMovie() async throws {
        let (model, screen, recording) = try await recordingOnTheFirstDisplay()
        defer { restore(model) }
        pill.display = 2
        #expect(screen.startsBlack)
        for round in 1...2 {
            model.toggleScreen()
            #expect(model.session?.display == nil && !model.canAddScreen)
            model.toggleScreen() // still pausing: a double-click does nothing more
            while model.session?.addingScreen != nil { await Task.yield() }
            #expect(screen.pauses == round && model.canAddScreen && model.recordedDisplay == nil)
            model.switchScreen(to: 1) // nothing to switch
            #expect(model.session?.nextDisplay == nil && screen.moves.isEmpty)

            model.toggleScreen()
            await screen.hasResumed(round)
            screen.finishResume()
            while model.session?.addingScreen != nil { await Task.yield() }
            #expect(model.session?.display == 2 && model.session?.screen === screen)
        }
        #expect(screen.starts == 1 && screen.stops == 0 && screen.resumed == [2, 2])
        #expect(FileManager.default.fileExists(atPath: recording.videoURL.path))

        model.removeScreen()
        await model.stopRecording() // while it's off
        #expect(screen.stops == 1)
        let saved = try #require(model.store.current(recording.id))
        #expect(FileManager.default.fileExists(atPath: saved.videoURL.path))
        try FileManager.default.removeItem(at: saved.folder)
    }

    /// The screen can't go on: the movie so far is kept, the sound goes on, and it can be tried again.
    @Test func failedResumeKeepsTheMovie() async throws {
        let (model, screen, recording) = try await recordingOnTheFirstDisplay()
        defer { restore(model) }
        model.removeScreen()
        while model.session?.addingScreen != nil { await Task.yield() }
        model.addScreen()
        await screen.hasResumed(1)
        screen.finishResume(throwing: CocoaError(.featureUnsupported))
        while !model.canAddScreen { await Task.yield() }
        if case .problem = model.island {} else { Issue.record("The failure isn't shown") }
        #expect(model.session?.screen === screen && model.session?.recording.hasVideo == true && screen.stops == 0)
        #expect(FileManager.default.fileExists(atPath: recording.videoURL.path))

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// The recording ends while the screen goes on again: it's stopped after that, not before, or the
    /// capture would never end. The movie stays.
    @Test func recordingEndsWhileTheScreenGoesOn() async throws {
        let (model, screen, recording) = try await recordingOnTheFirstDisplay()
        defer { restore(model) }
        model.removeScreen()
        while model.session?.addingScreen != nil { await Task.yield() }
        model.addScreen()
        await screen.hasResumed(1)
        let stopping = Task { await model.stopRecording() }
        while model.session != nil { await Task.yield() }
        try await Task.sleep(for: .milliseconds(100))
        #expect(screen.stops == 0)
        screen.finishResume()
        await stopping.value
        #expect(screen.stops == 1)
        let saved = try #require(model.store.current(recording.id))
        #expect(FileManager.default.fileExists(atPath: saved.videoURL.path))
        try FileManager.default.removeItem(at: saved.folder)
    }

    /// Switched on for the next recording, in the menu bar or the prompt, the screen isn't for the ones after it.
    @Test func theScreenIsForOnePrompt() {
        let model = AppModel.shared
        let app = MeetingApp(id: "us.zoom.xos", name: "Zoom")
        defer { model.debugShow(.hidden) }
        let byDefault = model.recordScreenByDefault
        #expect(model.recordScreen == byDefault)
        model.debugShow(.prompt(app))
        model.recordScreen = !byDefault
        model.debugShow(.hidden)
        #expect(model.recordScreen == byDefault)
    }

    /// The recording ends, and another begins, while the screen is starting: it's stopped, its movie goes
    /// before the call is saved, and the new recording has nothing of it.
    @Test func screenStartingAsTheRecordingEndsIsDropped() async throws {
        let (model, screen, recording) = try recordingWithAScreenToAdd()
        defer { restore(model) }
        model.addScreen()
        await screen.isStarting()
        let stopping = Task { await model.stopRecording() }
        while model.session != nil { await Task.yield() }
        let next = try store.create(app: nil, at: .now)
        try twoSeconds(into: next.partialAudioURL)
        model.debugRecord(next)
        try await Task.sleep(for: .milliseconds(300))
        #expect(FileManager.default.fileExists(atPath: recording.partialAudioURL.path)) // not finished under the start's feet
        screen.finishStart()
        await stopping.value
        #expect(screen.starts == 1 && screen.stops == 1)
        let saved = try #require(model.store.current(recording.id))
        defer { try? FileManager.default.removeItem(at: saved.folder) }
        #expect(!saved.isUnsaved && !saved.hasVideo && FileManager.default.fileExists(atPath: saved.finalAudioURL.path))
        #expect(!FileManager.default.fileExists(atPath: saved.videoURL.path))
        #expect(model.session?.recording == next && model.session?.screen == nil && model.canAddScreen)

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(next.id)).folder)
    }

    /// The screen can't be recorded: the call goes on without it, and it can be tried again.
    @Test func failedScreenLeavesTheRecording() async throws {
        let (model, screen, recording) = try recordingWithAScreenToAdd()
        defer { restore(model) }
        model.addScreen()
        await screen.isStarting()
        #expect(FileManager.default.fileExists(atPath: recording.videoURL.path))
        screen.finishStart(throwing: CocoaError(.featureUnsupported))
        while !model.canAddScreen { await Task.yield() }
        #expect(model.session?.recording.id == recording.id && model.session?.recording.hasVideo == false)
        #expect(!FileManager.default.fileExists(atPath: recording.videoURL.path))
        #expect(FileManager.default.fileExists(atPath: recording.partialAudioURL.path))
        if case .problem = model.island {} else { Issue.record("The failure isn't shown") }

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// The display picked mid-call is recorded, for this recording only, and switched in the same movie:
    /// the last one picked wins, however fast.
    @Test func switchesTheDisplay() async throws {
        let (model, screen, recording) = try recordingWithAScreenToAdd()
        defer { restore(model) }
        model.displays.all.append(DisplayTests.display(3, "Beamer", x: 1920))
        #expect(model.screenOptions.count == 3 && !model.screenOptions.contains(where: \.isOn))
        model.screenOptions[1].choose()
        screen.finishStart()
        while model.canAddScreen || model.session?.addingScreen != nil { await Task.yield() }
        #expect(model.session?.display == 2 && model.recordedDisplay == "LG")
        #expect(model.screenOptions.map(\.isOn) == [false, true, false])

        model.switchScreen(to: 1)
        await screen.hasMoves(1)
        model.switchScreen(to: 2)
        model.switchScreen(to: 3)
        #expect(screen.moves == [1] && model.session?.display == 2)
        screen.finishMove()
        await screen.hasMoves(2)
        #expect(model.session?.display == 1)
        screen.finishMove()
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(screen.moves == [1, 3] && model.session?.display == 3 && model.session?.screen === screen)
        #expect(screen.starts == 1 && screen.stops == 0)

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// The display can't be switched to: the one before goes on, and it can be tried again.
    @Test func failedSwitchKeepsTheDisplay() async throws {
        let (model, screen, recording) = try await recordingOnTheFirstDisplay()
        defer { restore(model) }
        model.switchScreen(to: 2)
        await screen.hasMoves(1)
        screen.finishMove(throwing: CocoaError(.featureUnsupported))
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(model.session?.display == 1 && model.session?.screen === screen && screen.stops == 0)
        if case .problem = model.island {} else { Issue.record("The failure isn't shown") }
        model.switchScreen(to: 2)
        await screen.hasMoves(2)
        screen.finishMove()
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(model.session?.display == 2)

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// The recording ends, and another begins, while the display switches: the save doesn't wait for
    /// the switch, and the new recording has nothing of it, whether it works out or not.
    @Test(arguments: [false, true]) func recordingEndsWhileTheDisplaySwitches(fails: Bool) async throws {
        let (model, screen, recording) = try await recordingOnTheFirstDisplay()
        defer { restore(model) }
        drop(on: 2, model)
        await screen.hasMoves(1)
        await model.stopRecording()
        #expect(screen.stops == 1)
        let saved = try #require(model.store.current(recording.id))
        defer { try? FileManager.default.removeItem(at: saved.folder) }
        #expect(!saved.isUnsaved && FileManager.default.fileExists(atPath: saved.finalAudioURL.path))

        let next = try store.create(app: nil, at: .now)
        try twoSeconds(into: next.partialAudioURL)
        model.debugRecord(next)
        screen.finishMove(throwing: fails ? CocoaError(.featureUnsupported) : nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(screen.moves == [2] && model.session?.recording == next && model.session?.display == nil && model.canAddScreen)
        #expect(model.island == .recording)

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(next.id)).folder)
    }

    /// The screen added from the pill is the one it's on, and goes where the pill is dropped: the last
    /// place, however fast.
    @Test func theScreenFollowsThePill() async throws {
        let (model, screen, recording) = try recordingWithAScreenToAdd()
        defer { restore(model) }
        model.displays.all.append(DisplayTests.display(3, "Beamer", x: 1920))
        drop(on: 2, model) // no screen recording yet: only the pill moves
        #expect(!model.screenFollowsPill && screen.starts == 0)
        model.addScreen()
        #expect(model.screenFollowsPill)
        screen.finishStart()
        while model.session?.addingScreen != nil { await Task.yield() }
        #expect(model.session?.display == 2 && screen.moves.isEmpty)

        drop(on: 1, model)
        await screen.hasMoves(1)
        drop(on: 3, model)
        drop(on: 2, model)
        drop(on: 3, model)
        screen.finishMove()
        await screen.hasMoves(2)
        #expect(model.island == .recording) // said once, about the last one
        screen.finishMove()
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(screen.moves == [1, 3] && model.session?.display == 3 && pill.moves.isEmpty)
        #expect(model.island == .switched("Beamer"))

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// Dropped on another display while the screen recording starts: it goes there once it has started.
    @Test func thePillDroppedAsTheScreenStartsIsFollowed() async throws {
        let (model, screen, recording) = try recordingWithAScreenToAdd()
        defer { restore(model) }
        model.addScreen()
        await screen.isStarting()
        drop(on: 2, model)
        #expect(screen.moves.isEmpty)
        screen.finishStart()
        await screen.hasMoves(1)
        #expect(screen.moves == [2] && model.session?.display == 1)
        screen.finishMove()
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(model.session?.display == 2 && pill.moves.isEmpty)

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// The pill can't take the recording along: it stays where the user put it.
    @Test func failedSwitchLeavesThePill() async throws {
        let (model, screen, recording) = try await recordingOnTheFirstDisplay()
        defer { restore(model) }
        drop(on: 2, model)
        await screen.hasMoves(1)
        screen.finishMove(throwing: CocoaError(.featureUnsupported))
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(model.session?.display == 1 && pill.display == 2 && pill.moves.isEmpty)
        if case .problem = model.island {} else { Issue.record("The failure isn't shown") }
        // Chosen in the menu bar, the display already recorded gets the pill back.
        try #require(model.screenOptions.first).choose()
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(screen.moves == [2] && pill.moves == [1])

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// The display chosen in the menu bar gets the pill too, once it's recorded. A drop meanwhile wins.
    @Test func theMenuTakesThePillAlong() async throws {
        let (model, screen, recording) = try await recordingOnTheFirstDisplay()
        defer { restore(model) }
        model.screenOptions[1].choose()
        await screen.hasMoves(1)
        #expect(pill.moves.isEmpty)
        screen.finishMove()
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(model.session?.display == 2 && pill.moves == [2])

        model.displays.all.append(DisplayTests.display(3, "Beamer", x: 1920))
        model.screenOptions[0].choose()
        await screen.hasMoves(2)
        drop(on: 3, model)
        screen.finishMove()
        await screen.hasMoves(3)
        screen.finishMove()
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(model.session?.display == 3 && pill.display == 3 && pill.moves == [2])

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// A hidden pill decides nothing: the display with the call, or the one chosen in the menu bar. It
    /// comes back on that one.
    @Test func aHiddenPillDecidesNothing() async throws {
        let (model, screen, recording) = try recordingWithAScreenToAdd()
        defer { restore(model) }
        pill.display = 2
        model.hidePill()
        model.addScreen()
        screen.finishStart()
        while model.session?.addingScreen != nil { await Task.yield() }
        #expect(model.session?.display == 1 && !model.screenFollowsPill) // the test's screen has the call on the main one
        model.pillDropped(on: 2)
        #expect(model.session?.nextDisplay == nil && screen.moves.isEmpty)
        model.screenOptions[1].choose()
        await screen.hasMoves(1)
        screen.finishMove()
        while model.session?.nextDisplay != nil { await Task.yield() }
        model.showPill()
        #expect(model.session?.display == 2 && pill.display == 2 && model.screenFollowsPill)

        // Hidden and shown again while it switches: the pill shows where it's going.
        drop(on: 1, model)
        await screen.hasMoves(2)
        model.hidePill()
        model.showPill()
        screen.finishMove()
        while model.session?.nextDisplay != nil { await Task.yield() }
        #expect(model.session?.display == 1 && pill.display == 1)

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// The display recorded is disconnected: the sound goes on, and the screen can be added again.
    @Test func stoppedCaptureHasNoDisplay() async throws {
        let (model, screen, recording) = try await recordingOnTheFirstDisplay()
        defer { restore(model) }
        screen.onStop(CocoaError(.featureUnsupported))
        while model.session?.display != nil { await Task.yield() }
        #expect(model.session?.recording.id == recording.id && model.session?.screen === screen && model.canAddScreen)
        #expect(!model.screenOptions.contains(where: \.isOn) && model.recordedDisplay == nil)
        model.switchScreen(to: 2)
        #expect(model.session?.nextDisplay == nil && screen.moves.isEmpty)
        model.screenOptions[1].choose()
        await screen.hasResumed(1)
        screen.finishResume()
        while model.session?.addingScreen != nil { await Task.yield() }
        #expect(model.session?.display == 2 && screen.resumed == [2] && screen.starts == 1)

        await model.stopRecording()
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// With a single display there's nothing to choose.
    @Test func aSingleDisplayGivesNoChoice() async throws {
        let (model, _, recording) = try recordingWithAScreenToAdd()
        defer { restore(model) }
        model.displays.all.removeLast()
        #expect(model.screenOptions.isEmpty && !model.screenFollowsPill && model.canAddScreen)
        await model.stopRecording()
        #expect(model.screenOptions.isEmpty)
        try FileManager.default.removeItem(at: #require(model.store.current(recording.id)).folder)
    }

    /// Stands in for the pill: where it is, and where the model took it.
    private final class Pill {
        var display: Display.ID = 1
        var moves: [Display.ID] = []

        func move(to display: Display.ID) {
            guard display != self.display else { return }
            self.display = display
            moves.append(display)
        }
    }

    private let pill = Pill()

    /// As the user drags the pill to a display and lets go of it there.
    private func drop(on display: Display.ID, _ model: AppModel) {
        pill.display = display
        model.pillDropped(on: display)
    }

    private func restore(_ model: AppModel) {
        model.newScreenRecorder = { ScreenRecorder() }
        model.displays.all = Displays().all
        model.pillDisplay = { IslandPanel.display }
        model.movePill = { IslandPanel.move(to: $0) }
    }

    private func recordingOnTheFirstDisplay() async throws -> (AppModel, SlowScreen, Recording) {
        let (model, screen, recording) = try recordingWithAScreenToAdd()
        model.addScreen(on: 1)
        screen.finishStart()
        while model.session?.addingScreen != nil { await Task.yield() }
        return (model, screen, recording)
    }

    private func recordingWithAScreenToAdd() throws -> (AppModel, SlowScreen, Recording) {
        // Over the user's own setting, and never written: no panel asks for the call's name.
        UserDefaults.standard.setVolatileDomain([CallNamePrompts.key: false], forName: UserDefaults.argumentDomain)
        let model = AppModel.shared, screen = SlowScreen()
        let recording = try store.create(app: nil, at: .now)
        try twoSeconds(into: recording.partialAudioURL)
        model.newScreenRecorder = { screen }
        model.displays.all = DisplayTests.two
        model.showPill()
        let pill = pill
        pill.display = 1
        pill.moves = []
        model.pillDisplay = { pill.display }
        model.movePill = { pill.move(to: $0) }
        model.debugRecord(recording)
        return (model, screen, recording)
    }

    /// Renamed and starred while the stopped recording was still being saved: the save keeps both.
    @Test func renameWhileSavingStays() async throws {
        let recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        var renamed = recording
        renamed.title = "Interview"
        renamed.favorite = true
        store.save(renamed)
        let saved = await store.finalize(recording)
        #expect(saved.title == "Interview" && saved.favorite == true)
    }

    @Test func finalizeTrimsTheMixMarksAndTranscript() async throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        recording.duration = 22
        recording.marks = [3, 12.5, 18]
        try quietEnds(into: recording.finalAudioURL)
        let original = try await AVURLAsset(url: recording.finalAudioURL).load(.duration).seconds
        let transcript = Transcript(segments: [
            .init(speaker: nil, start: 2, end: 3, text: "Before"),
            .init(speaker: "you", start: 6, end: 8, text: "First"),
            .init(speaker: "them", start: 15, end: 17, text: "Last"),
        ])
        try JSONEncoder().encode(transcript).write(to: recording.segmentsURL)
        try transcript.text.write(to: recording.transcriptURL, atomically: true, encoding: .utf8)
        store.save(recording)

        let cut = await store.finalize(recording)
        let length = try await AVURLAsset(url: cut.finalAudioURL).load(.duration).seconds
        #expect(abs(original - 22) < 0.05)
        #expect(length < original && abs(length - 9) < 0.12)
        #expect(abs(cut.duration - length) < 0.05)
        let marks = try #require(cut.marks)
        #expect(marks.count == 1)
        #expect(abs(try #require(marks.first) - 5.5) < 0.12)
        let kept = try #require(store.phrases(of: cut))
        #expect(kept.segments.map(\.text) == ["First", "Last"])
        #expect(kept.segments.first?.start == 0)
        #expect(abs(try #require(kept.segments.last?.end) - cut.duration) < 0.001)
        #expect(store.transcript(of: cut) == kept.text)
        store.reload()
        #expect(store.recordings.first { $0.id == cut.id }?.marks == marks)
    }

    @Test(arguments: [3.0, 8.0]) func finalizeTrimsTheRemuxedMixSidesAndScreen(movieStart: Double) async throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        recording.hasVideo = true
        recording.movieStart = movieStart
        try quietEnds(into: recording.partialAudioURL)
        try quietEnds(into: recording.tracks[0].partial)
        try quietEnds(into: recording.losslessTracks[1])
        try await writeScreen(into: recording.videoURL, seconds: 22 - Int(movieStart))
        store.save(recording)

        let cut = await store.finalize(recording)
        #expect(cut.hasVideo)
        #expect(abs(cut.duration - 9) < 0.12)
        #expect(abs(try #require(cut.movieStart) - max(0, movieStart - 7)) < 0.12)
        #expect(!FileManager.default.fileExists(atPath: cut.partialAudioURL.path))
        #expect(!FileManager.default.fileExists(atPath: cut.tracks[0].partial.path))
        for url in [cut.finalAudioURL, cut.tracks[0].final, cut.losslessTracks[1], cut.videoURL] {
            let length = try await AVURLAsset(url: url).load(.duration).seconds
            #expect(abs(length - cut.duration) < 0.05, "\(url.lastPathComponent): \(length)s")
        }
        let tracks = try await AVURLAsset(url: cut.videoURL).loadTracks(withMediaType: .audio)
        let heard = try await #require(tracks.first).load(.timeRange)
        #expect(heard.start == .zero && abs(heard.duration.seconds - cut.duration) < 0.05)
        let again = await store.finalize(cut)
        #expect(again == cut)
    }

    /// The screen added after the last words, in the silence that would be cut: nothing is.
    @Test func finalizeKeepsTheSilenceWithTheScreenInIt() async throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        recording.hasVideo = true
        recording.movieStart = 18
        try quietEnds(into: recording.partialAudioURL)
        try await writeScreen(into: recording.videoURL, seconds: 4)
        store.save(recording)

        let saved = await store.finalize(recording)
        #expect(saved.hasVideo && saved.movieStart == 18)
        for url in [saved.finalAudioURL, saved.videoURL] {
            #expect(abs(try await AVURLAsset(url: url).load(.duration).seconds - 22) < 0.1)
        }
    }

    @Test(arguments: [false, true]) func finalizeSkipsTheWholeCutWhenAudioCannotBeRead(corruptMix: Bool) async throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        recording.duration = 22
        recording.marks = [3, 12.5, 18]
        try quietEnds(into: recording.finalAudioURL)
        try quietEnds(into: recording.tracks[0].final)
        try Data("broken".utf8).write(to: corruptMix ? recording.finalAudioURL : recording.tracks[1].final)
        let audio = [recording.finalAudioURL] + recording.tracks.map(\.final)
        let originals = try audio.filter { FileManager.default.fileExists(atPath: $0.path) }.map { ($0, try Data(contentsOf: $0)) }

        #expect(await store.finalize(recording) == recording)
        for (url, before) in originals {
            #expect(try Data(contentsOf: url) == before)
        }
    }

    @Test func finalizeKeepsATranscriptWithoutPhraseTimes() async throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        recording.duration = 22
        try quietEnds(into: recording.finalAudioURL)
        let transcript = "A transcript without timestamps"
        try transcript.write(to: recording.transcriptURL, atomically: true, encoding: .utf8)

        #expect(await store.finalize(recording) == recording)
        #expect(store.transcript(of: recording) == transcript)
        #expect(abs(try await AVURLAsset(url: recording.finalAudioURL).load(.duration).seconds - 22) < 0.05)
    }

    private func quietEnds(into url: URL) throws {
        let rate = 48_000.0
        let settings = url.pathExtension == "wav"
            ? AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true)!.settings
            : AudioRecorder.fileSettings(rate: rate)
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let sound = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate))!
        sound.frameLength = sound.frameCapacity
        let samples = sound.floatChannelData![0]
        for second in 0..<22 {
            if (12..<14).contains(second) {
                for i in 0..<Int(rate) { samples[i] = 0.3 * sin(Float(i) * 2 * .pi / 100) }
            } else {
                samples.update(repeating: 0, count: Int(rate))
            }
            try file.write(from: sound)
        }
        file.close()
    }

    /// A folder duplicated or renamed in Finder is a recording of its own, so it plays and trashes itself.
    @Test func recordingIsItsFolder() async throws {
        let recording = try store.create(app: nil, at: .now, inLibrary: true)
        store.save(recording)
        let copy = RecordingStore.root.appending(path: "\(recording.id) copy", directoryHint: .isDirectory)
        defer { [recording.folder, copy].forEach { try? FileManager.default.removeItem(at: $0) } }
        try FileManager.default.copyItem(at: recording.folder, to: copy)
        await store.reload().value
        #expect(store.recordings.contains { $0.id == recording.id })
        #expect(store.recordings.first { $0.id == "\(recording.id) copy" }?.folder == copy)
    }

    /// A call saved in the library, as one added from a file is.
    private func libraryCall(titled title: String = "Call") throws -> Recording {
        var recording = try store.create(app: nil, at: .now, inLibrary: true)
        recording.title = title
        store.save(recording)
        return recording
    }

    /// Renamed, starred, deleted, put back, added and saved into the library while it was read: what
    /// the read found is older, and undoes none of it.
    @Test func changesDuringAReadStay() async throws {
        let files = FileManager.default
        let renamed = try libraryCall(), starred = try libraryCall(), deleted = try libraryCall(), putBack = try libraryCall()
        let unsaved = try call(titled: "Moved", at: .now + 120) // of another time, as the one added: not to get the name the deleted one leaves
        defer { for call in [renamed, starred, deleted, putBack, unsaved] { try? files.removeItem(at: call.folder) } }
        let reads = HeldReads(holding: [2])
        let store = RecordingStore(read: { await reads.read($0, $1) })
        await store.libraryRead()
        let reading = store.reload()
        await reads.reached(2) // it has the library as it was

        var call = renamed
        call.title = "Interview"
        store.save(call)
        call = starred
        call.favorite = true
        store.save(call)
        let trashed = [store.delete(deleted), store.delete(putBack)]
        defer { for folder in trashed.compactMap(\.self) { try? files.removeItem(at: folder) } }
        #expect(throws: Never.self) { try files.moveItem(at: #require(trashed[1]), to: putBack.folder) }
        store.save(putBack)
        var added = try store.create(app: nil, at: .now + 60, inLibrary: true)
        defer { try? files.removeItem(at: added.folder) }
        added.title = "Added"
        store.save(added)
        let moved = try await store.moveToLibrary(unsaved)
        defer { try? files.removeItem(at: moved.folder) }
        await reads.release(2)
        await reading.value

        let ids = store.recordings.map(\.id)
        #expect(Set(ids).count == ids.count)
        #expect(store.recordings.filter { $0.id == renamed.id }.map(\.title) == ["Interview"])
        #expect(store.recordings.filter { $0.id == starred.id }.map(\.favorite) == [true])
        #expect(!ids.contains(deleted.id) && ids.contains(putBack.id) && ids.contains(added.id))
        #expect(ids.contains(moved.id) && !ids.contains(unsaved.id))
    }

    /// The library chosen before was still being read when another took its place: none of its calls
    /// are shown, before or after that read is done.
    @Test func aReadOfTheLibraryBeforeIsNotShown() async throws {
        let files = FileManager.default, library = RecordingStore.root
        let old = try libraryCall()
        defer { try? files.removeItem(at: old.folder) }
        let other = files.temporaryDirectory.appending(path: "reprise-other-\(UUID())", directoryHint: .isDirectory)
        let aside = files.temporaryDirectory.appending(path: "reprise-aside-\(UUID())", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: other) }
        let call = Recording(id: "Other call", title: "Other call", app: nil, startedAt: .now, duration: 0, hasVideo: false)
        try files.createDirectory(at: other.appending(path: call.id, directoryHint: .isDirectory), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(call).write(to: other.appending(path: "\(call.id)/recording.json"))
        let reads = HeldReads(holding: [1])
        let store = RecordingStore(read: { await reads.read($0, $1) })
        await reads.reached(1)

        // From here on nothing throws: the tests' library is put back whatever happens.
        setenv("REPRISE_ROOT", other.path, 1)
        #expect(throws: Never.self) { try files.moveItem(at: library, to: aside) }
        await store.findLibrary()
        await store.reload().value
        let shown = { store.recordings.filter { !$0.isUnsaved }.map(\.id) }
        #expect(RecordingStore.root.path == other.path)
        #expect(shown() == [call.id])
        await reads.release(1)
        await reads.returned(1)
        for _ in 0..<20 { await Task.yield() } // for the store to have what that read found
        #expect(shown() == [call.id])
        #expect(!store.isFirstRead)

        try? files.removeItem(at: other)
        setenv("REPRISE_ROOT", library.path, 1)
        #expect(throws: Never.self) { try files.moveItem(at: aside, to: library) }
        await store.findLibrary()
        #expect(RecordingStore.root.path == library.path)
        #expect(store.isFirstRead && shown().isEmpty) // another library: its calls aren't known yet
        await store.libraryRead()
        #expect(!store.isFirstRead && shown().contains(old.id))
    }

    /// The skeleton is only for a library not read yet: not for one read again, nor an empty one. The
    /// calls on this Mac are listed meanwhile.
    @Test func onlyTheFirstReadIsAFirstRead() async throws {
        let unsaved = try call(titled: "On this Mac")
        defer { try? FileManager.default.removeItem(at: unsaved.folder) }
        let reads = HeldReads(holding: [1, 2])
        let store = RecordingStore(read: { _ = await reads.read($0, $1); return .init() })
        await reads.reached(1)
        #expect(store.isFirstRead)
        #expect(store.recordings.contains { $0.id == unsaved.id })
        await reads.release(1)
        await store.libraryRead()
        #expect(!store.isFirstRead && store.isLibraryRead)
        #expect(!store.recordings.contains { !$0.isUnsaved })

        let again = store.reload()
        await reads.reached(2)
        #expect(!store.isFirstRead)
        await reads.release(2)
        await again.value
        #expect(!store.isFirstRead)
    }

    /// A library that can't be read isn't being read for ever, and reading it again shows no skeleton.
    @Test func aFailedFirstReadIsOver() async {
        let reads = HeldReads(holding: [1, 2])
        let store = RecordingStore(read: { _ = await reads.read($0, $1); return nil })
        await reads.reached(1)
        #expect(store.isFirstRead)
        await reads.release(1)
        await store.libraryRead()
        #expect(!store.isFirstRead && !store.isLibraryRead)

        let again = store.reload()
        await reads.reached(2)
        #expect(!store.isFirstRead)
        await reads.release(2)
        await again.value
    }

    /// Reloaded ten times while the library was read: read once more after, not ten times, and never twice at once.
    @Test func readsDoNotPileUp() async {
        let reads = HeldReads(holding: [1])
        let store = RecordingStore(read: { await reads.read($0, $1) })
        await reads.reached(1)
        var reloading = store.reload()
        for _ in 1..<10 { reloading = store.reload() }
        for _ in 0..<20 { await Task.yield() }
        #expect(await reads.started == 1)
        await reads.release(1)
        await reloading.value
        #expect(await reads.started == 2)
        #expect(await reads.mostAtOnce == 1)
    }

    /// A library not read yet, or that can't be read now, isn't an empty one: no call leaves the list or
    /// Spotlight for it. Nor does a call whose file can't be read now.
    @Test func aFailedOrUnfinishedReadIsNotAnEmptyLibrary() async throws {
        let files = FileManager.default
        let kept = try libraryCall(), unreadable = try libraryCall()
        defer { [kept, unreadable].forEach { try? files.removeItem(at: $0.folder) } }
        let reads = HeldReads(holding: [1])
        let store = RecordingStore(read: { await reads.read($0, $1) })
        await reads.reached(1)
        #expect(store.unread == nil)
        #expect(store.spotlightChanges(since: [kept.id]).map { $0.gone } == nil)
        await reads.release(1)
        await store.libraryRead()
        #expect(store.isLibraryRead)
        let shown = store.recordings.map(\.id), library = Set(store.recordings.filter { !$0.isUnsaved }.map(\.id))
        #expect(library.isSuperset(of: [kept.id, unreadable.id]))

        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: RecordingStore.root.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: RecordingStore.root.path) }
        await store.reload().value
        #expect(store.recordings.map(\.id) == shown)
        #expect(store.spotlightChanges(since: library)?.gone.isEmpty == true)

        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: RecordingStore.root.path)
        let file = unreadable.folder.appending(path: "recording.json")
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }
        await store.reload().value
        #expect(store.recordings.contains { $0.id == unreadable.id })

        let launched = RecordingStore()
        await launched.libraryRead()
        #expect(launched.unread?.contains(unreadable.id) == true && !launched.isLibraryRead)
        #expect(!launched.recordings.contains { $0.id == unreadable.id })
        #expect(launched.spotlightChanges(since: library)?.gone.contains(unreadable.id) == false)
    }

    /// `count` calls saved in the library, a day apart, the latest first.
    private func libraryCalls(_ count: Int) throws -> [Recording] {
        try (1...count).map { day in
            let recording = try store.create(app: nil, at: .now - Double(day) * 86_400, inLibrary: true)
            store.save(recording)
            return recording
        }
    }

    /// At first only the latest calls are read, by their folders' names, and those not named by a date.
    /// The rest are read as they're needed, and are never taken for gone meanwhile.
    @Test func olderCallsAreReadOnceNeeded() async throws {
        let files = FileManager.default, batch = RecordingStore.batch
        let calls = try libraryCalls(2 * batch + 10), ids = calls.map(\.id)
        let renamed = RecordingStore.root.appending(path: "Board meeting", directoryHint: .isDirectory)
        defer { for folder in calls.map(\.folder) + [renamed] { try? files.removeItem(at: folder) } }
        try files.moveItem(at: calls[batch + 1].folder, to: renamed)
        let there = Set(ids).subtracting([ids[batch + 1]])
        let reads = HeldReads(holding: [2])
        let store = RecordingStore(read: { await reads.read($0, $1) })
        let shown = { Set(store.recordings.filter { !$0.isUnsaved }.map(\.id)) }
        await store.libraryRead()
        #expect(shown() == Set(ids.prefix(batch) + ["Board meeting"]))
        #expect(store.older == there.subtracting(ids.prefix(batch)) && !store.isLibraryRead && !store.isFirstRead)
        #expect(store.recent(5).map(\.id) == Array(ids.prefix(5)))
        #expect(await reads.started == 1) // Recent needs no more

        let last = try #require(ids.last)
        #expect(store.spotlightChanges(since: Set(ids))?.gone == [ids[batch + 1]]) // that folder is gone
        store.readMore()
        store.readMore() // still in sight: not more for it
        await reads.reached(2)
        #expect(!store.older.isEmpty && !store.isLibraryRead) // no search has seen them all yet
        await reads.release(2)
        await store.read([last]) // that very call, from Spotlight
        #expect(shown() == Set(ids.prefix(2 * batch + 2) + ["Board meeting", last]).subtracting([ids[batch + 1]]))

        try files.removeItem(at: calls[2 * batch + 5].folder)
        await store.readAll()
        #expect(store.isLibraryRead && shown() == there.union(["Board meeting"]).subtracting([ids[2 * batch + 5]]))
        #expect(store.spotlightChanges(since: Set(ids))?.gone == [ids[batch + 1], ids[2 * batch + 5]])
    }

    /// More folders that aren't calls than are read at a time, in the middle: the calls after them are still reached.
    @Test func foldersThatAreNotCallsDoNotHideOlderOnes() async throws {
        let files = FileManager.default, calls = try libraryCalls(3 * RecordingStore.batch)
        defer { for call in calls { try? files.removeItem(at: call.folder) } }
        for call in calls.dropFirst(5).dropLast(5) { try files.removeItem(at: call.folder.appending(path: "recording.json")) }
        let store = RecordingStore()
        await store.libraryRead()
        for _ in 0..<3 where !store.older.isEmpty {
            store.readMore()
            await store.reload().value
        }
        #expect(store.isLibraryRead)
        #expect(store.recordings.filter { !$0.isUnsaved }.map(\.id) == (calls.prefix(5) + calls.suffix(5)).map(\.id))
    }

    /// Read again, only a call that's new or changed since is read, and a failed read keeps the older ones waiting.
    @Test func onlyWhatChangedIsReadAgain() async throws {
        let files = FileManager.default, calls = try libraryCalls(RecordingStore.batch + 3)
        defer { for call in calls { try? files.removeItem(at: call.folder) } }
        let reads = HeldReads(holding: [])
        let store = RecordingStore(read: { await reads.read($0, $1) })
        await store.libraryRead()
        #expect(await reads.lastRead == Set(calls.prefix(RecordingStore.batch).map(\.id)))
        await store.reload().value
        #expect(await reads.lastRead.isEmpty)

        var call = calls[3]
        call.title = "Changed on another Mac"
        self.store.save(call)
        try files.removeItem(at: calls[4].folder)
        let new = try libraryCall()
        defer { try? files.removeItem(at: new.folder) }
        await store.reload().value
        #expect(await reads.lastRead == [call.id, new.id])
        #expect(store.recordings.first { $0.id == call.id }?.title == call.title)
        #expect(store.recordings.contains { $0.id == new.id } && !store.recordings.contains { $0.id == calls[4].id })

        let shown = store.recordings.map(\.id), older = store.older
        try files.setAttributes([.posixPermissions: 0o000], ofItemAtPath: RecordingStore.root.path)
        await store.readAll()
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: RecordingStore.root.path)
        #expect(store.recordings.map(\.id) == shown && store.older == older && !older.isEmpty && store.readFailed)
        await store.reload().value
        #expect(store.isLibraryRead && !store.readFailed)
    }

    /// The repairs and the clean-up at launch read only the older calls they're about.
    @Test func olderCallsAreFoundByTheirFiles() async throws {
        let calls = try libraryCalls(RecordingStore.batch + 5), old = calls[RecordingStore.batch + 2]
        defer { for call in calls { try? FileManager.default.removeItem(at: call.folder) } }
        try Data([1]).write(to: old.videoURL)
        let store = RecordingStore()
        #expect(await store.calls(having: "screen.mov", before: old.startedAt - 2 * 86_400).isEmpty)
        #expect(store.older.count == 5)
        #expect(await store.calls(having: "screen.mov", before: .now).map(\.id) == [old.id])
        #expect(store.older.count == 4)
    }

    /// The list reads more only once it's scrolled to its end, and a call opened from Spotlight at once.
    @Test(.timeLimit(.minutes(1))) func theListReadsMoreAtItsEnd() async throws {
        let batch = RecordingStore.batch, calls = try libraryCalls(4 * batch), model = AppModel.shared
        defer {
            for call in calls { try? FileManager.default.removeItem(at: call.folder) }
            model.selection = nil
        }
        await model.store.reload().value
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 900, height: 600), styleMask: .titled, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentViewController = NSHostingController(rootView: LibraryView(model: model))
        window.setContentSize(CGSize(width: 900, height: 600))
        window.orderFrontRegardless()
        defer { window.close() }
        try await Task.sleep(for: .seconds(1))
        #expect(model.store.older.count == 3 * batch)

        func table(in view: NSView) -> NSTableView? { view as? NSTableView ?? view.subviews.lazy.compactMap(table).first }
        let list = try #require(window.contentView.flatMap(table))
        list.scrollRowToVisible(list.numberOfRows - 1)
        while model.store.older.count == 3 * batch { try await Task.sleep(for: .milliseconds(50)) }
        try await Task.sleep(for: .seconds(1))
        #expect(model.store.older.count == 2 * batch) // no further on its own

        model.selection = calls.last?.id
        while model.store.older.count == 2 * batch { try await Task.sleep(for: .milliseconds(50)) }
        #expect(model.store.older.count == 2 * batch - 1)
        #expect(model.store.recordings.contains { $0.id == calls.last?.id })
    }

    /// Pasted into an agent: who said what and when, the marks, and where the files are.
    @Test func briefHasTheTranscriptMarksAndFolder() throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        recording.title = "Standup"
        recording.duration = 95
        recording.marks = [62]
        recording.participants = ["Anna", "Boris"]
        let segments = [("you", 1.0, "Hi"), ("you", 3, "all"), ("1", 61, "Ship it")].map { Transcript.Segment(speaker: $0, start: $1, end: $1 + 1, text: $2) }
        try JSONEncoder().encode(Transcript(segments: segments)).write(to: recording.segmentsURL)
        store.save(recording)
        let brief = store.brief(of: recording)
        #expect(brief.hasPrefix("# Standup\n"))
        // Reprise's own words are in the language of the Mac.
        #expect(brief.contains(String(localized: "Files: `\(recording.folder.path)`")) && brief.contains(String(localized: "Marked moments: \("1:02")")))
        #expect(brief.contains(String(localized: "Participants: \(["Anna", "Boris"].formatted(.list(type: .and)))")))
        #expect(brief.hasSuffix("## \(String(localized: "Transcript"))\n\n[0:01] \(you): Hi all\n\n[1:01] \(String(localized: "Speaker \("1")")): Ship it"))
    }

    /// A voice named in the library is named in the text that search, Copy and Spotlight read; a
    /// blank name gives it back its label.
    @Test func namedVoiceIsNamedInTheText() throws {
        let recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        let segments = [("you", 1.0, "Hi"), ("1", 3, "Hello")].map { Transcript.Segment(speaker: $0, start: $1, end: $1 + 1, text: $2) }
        try JSONEncoder().encode(Transcript(segments: segments)).write(to: recording.segmentsURL)
        store.save(recording)
        store.rename(voice: "1", to: " Anna ", in: recording)
        #expect(store.transcript(of: recording) == "\(you): Hi\n\nAnna: Hello")
        store.rename(voice: "1", to: " ", in: recording)
        #expect(store.transcript(of: recording) == "\(you): Hi\n\n\(String(localized: "Speaker \("1")")): Hello" && store.phrases(of: recording)?.names == nil)
    }

    /// A library folder renamed in Finder is still the library; one deleted is gone.
    @Test func libraryFolderFollowsARename() throws {
        let scratch = FileManager.default.temporaryDirectory.appending(path: "reprise-library-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let folder = scratch.appending(path: "Calls", directoryHint: .isDirectory), renamed = scratch.appending(path: "Old calls", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let bookmark = try folder.bookmarkData()
        try FileManager.default.moveItem(at: folder, to: renamed)
        #expect(RecordingStore.resolve(bookmark)?.folder.lastPathComponent == "Old calls")
        let trash = scratch.appending(path: ".Trash", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: renamed, to: trash.appending(path: "Old calls"))
        #expect(RecordingStore.resolve(bookmark) == nil) // not followed there
        try FileManager.default.removeItem(at: trash)
        #expect(RecordingStore.resolve(bookmark) == nil)
        #expect(RecordingStore.lastPath(of: bookmark)?.lastPathComponent == "Calls") // still the library, though it isn't there
    }

    /// Cut to a second in the middle: the sound, the marks and the phrases with it, timed from the
    /// cut; the call as it was in the Trash.
    @Test func trimCutsEverythingAndKeepsTheCallInTheTrash() async throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        try twoSeconds(into: recording.finalAudioURL)
        recording.duration = 2
        recording.marks = [0.2, 1.2]
        let segments = [("you", 0.1, "Before"), ("1", 0.9, "Inside"), ("you", 1.4, "Across")].map { Transcript.Segment(speaker: $0, start: $1, end: $1 + 0.3, text: $2) }
        try JSONEncoder().encode(Transcript(segments: segments, names: ["1": "Anna"])).write(to: recording.segmentsURL)
        store.save(recording)

        let trashed = try #require(try await store.trim(recording, to: 0.5...1.5))
        defer { try? FileManager.default.removeItem(at: trashed) }
        let cut = try #require(store.recordings.first { $0.id == recording.id })
        #expect(cut.duration == 1 && cut.marks == [0.7])
        #expect(abs(try await AVURLAsset(url: cut.finalAudioURL).load(.duration).seconds - 1) < 0.05)
        let phrases = try #require(store.phrases(of: cut))
        #expect(phrases.segments.map(\.text) == ["Inside", "Across"])
        #expect(phrases.segments.map(\.start) == [0.4, 0.9] && phrases.segments.last?.end == 1)
        #expect(store.transcript(of: cut) == "Anna: Inside\n\n\(you): Across") // the voices keep their names
        #expect(FileManager.default.fileExists(atPath: trashed.appending(path: "audio.m4a").path))
    }

    /// A part of the call, under its title and times, as long as asked.
    @Test func clipIsThePartUnderItsTitle() async throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder); try? FileManager.default.removeItem(at: recording.copiesFolder) }
        try twoSeconds(into: recording.finalAudioURL)
        recording.title = "Standup"
        let clip = try await store.clip(of: recording, 0.5...1.5)
        #expect(clip.lastPathComponent == "Standup 0.00–0.01.m4a")
        #expect(abs(try await AVURLAsset(url: clip).load(.duration).seconds - 1) < 0.05)
    }

    private func twoSeconds(into url: URL) throws {
        let file = try AVAudioFile(forWriting: url, settings: AudioRecorder.fileSettings(rate: 48_000), commonFormat: .pcmFormatFloat32, interleaved: false)
        let sound = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96_000)!
        sound.frameLength = 96_000
        for i in 0..<96_000 { sound.floatChannelData![0][i] = 0.3 * sin(Float(i) * 2 * .pi / 109) }
        try file.write(from: sound)
    }

    /// Trashed while searching: the next match is selected, not the next call in the whole library.
    @Test func trashingSelectsTheNextCallShown() {
        #expect(AppModel.next(after: "b", in: ["a", "b", "d"]) == "d") // "c" is hidden by the search
        #expect(AppModel.next(after: "d", in: ["a", "b", "d"]) == "b")
        #expect(AppModel.next(after: "a", in: ["a"]) == nil)
    }

    /// Shared and dragged out under its title, not as one "audio.m4a" after another.
    @Test func callFileIsNamedAfterTheTitle() throws {
        var recording = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: recording.folder) }
        recording.title = "Q3/Q4 review"
        try Data("sound".utf8).write(to: recording.finalAudioURL)
        let copy = CallFile(recording).named()
        defer { try? FileManager.default.removeItem(at: recording.copiesFolder) }
        #expect(copy.lastPathComponent == "Q3-Q4 review.m4a")
        #expect(copy.path.hasPrefix(recording.copiesFolder.path)) // where trashing the call removes it
        #expect(FileManager.default.contentsEqual(atPath: copy.path, andPath: recording.finalAudioURL.path))
    }

    /// A recording made elsewhere, dropped onto the library: a call under the file's name, as long as
    /// the file, which stays where it was. A call of the library's own dragged back in isn't added again.
    @Test func droppedRecordingBecomesACall() async throws {
        let name = "Interview \(UUID().uuidString)"
        let wav = FileManager.default.temporaryDirectory.appending(path: "\(name).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        let file = try AVAudioFile(forWriting: wav, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                                                               AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false])
        let sound = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 96_000)!
        sound.frameLength = 96_000
        try file.write(from: sound)
        file.close()
        var own = try store.create(app: nil, at: .now)
        defer { try? FileManager.default.removeItem(at: own.folder); try? FileManager.default.removeItem(at: own.copiesFolder) }
        own.title = "Own call"
        try twoSeconds(into: own.finalAudioURL)

        let model = AppModel.shared
        model.add([wav, CallFile(own).named(), own.finalAudioURL])
        await model.stopRecording() // waits for it, as quitting does
        let added = try #require(model.store.recordings.first { $0.title == name })
        defer { try? FileManager.default.removeItem(at: added.folder) }
        #expect(abs(added.duration - 2) < 0.05 && !model.isLive(added))
        #expect(FileManager.default.fileExists(atPath: wav.path))
        #expect(!model.store.recordings.contains { $0.title == "Own call" || $0.title == "audio" })
    }

    /// Sound in the crash-safe stream, and a movie without sound that lasts `seconds`, as a recording leaves them.
    private func screenRecording(movieStart: TimeInterval?, seconds: Int = 1) async throws -> Recording {
        var recording = try store.create(app: nil, at: .now)
        recording.hasVideo = true
        recording.movieStart = movieStart

        let file = try AVAudioFile(forWriting: recording.partialAudioURL, settings: AudioRecorder.fileSettings(rate: 48_000), commonFormat: .pcmFormatFloat32, interleaved: false)
        let sound = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!, frameCapacity: 48_000)!
        sound.frameLength = 48_000
        for i in 0..<48_000 { sound.floatChannelData![0][i] = 0.3 * sin(Float(i) * 2 * .pi / 109) }
        for _ in 0..<(Int(movieStart ?? 0) + seconds + 1) { try file.write(from: sound) }
        file.close()

        try await writeScreen(into: recording.videoURL, seconds: seconds)
        store.save(recording)
        return recording
    }

    private func writeScreen(into url: URL, seconds: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &pixels)
        for frame in 0..<(30 * seconds) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(10)) }
            frames.append(pixels!, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30))
        }
        input.markAsFinished()
        await writer.finishWriting()
        #expect(writer.status == .completed)
    }
}

@MainActor struct CalendarEventsTests {
    private let store = EKEventStore()

    private func event(_ title: String, from start: TimeInterval, to end: TimeInterval, allDay: Bool = false) -> EKEvent {
        let event = EKEvent(eventStore: store)
        event.title = title
        event.startDate = .init(timeIntervalSinceReferenceDate: start * 60)
        event.endDate = .init(timeIntervalSinceReferenceDate: end * 60)
        event.isAllDay = allDay
        return event
    }

    /// The call starts at minute `at`.
    private func title(at minute: TimeInterval, _ events: [EKEvent]) -> String? {
        CalendarEvents.event(at: .init(timeIntervalSinceReferenceDate: minute * 60), among: events)?.title
    }

    @Test func picksTheEventGoingOnOrAboutToStart() {
        let standup = event("Standup", from: 600, to: 615), review = event("Review", from: 660, to: 720)
        let day = event("Offsite", from: 0, to: 1440, allDay: true)
        #expect(title(at: 605, [day, standup, review]) == "Standup")
        #expect(title(at: 652, [day, standup, review]) == "Review") // joined 8 minutes early
        #expect(title(at: 630, [day, standup, review]) == nil) // between them; never the all-day one
        #expect(title(at: 714, [event("Long", from: 540, to: 780), review]) == "Review") // the one that began last
    }
}

struct TranscriptTests {
    let phrase = { (speaker: String?, start: Double, text: String) in Transcript.Segment(speaker: speaker, start: start, end: start + 2, text: text) }

    @Test func mergesSidesByTime() {
        let merged = Transcriber.merge(you: [phrase(nil, 1, "Hi"), phrase(nil, 8, "So")], them: [phrase(nil, 3, "Hello")])
        #expect(merged.segments == [phrase("you", 1, "Hi"), phrase("them", 3, "Hello"), phrase("you", 8, "So")])
        #expect(merged.text == "\(you): Hi\n\n\(String(localized: "Others")): Hello\n\n\(you): So")
    }

    @Test func numbersTheVoicesTheServiceToldApart() {
        // Labels as the service gives them, in the order they first speak; on the microphone it's you.
        let merged = Transcriber.merge(you: [phrase("A", 4, "Me")], them: [phrase("B", 1, "One"), phrase("A", 3, "Two"), phrase("B", 6, "One again")])
        #expect(merged.segments.map(\.speaker) == ["1", "2", "you", "1"])
        // One voice is just the others; on the mix, nobody in particular.
        #expect(Transcriber.merge(you: [], them: [phrase("A", 1, "Hello")]).segments.map(\.speaker) == ["them"])
        #expect(Transcriber.numbered([phrase("A", 1, "Hello")], alone: nil).map(\.speaker) == [nil])
        #expect(Transcript(segments: [phrase(nil, 1, "Hello"), phrase(nil, 3, "there")]).text == "Hello there")
    }

    /// Shown a paragraph each time the speaker changes, and a long one cut after a phrase.
    @Test func paragraphsFollowTheSpeakers() {
        let long = String(repeating: "word ", count: 120) // 600 characters
        let segments = [phrase("you", 1, "Hi"), phrase("you", 2, "all"), phrase("1", 3, long), phrase("1", 4, long), phrase("1", 5, long), phrase("you", 6, "Bye")]
        #expect(Transcript(segments: segments).paragraphs == [0..<2, 2..<4, 4..<5, 5..<6])
    }

    /// As Find marks a document: every match, whatever its case and accents.
    /// Times from a service are shown as they come: one no clock can show reads --:--, not a crash.
    @Test(arguments: [(42.7, "0:42"), (3_725, "1:02:05"), (.nan, "--:--"), (.infinity, "--:--"), (1e30, "--:--")] as [(Double, String)])
    func clockShowsAnyTime(seconds: Double, shown: String) {
        #expect(seconds.clock == shown)
    }

    /// A transcript laid out in pieces: its paragraphs, a long one cut after its sentences, all of it kept.
    @Test func longTranscriptComesInPieces() {
        let long = (1...100).map { "Sentence number \($0) of the call, said at some length here." }.joined(separator: " ")
        let text = "You: Short.\n\nOthers: " + long
        let pieces = Paragraphs.pieces(of: text)
        #expect(pieces.first == "You: Short.")
        #expect(pieces.count > 4 && pieces.dropFirst().allSatisfy { $0.utf8.count < 1100 })
        #expect(pieces.dropFirst().joined() == "Others: " + long)
        // Without a sentence's end, cut after words.
        let words = Array(repeating: "and then we went on talking", count: 200).joined(separator: " ")
        #expect(Paragraphs.pieces(of: words).count > 4 && Paragraphs.pieces(of: words).joined() == words)
    }

    @Test func searchMarksEveryMatch() {
        let marked = AttributedString("Ship it, then ship the éclair", marking: "SHIP")
        #expect(marked.runs.filter { $0.backgroundColor != nil }.map { String(marked[$0.range].characters) } == ["Ship", "ship"])
        #expect(AttributedString("Eclair time", marking: "éclair").runs.contains { $0.backgroundColor != nil })
        #expect(AttributedString("Ship", marking: "").runs.allSatisfy { $0.backgroundColor == nil })
    }

    @Test func readsDiarizedJSON() throws {
        let answer = #"{"task":"transcribe","text":"Shall we start? Yes.","segments":[{"type":"transcript.text.segment","id":"seg_0","start":0.0,"end":1.5,"speaker":"A","text":" Shall we start?"},{"type":"transcript.text.segment","id":"seg_1","start":2.0,"end":4.0,"speaker":"B","text":"Yes."}]}"#
        let segments = try JSONDecoder().decode(Transcript.self, from: Data(answer.utf8)).segments
        #expect(segments.map(\.speaker) == ["A", "B"] && segments[1].end == 4)
    }

    /// Only a bad request about the format keeps it from being asked for again.
    @Test func remembersOnlyAFormatTurnedDown() {
        let openAI = #"{"error":{"message":"response_format 'verbose_json' is not compatible with model 'gpt-4o-transcribe'."}}"#
        let validation = #"{"detail":[{"loc":["body","response_format"],"msg":"value is not a valid enumeration member"}]}"#
        let language = #"{"error":{"message":"Invalid language 'xx'. Language parameter must be specified in ISO-639-1 format."}}"#
        #expect(Transcriber.turnsDown(.timed, answer: Data(openAI.utf8)))
        #expect(Transcriber.turnsDown(.diarized, answer: Data(validation.utf8)))
        #expect(!Transcriber.turnsDown(.timed, answer: Data(language.utf8)))
    }
}

@MainActor struct RecordingControlTests {
    /// The control's extension reads what Reprise last said, in another process.
    @Test func controlSeesWhetherRepriseRecords() {
        RecordingControl.show(recording: true)
        #expect(RecordingControl.isRecording)
        RecordingControl.show(recording: false)
        #expect(!RecordingControl.isRecording)
    }
}

@MainActor struct SpotlightTests {
    /// Found by its title, the people invited and what was said.
    @Test func callIsFoundByItsTitlePeopleAndWords() {
        let recording = Recording(id: "2026-10-06 21.30.12 Zoom", title: "Standup", app: nil, startedAt: .now, duration: 95, hasVideo: false, participants: ["Anna"])
        let item = CallEntity(recording, transcript: "Ship it").attributeSet
        #expect(item.displayName == "Standup")
        #expect(item.participants == ["Anna"])
        let spotlight = CSSearchableItem(appEntity: CallEntity(recording, transcript: "Ship it"))
        #expect(spotlight.attributeSet.textContent == "Ship it")
        #expect(AppDelegate.call(fromSpotlight: spotlight.uniqueIdentifier) == recording.id) // a click on the result opens it
    }
}

struct EchoCancellerTests {
    let rate = 48_000

    /// Like speech: voiced syllables, five a second, each at a pitch of its own, in the given
    /// stretches of seconds. A sawtooth has a voice's harmonics, and AAC keeps them as it does a voice's.
    private func voice(_ seed: UInt64, in stretches: [Range<Double>], length: Int) -> [Float] {
        var state = seed
        var samples = [Float](repeating: 0, count: length), phase: Double = 0, pitch: Double = 150, low: Float = 0
        for i in 0..<length {
            let t = Double(i) / Double(rate)
            if i % (rate / 5) == 0 {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                pitch = 100 + Double(state >> 40) / Double(1 << 24) * 150
            }
            phase = (phase + pitch / Double(rate)).truncatingRemainder(dividingBy: 1)
            low = 0.8 * low + 0.2 * Float(2 * phase - 1)
            guard stretches.contains(where: { $0.contains(t) }) else { continue }
            let syllable = t.truncatingRemainder(dividingBy: 0.2) / 0.15
            samples[i] = syllable < 1 ? 0.5 * low * Float(sin(.pi * syllable) * sin(.pi * syllable)) : 0
        }
        return samples
    }

    private func write(_ samples: [Float], to url: URL) throws {
        let settings: [String: Any] = url.pathExtension == "wav"
            ? [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16]
            : AudioRecorder.fileSettings(rate: Double(rate))
        let file = try AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(samples.count))!
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: samples.count) }
        try file.write(from: buffer)
    }

    private func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    private func energy(_ samples: [Float], from start: Double, to end: Double) -> Float {
        vDSP.sumOfSquares(samples[Int(start * Double(rate))..<Int(end * Double(rate))])
    }

    /// Twenty seconds: they talk, then you, then both. Their sound comes back 25 ms later, with a
    /// reflection: what a MacBook's microphone hears of its speakers.
    private func call(echo: Bool, as format: String = "m4a") throws -> (you: URL, them: URL, near: [Float]) {
        let folder = FileManager.default.temporaryDirectory.appending(path: "reprise-echo-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let length = 20 * rate
        let far = voice(1, in: [0..<8, 14..<20], length: length), near = voice(2, in: [8..<20], length: length)
        let delay = rate / 40
        let mic = (0..<length).map { i in
            near[i] + (echo && i >= delay + 96 ? 0.4 * far[i - delay] + 0.15 * far[i - delay - 96] : 0)
        }
        let you = folder.appending(path: "you.\(format)"), them = folder.appending(path: "them.\(format)")
        try write(mic, to: you)
        try write(far, to: them)
        return (you, them, near)
    }

    @Test(arguments: ["m4a", "wav"])
    func takesTheirEchoOutOfYourSide(format: String) throws {
        let (you, them, near) = try call(echo: true, as: format)
        defer { try? FileManager.default.removeItem(at: you.deletingLastPathComponent()) }
        let before = try read(you), recorded = try Data(contentsOf: you)
        #expect(try EchoCanceller.lag(of: you, behind: them) == rate / 40)
        // Your side as recorded is in the Trash, named after its call.
        let trashed = try #require(try EchoCanceller.clean(you, against: them))
        defer { try? FileManager.default.removeItem(at: trashed) }
        #expect(try Data(contentsOf: trashed) == recorded)
        #expect(trashed.lastPathComponent.hasPrefix(you.deletingLastPathComponent().lastPathComponent))
        #expect(try FileManager.default.contentsOfDirectory(atPath: you.deletingLastPathComponent().path).sorted() == ["them.\(format)", "you.\(format)"])
        let after = try read(you)
        #expect(after.count == before.count) // on the same timeline as the others and the transcript
        // Once it has learned the echo path: their voice alone, at least 20 dB quieter (28 measured).
        #expect(energy(before, from: 4, to: 8) > 100 * energy(after, from: 4, to: 8))
        // Your voice alone stays as it was, to within 1% (0.2% measured).
        let yours = vDSP.subtract(Array(after[8 * rate..<14 * rate]), Array(near[8 * rate..<14 * rate]))
        #expect(vDSP.sumOfSquares(yours) < 0.01 * energy(near, from: 8, to: 14))
    }

    @Test func withHeadphonesYourSideStaysAsItIs() throws {
        let (you, them, _) = try call(echo: false)
        defer { try? FileManager.default.removeItem(at: you.deletingLastPathComponent()) }
        let before = try Data(contentsOf: you)
        #expect(try EchoCanceller.clean(you, against: them) == nil)
        #expect(try Data(contentsOf: you) == before)
    }
}

/// The files' side of a recording, fed as the IO thread feeds it: 40 ms cycles at the device's rate.
struct EncodingTests {
    /// One cycle: a buffer for each file, each holding its value.
    private func cycles(_ values: [Float], rate: Double) -> [AVAudioPCMBuffer] {
        values.map { value in
            let buffer = AVAudioPCMBuffer(pcmFormat: AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!, frameCapacity: AVAudioFrameCount(rate / 25))!
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].update(repeating: value, count: Int(buffer.frameLength))
            return buffer
        }
    }

    private func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    /// The cycles in the order they came, and lost sound as silence where it was lost.
    @Test func cyclesAndSilenceInOrder() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let encoding = Encoding(files: [try WAVWriter(url: url, rate: 48_000)])
        encoding.use(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!)
        for (value, lost) in [(0.25, 0.0), (0.5, 0.005), (-0.5, 0.1)] as [(Float, Double)] {
            let cycle = cycles([value], rate: 48_000)
            encoding.hand(cycle, frames: 1920, after: lost)
        }
        encoding.close()
        let samples = try read(url), delay = AudioRecorder.encoderDelay
        #expect(samples.count == delay + 3 * 1920 + 4800) // 5 ms is the clocks' jitter, not lost sound
        #expect(samples[delay..<delay + 1920].allSatisfy { abs($0 - 0.25) < 0.001 })
        #expect(samples[delay + 1920..<delay + 3840].allSatisfy { abs($0 - 0.5) < 0.001 })
        #expect(samples[delay + 3840..<delay + 3840 + 4800].allSatisfy { $0 == 0 })
        #expect(samples[(delay + 3840 + 4800)...].allSatisfy { abs($0 + 0.5) < 0.001 })
    }

    /// Ten seconds, encoded half a second at a time behind the cycles, and all of it in the file.
    @Test func everythingHandedIsWritten() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let encoding = Encoding(files: [try WAVWriter(url: url, rate: 48_000)])
        encoding.use(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!)
        for n in 0..<250 { encoding.hand(cycles([Float(n) / 1000], rate: 48_000), frames: 1920, after: 0) }
        encoding.close()
        let samples = try read(url)
        #expect(samples.count == AudioRecorder.encoderDelay + 250 * 1920)
        #expect(abs(samples[AudioRecorder.encoderDelay + 249 * 1920] - 0.249) < 0.001)
    }

    /// Encoded straight from the handed sound, in quarter seconds: the sound a writer fed cycle by cycle
    /// writes, to the same length. Not the same bytes: the encoder rounds a little differently with how
    /// much it gets at a time (-99 dB). A sample lost or doubled would be 0 dB.
    @Test func encodesWhatAWriterFedDirectlyWrites() throws {
        let urls = (0..<2).map { _ in FileManager.default.temporaryDirectory.appending(path: "reprise-\(UUID().uuidString).aac") }
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        let encoding = Encoding(files: [try ADTSWriter(url: urls[0], rate: 48_000)])
        let direct = try ADTSWriter(url: urls[1], rate: 48_000)
        encoding.use(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!)
        let cycle = cycles([0], rate: 48_000)
        for n in 0..<75 { // three seconds
            for i in 0..<1920 { cycle[0].floatChannelData![0][i] = 0.3 * sin(Float(n * 1920 + i) * 0.02) }
            encoding.hand(cycle, frames: 1920, after: 0)
            try direct.encode(cycle[0])
        }
        encoding.close()
        direct.close()
        let (handed, fed) = (try read(urls[0]), try read(urls[1]))
        #expect(handed.count == fed.count)
        let apart = zip(handed, fed).reduce(Float(0)) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }, loud = fed.reduce(Float(0)) { $0 + $1 * $1 }
        #expect(apart < loud * 1e-6) // 60 dB under the sound
    }

    /// A headset at 24 kHz into 48 kHz files, then a microphone at 48 kHz: a second each, two in the file.
    @Test func aMicrophoneChangingRateKeepsTheLength() throws {
        let urls = (0..<2).map { _ in FileManager.default.temporaryDirectory.appending(path: "reprise-\(UUID().uuidString).wav") }
        defer { urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        let encoding = Encoding(files: try urls.map { try WAVWriter(url: $0, rate: 48_000) })
        for rate in [24_000.0, 48_000] {
            encoding.use(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!)
            for _ in 0..<25 { encoding.hand(cycles([0.3, -0.3], rate: rate), frames: Int(rate / 25), after: 0) }
        }
        encoding.close()
        for url in urls { #expect(abs(try read(url).count - (AudioRecorder.encoderDelay + 96_000)) < 100) }
    }
}

struct WAVWriterTests {
    /// Thirteen hours in, past what a WAV's sizes hold: the header says as much as it can.
    @Test func headerOfASidePast4GB() {
        let header = WAVWriter.header(rate: 48_000, frames: 13 * 3600 * 48_000)
        #expect(header.count == 44)
        #expect(header.suffix(4) == Data([0xFF, 0xFF, 0xFF, 0xFF]))
    }

    /// A second of a tone, 40 ms at a time, as the recorder hands it over.
    private func record(into url: URL, closing: Bool) throws -> WAVWriter {
        let writer = try WAVWriter(url: url, rate: 48_000)
        let cycle = AVAudioPCMBuffer(pcmFormat: writer.format, frameCapacity: 1920)!
        cycle.frameLength = 1920
        for n in 0..<25 {
            for i in 0..<1920 { cycle.floatChannelData![0][i] = 0.5 * sin(Float(n * 1920 + i) * 2 * .pi / 48) }
            try writer.encode(cycle)
            _ = writer.writeIfDue()
        }
        if closing { writer.close() }
        return writer
    }

    /// The tone, after the AAC files' encoder delay of silence, so the sides line up with the mix.
    @Test func writesWhatItGets() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try record(into: url, closing: true)
        let file = try AVAudioFile(forReading: url)
        #expect(file.length == Int64(AudioRecorder.encoderDelay + 48_000))
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        let samples = UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength))
        #expect(samples.prefix(AudioRecorder.encoderDelay).allSatisfy { $0 == 0 })
        #expect(abs(samples[AudioRecorder.encoderDelay + 12] - 0.5) < 0.001) // a quarter of the tone's period in
    }

    /// Cut short without a close, as by a crash: what was written plays.
    @Test func playsWithoutAClose() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "reprise-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try record(into: url, closing: false)
        #expect(writer.written > 24_000)
        #expect(try AVAudioFile(forReading: url).length == Int64(writer.written))
    }
}
