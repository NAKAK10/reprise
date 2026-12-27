import AVFoundation
import Accelerate
import AppKit
import Testing
@testable import Reprise

struct PartBoundaryTests {
    @Test(arguments: [(0, 3, 2.9, 0), (0, 3, 3, 3), (0, 3, 7.5, 6), (6, 5, 10.9, 6), (6, 5, 11, 11), (9, 15, 24, 24), (9, 3, 8, 9)] as [(Double, Double, Double, Double)])
    func partsAreWholeIntervals(end: Double, interval: Double, now: Double, next: Double) {
        #expect(PartSaver.boundary(after: end * 60, every: interval * 60, at: now * 60) == next * 60)
    }

    @Test func namesSortInTime() {
        let names = [PartSaver.fileName(1, 0...180), PartSaver.fileName(2, 180...480), PartSaver.fileName(12, 480...3_600)]
        #expect(names == ["part-001 (0-3 min).m4a", "part-002 (3-8 min).m4a", "part-012 (8-60 min).m4a"])
        #expect(names.sorted() == names)
    }
}

/// In the store's suite: they share the one scratch library with its tests, so one at a time.
extension RecordingStoreTests {
    private var files: FileManager { .default }

    /// `minutes` of a tone that gets louder and quieter, with nothing but silence for the first and last `quiet` seconds.
    private func tone(minutes: Double, quiet: Int = 0, into url: URL) throws {
        let rate = 48_000, seconds = Int((minutes * 60).rounded())
        let file = try AVAudioFile(forWriting: url, settings: AudioRecorder.fileSettings(rate: Double(rate)), commonFormat: .pcmFormatFloat32, interleaved: false)
        let sound = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(rate))!
        sound.frameLength = sound.frameCapacity
        let wave = (0..<rate).map { sin(Float($0) * 2 * .pi / 100) }
        var samples = wave
        for second in 0..<seconds {
            let level: Float = second < quiet || second >= seconds - quiet ? 0 : 0.1 + 0.05 * Float(second % 7)
            vDSP.multiply(level, wave, result: &samples)
            sound.floatChannelData![0].update(from: samples, count: rate)
            try file.write(from: sound)
        }
        file.close()
    }

    private func samples(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    /// A call that began `ago` minutes ago, with that much sound and a bit more in its stream.
    private func goingOn(_ title: String, for ago: Double, quiet: Int = 0) throws -> (AppModel, Recording) {
        // Over the user's own settings, and never written: no panel asks at the end.
        UserDefaults.standard.setVolatileDomain([CallNamePrompts.key: false, PartSaver.key: 0], forName: UserDefaults.argumentDomain)
        try files.createDirectory(at: RecordingStore.root, withIntermediateDirectories: true)
        let model = AppModel.shared
        var recording = try store.create(app: nil, at: .now - ago * 60)
        recording.title = title
        try tone(minutes: ago + 0.1, quiet: quiet, into: recording.partialAudioURL)
        model.store.save(recording)
        return (model, recording)
    }

    /// What's in the library of the call that had `recording`'s folder, by folder.
    private func inLibrary(of recording: Recording) throws -> [String: Set<String>] {
        let name = recording.folder.lastPathComponent
        return try Dictionary(uniqueKeysWithValues: files.contentsOfDirectory(atPath: RecordingStore.root.path).filter { $0.hasPrefix(name) }.map {
            ($0, try Set(files.contentsOfDirectory(atPath: RecordingStore.root.appending(path: $0).path)))
        })
    }

    private func wait(_ what: String, until isDone: () throws -> Bool) async throws {
        for _ in 0..<1_000 {
            if try isDone() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        Issue.record("Never happened: \(what)")
    }

    private func panel(_ title: String) -> NSPanel? {
        NSApp.windows.lazy.compactMap { $0 as? NSPanel }.first { $0.isVisible && ($0.initialFirstResponder as? NSTextField)?.stringValue == title }
    }

    /// Clicks into the panel's field and types over the title.
    private func type(_ text: String, in title: String) throws -> NSPanel {
        #expect(Self.ignoresKeys)
        let panel = try #require(panel(title))
        panel.makeKey()
        let editor = try #require((panel.initialFirstResponder as? NSTextField)?.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        return panel
    }

    private func answer(_ panel: NSPanel, named title: String) throws {
        let field = try #require(panel.initialFirstResponder as? NSTextField), text = NSTextView()
        text.string = title
        _ = field.delegate?.control?(field, textView: text, doCommandBy: #selector(NSResponder.insertNewline(_:)))
    }

    private var finished: Set<String> { ["audio.m4a", "recording.json"] }

    /// The interval goes from 3 minutes to 5: every packet of the stream is in one part, in order.
    @Test func partsPlayAndJoinIntoTheCall() async throws {
        let (model, recording) = try goingOn("Joined", for: 11)
        defer { model.store.remove(recording) }
        model.store.saveDuringCall(recording.id)
        #expect(try inLibrary(of: recording).isEmpty)
        var place = ADTSPlace()
        for (from, to) in [(0.0, 3.0), (3, 6), (6, 11)] { place = try await model.store.addPart(of: recording.id, from: place, from * 60...to * 60) }
        await #expect(throws: ADTSPlace.Behind.self) { _ = try await model.store.addPart(of: recording.id, from: place, 660...960) }

        let parts = try #require(model.store.current(recording.id)?.parts)
        let folder = RecordingStore.root.appending(path: parts.folder)
        defer { try? files.removeItem(at: folder) }
        #expect(parts.files == ["part-001 (0-3 min).m4a", "part-002 (3-6 min).m4a", "part-003 (6-11 min).m4a"])
        #expect(try Set(files.contentsOfDirectory(atPath: folder.path)) == Set(parts.files)) // and nothing half made
        let whole = try samples(recording.partialAudioURL)
        var at = 0
        for name in parts.files {
            let part = try samples(folder.appending(path: name))
            let differs = vDSP.maximumMagnitude(vDSP.subtract(part[2_048...], whole[(at + 2_048)..<(at + part.count)])) // past the first packets, which fade in
            #expect(differs < 0.001, "\(name)")
            at += part.count
        }
        #expect(at == place.packets * ADTSPlace.framesInPacket && abs(Double(at) / 48_000 - 660) < 0.03)
    }

    @Test func aCallSavedWhileItGoesOnEndsAsOne() async throws {
        let (model, recording) = try goingOn("Going on", for: 7, quiet: 20)
        let keyWindow = NSApp.keyWindow
        model.debugRecord(recording, savingEvery: 3)
        try await wait("the panel") { panel("Going on") != nil }
        let asked = try #require(panel("Going on"))
        #expect(!asked.isKeyWindow && NSApp.keyWindow === keyWindow) // whoever types goes on typing
        #expect(try inLibrary(of: recording).isEmpty)
        try answer(asked, named: "Planning: Q1")

        let folder = "\(recording.folder.lastPathComponent)(Planning- Q1)"
        try await wait("the first part") { try inLibrary(of: recording) == [folder: ["part-001 (0-6 min).m4a"]] }
        #expect(model.session?.recording.title == "Planning: Q1" && model.store.current(recording.id)?.isUnsaved == true)
        model.mark() // written whole over the call's file: what's noted of the parts stays
        #expect(model.store.current(recording.id)?.parts?.files.count == 1)
        await model.store.reload().value
        #expect(model.store.recordings.filter { $0.title == "Planning: Q1" }.count == 1) // the parts aren't another call
        let part = try await AVURLAsset(url: RecordingStore.root.appending(path: "\(folder)/part-001 (0-6 min).m4a")).load(.duration).seconds
        #expect(abs(part - 360) < 0.05) // with its silence

        await model.stopRecording()
        let saved = try #require(model.store.current(recording.id))
        defer { try? files.removeItem(at: saved.folder) }
        #expect(saved.id == folder && saved.title == "Planning: Q1" && saved.parts == nil && panel("Planning: Q1") == nil)
        #expect(try inLibrary(of: recording) == [folder: finished])
        #expect(!files.fileExists(atPath: recording.folder.path))
        #expect(try !String(contentsOf: saved.folder.appending(path: "recording.json"), encoding: .utf8).contains("parts"))
        let length = try await AVURLAsset(url: saved.finalAudioURL).load(.duration).seconds
        #expect(abs(length - (426 - 40 + 7)) < 0.3) // and the silence is cut from the finished one
    }

    /// The question is taken back as the call ends, "Save at the End" is final, and a short call isn't asked about.
    @Test(arguments: ["unanswered", "at the end", "short"]) func notSavedUntilTheEnd(how: String) async throws {
        let (model, recording) = try goingOn("Not yet \(how)", for: how == "short" ? 1 : 4)
        model.debugRecord(recording, savingEvery: 3)
        if how != "short" {
            try await wait("the panel") { panel(recording.title) != nil }
            if how == "at the end" {
                panel(recording.title)?.cancelOperation(nil)
                try await wait("the answer") { model.session?.saver?.isDeclined == true }
                model.session?.saver?.minutes = 5
            }
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect((panel(recording.title) != nil) == (how == "unanswered"))
        #expect(try inLibrary(of: recording).isEmpty && model.store.current(recording.id)?.parts == nil)
        await model.stopRecording()
        #expect(panel(recording.title) == nil)
        let saved = try #require(model.store.current(recording.id))
        defer { try? files.removeItem(at: saved.folder) }
        #expect(try inLibrary(of: recording) == [recording.folder.lastPathComponent: finished])
    }

    /// A name is typed as the call ends. Asked after it: in the same panel, and once, also when it's answered at once. Not asked: it's the name.
    @Test(arguments: ["asked", "answered at once", "setting off", "next call's prompt"]) func aNameTypedAsTheCallEnds(how: String) async throws {
        let (model, recording) = try goingOn("Typed \(how)", for: 4)
        let asks = ["asked", "answered at once"].contains(how)
        model.debugRecord(recording, savingEvery: 3)
        try await wait("the panel") { panel(recording.title) != nil }
        let asked = try type("Weekly sync", in: recording.title)
        if how != "setting off" { UserDefaults.standard.setVolatileDomain([CallNamePrompts.key: true, PartSaver.key: 0], forName: UserDefaults.argumentDomain) }
        if how == "next call's prompt" { model.debugShow(.prompt(MeetingApp(id: "us.zoom.xos", name: "Zoom"))) }
        let stopping = Task { await model.stopRecording() }
        while model.session != nil { await Task.yield() }
        #expect(asked.isVisible == asks)
        if how == "asked" {
            try await wait("the files") { files.fileExists(atPath: recording.finalAudioURL.path) && !files.fileExists(atPath: recording.partialAudioURL.path) }
            try await Task.sleep(for: .milliseconds(200))
            #expect(asked.isVisible && model.saving.contains(recording.id))
            #expect(try inLibrary(of: recording).isEmpty)
        }
        if asks { try answer(asked, named: "Weekly sync") }
        await stopping.value
        model.debugShow(.hidden)
        let saved = try #require(model.store.recordings.first { $0.startedAt == recording.startedAt })
        defer { try? files.removeItem(at: saved.folder) }
        #expect(saved.title == "Weekly sync" && !saved.isUnsaved && panel("Weekly sync") == nil)
        #expect(try inLibrary(of: recording) == ["\(recording.folder.lastPathComponent)(Weekly sync)": finished])
    }

    /// Saved with a name in the call's last moment: it isn't asked about again.
    @Test func savedJustBeforeTheEnd() async throws {
        let (model, recording) = try goingOn("Last moment", for: 4)
        model.debugRecord(recording, savingEvery: 3)
        try await wait("the panel") { panel("Last moment") != nil }
        UserDefaults.standard.setVolatileDomain([CallNamePrompts.key: true, PartSaver.key: 0], forName: UserDefaults.argumentDomain)
        try answer(try #require(panel("Last moment")), named: "Planning")
        await model.stopRecording()
        let saved = try #require(model.store.recordings.first { $0.startedAt == recording.startedAt })
        defer { try? files.removeItem(at: saved.folder) }
        #expect(saved.title == "Planning")
        #expect(try inLibrary(of: recording) == ["\(recording.folder.lastPathComponent)(Planning)": finished])
    }

    /// Switched off in the menu, or put off with Esc, after a name was typed: the question after the call begins with it.
    @Test(arguments: ["off", "Esc"]) func aNameTypedBeforeIsAskedAboutAtTheEnd(how: String) async throws {
        let (model, recording) = try goingOn("Put off \(how)", for: 4)
        model.debugRecord(recording, savingEvery: 3)
        try await wait("the panel") { panel(recording.title) != nil }
        let asked = try type("Weekly sync", in: recording.title)
        if how == "off" { model.session?.saver?.minutes = 0 } else { asked.cancelOperation(nil) }
        #expect(!asked.isVisible)
        UserDefaults.standard.setVolatileDomain([CallNamePrompts.key: true, PartSaver.key: 0], forName: UserDefaults.argumentDomain)
        let stopping = Task { await model.stopRecording() }
        try await wait("the question after the call") { panel("Weekly sync") != nil }
        try answer(try #require(panel("Weekly sync")), named: "Weekly sync")
        await stopping.value
        let saved = try #require(model.store.recordings.first { $0.startedAt == recording.startedAt })
        defer { try? files.removeItem(at: saved.folder) }
        #expect(saved.title == "Weekly sync")
    }

    /// Switched off in the pill's menu, the question goes; on again, it comes back. Settings stay.
    @Test func theIntervalIsForThisCall() async throws {
        let (model, recording) = try goingOn("Switched", for: 4)
        model.debugRecord(recording)
        let saver = try #require(model.session?.saver)
        saver.minutes = 3
        try await wait("the panel") { panel("Switched") != nil }
        saver.minutes = 0
        #expect(panel("Switched") == nil)
        await saver.finished()
        #expect(!saver.isDeclined)
        saver.minutes = 3
        try await wait("the panel again") { panel("Switched") != nil }
        #expect(UserDefaults.standard.integer(forKey: PartSaver.key) == 0)
        await model.stopRecording()
        if let saved = model.store.current(recording.id) { try? files.removeItem(at: saved.folder) }
    }

    /// The library takes nothing for a while: the recording goes on, and all of it gets there later.
    @Test func aFailedPartComesWithTheNext() async throws {
        let (model, recording) = try goingOn("Retried", for: 7)
        defer { model.store.remove(recording) }
        model.store.saveDuringCall(recording.id)
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: RecordingStore.root.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: RecordingStore.root.path) }
        await #expect(throws: (any Error).self) { _ = try await model.store.addPart(of: recording.id, from: ADTSPlace(), 0...180) }
        #expect(model.store.current(recording.id)?.parts?.files == [])
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: RecordingStore.root.path)
        _ = try await model.store.addPart(of: recording.id, from: ADTSPlace(), 0...360)
        let name = "\(recording.folder.lastPathComponent)(Retried)"
        defer { try? files.removeItem(at: RecordingStore.root.appending(path: name)) }
        #expect(try inLibrary(of: recording) == [name: ["part-001 (0-6 min).m4a"]])
    }

    /// The finished call can't be put in the library: the parts stay, and go once it can.
    @Test func thePartsStayUntilTheWholeCallIsThere() async throws {
        let (model, recording) = try goingOn("Kept", for: 4)
        model.debugRecord(recording, savingEvery: 3)
        try await wait("the panel") { panel("Kept") != nil }
        try answer(try #require(panel("Kept")), named: "Kept")
        let name = "\(recording.folder.lastPathComponent)(Kept)", folder = RecordingStore.root.appending(path: name)
        try await wait("the part") { try inLibrary(of: recording) == [name: ["part-001 (0-3 min).m4a"]] }
        try files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        await model.stopRecording()
        #expect(try inLibrary(of: recording) == [name: ["part-001 (0-3 min).m4a"]])
        let waiting = try #require(model.store.current(recording.id))
        #expect(waiting.isUnsaved && files.fileExists(atPath: waiting.finalAudioURL.path))

        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        model.saveAgain(waiting)
        await model.savingWaiting?.value
        let saved = try #require(model.store.current(recording.id))
        defer { try? files.removeItem(at: saved.folder) }
        #expect(saved.id == name && !saved.isUnsaved)
        #expect(try inLibrary(of: recording) == [name: finished])
    }

    /// Where a crash may come: with parts there, before the folder is made, and halfway through the finished call's move.
    @Test(arguments: ["parts", "no folder", "half moved"]) func launchFinishesACallSavedWhileItWentOn(crash: String) async throws {
        let (model, recording) = try goingOn("Crashed", for: 4)
        model.store.saveDuringCall(recording.id)
        let name = "\(recording.folder.lastPathComponent)(Crashed)", folder = RecordingStore.root.appending(path: name)
        if crash != "no folder" { _ = try await model.store.addPart(of: recording.id, from: ADTSPlace(), 0...180) }
        if crash == "half moved" {
            let done = await model.store.finalize(recording)
            try files.copyItem(at: done.finalAudioURL, to: folder.appending(path: "audio.m4a"))
            try Data([1]).write(to: folder.appending(path: ".reprise-move-\(UUID())"))
        }
        try Data([1]).write(to: RecordingStore.root.appending(path: "watched"))
        defer { try? files.removeItem(at: RecordingStore.root.appending(path: "watched")) }

        let relaunched = RecordingStore()
        #expect(relaunched.current(recording.id)?.parts?.folder == name) // written, not only known
        await model.store.reload().value
        model.recover()
        await model.savingWaiting?.value
        let saved = try #require(model.store.current(recording.id))
        defer { try? files.removeItem(at: saved.folder) }
        #expect(saved.id == name && saved.title == "Crashed")
        #expect(try inLibrary(of: recording) == [name: finished])
        #expect(abs(try await AVURLAsset(url: saved.finalAudioURL).load(.duration).seconds - 246) < 0.1)
        #expect(!files.fileExists(atPath: recording.folder.path))
    }

    /// Files that aren't Reprise's parts are left alone, and another call is never written over.
    @Test(arguments: [false, true]) func nothingElseIsTouched(anotherCall: Bool) async throws {
        let (model, recording) = try goingOn("Shared", for: 4)
        model.store.saveDuringCall(recording.id)
        _ = try await model.store.addPart(of: recording.id, from: ADTSPlace(), 0...180)
        let name = "\(recording.folder.lastPathComponent)(Shared)", folder = RecordingStore.root.appending(path: name)
        defer { try? files.removeItem(at: folder) }
        try Data([7]).write(to: folder.appending(path: "part-notes.txt"))
        if anotherCall {
            try Data(#"{"startedAt": "2001-01-01T00:00:00Z"}"#.utf8).write(to: folder.appending(path: "recording.json"))
            try Data([8]).write(to: folder.appending(path: "audio.m4a"))
        }
        let saved = try await model.store.moveToLibrary(await model.store.finalize(recording))
        defer { try? files.removeItem(at: saved.folder) }
        #expect(try Data(contentsOf: folder.appending(path: "part-notes.txt")) == Data([7]))
        if anotherCall {
            #expect(saved.id == "\(name) 2")
            #expect(try Data(contentsOf: folder.appending(path: "audio.m4a")) == Data([8]))
        } else {
            #expect(try inLibrary(of: recording) == [name: finished.union(["part-notes.txt"])])
        }
    }

    /// The parts are in the library before this one: the call goes to the new one, and they go.
    @Test func theLibraryChangedMeanwhile() async throws {
        let (model, recording) = try goingOn("Elsewhere", for: 4)
        model.store.saveDuringCall(recording.id)
        _ = try await model.store.addPart(of: recording.id, from: ADTSPlace(), 0...180)
        let old = files.temporaryDirectory.appending(path: "reprise-old-\(UUID())", directoryHint: .isDirectory)
        defer { try? files.removeItem(at: old) }
        try files.createDirectory(at: old, withIntermediateDirectories: false)
        let name = "\(recording.folder.lastPathComponent)(Elsewhere)"
        try files.moveItem(at: RecordingStore.root.appending(path: name), to: old.appending(path: name))
        let json = recording.folder.appending(path: "recording.json")
        var written = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        written["parts"] = ["folder": name, "library": old.path, "files": ["part-001 (0-3 min).m4a"]] as [String: Any]
        try JSONSerialization.data(withJSONObject: written).write(to: json)
        await model.store.reload().value

        let saved = try await model.store.moveToLibrary(await model.store.finalize(try #require(model.store.current(recording.id))))
        defer { try? files.removeItem(at: saved.folder) }
        #expect(try saved.id == name && inLibrary(of: recording) == [name: finished])
        #expect(try files.contentsOfDirectory(atPath: old.path).isEmpty)
    }
}
