import AppKit
import Testing
@testable import Reprise

/// In the store's suite: its tests show these panels too, and only one has the keyboard.
extension RecordingStoreTests {
    @Test(.timeLimit(.minutes(1))) func selectsTheTitleAndPromptsInOrder() async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let first = Task { await prompts.ask(title: "Zoom call", recordingID: "first") }
        let panel = try await waitForPanel(prompts)
        let second = Task { await prompts.ask(title: "Calendar event", recordingID: "second") }
        let field = try #require(panel.initialFirstResponder as? NSTextField)
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(editor.string == "Zoom call")
        #expect(editor.selectedRange() == NSRange(location: 0, length: editor.string.utf16.count))

        editor.string = " Weekly sync "
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(await first.value == .save("Weekly sync"))

        let next = try await waitForPanel(prompts)
        #expect((next.initialFirstResponder as? NSTextField)?.stringValue == "Calendar event")
        next.cancelOperation(nil)
        #expect(await second.value == .save(nil))
    }

    @Test(.timeLimit(.minutes(1))) func closingTheWindowKeepsTheDefaultTitle() async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let answer = Task { await prompts.ask(title: "Zoom call", recordingID: "closed") }
        let panel = try await waitForPanel(prompts)
        let field = try #require(panel.initialFirstResponder as? NSTextField)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.string = "Edited title"
        panel.performClose(nil)
        try #require(!prompts.isPending)
        #expect(await answer.value == .save(nil))
    }

    /// Asked during the call and not answered: taken back as it ends, and the usual question comes instead.
    @Test(.timeLimit(.minutes(1))) func aQuestionDuringTheCallIsTakenBack() async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let during = Task { await prompts.ask(title: "Zoom call", recordingID: "call", duringCall: 3) }
        while !prompts.isPending { await Task.yield() }
        prompts.withdraw("another")
        #expect(prompts.isPending)
        prompts.withdraw("call")
        #expect(await during.value == .atTheEnd)
        #expect(!prompts.isPending)
        let after = Task { await prompts.ask(title: "Zoom call", recordingID: "call") }
        let panel = try await waitForPanel(prompts)
        prompts.withdraw("call") // not this one
        #expect(prompts.isPending)
        panel.cancelOperation(nil)
        #expect(await after.value == .save(nil))
    }

    /// The call ends while someone types: the panel, its place, the text, the cursor and the keyboard stay.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func theCallEndsWhileTyping(composing: Bool) async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let (during, panel, editor) = try await typing("Weekly sync", in: prompts)
        editor.setSelectedRange(NSRange(location: 2, length: 4))
        if composing { editor.setMarkedText("かいぎ", selectedRange: NSRange(location: 3, length: 0), replacementRange: NSRange(location: 6, length: 0)) }
        let (text, selected, marked, frame) = (editor.string, editor.selectedRange(), editor.markedRange(), panel.frame)
        #expect(editor.hasMarkedText() == composing)

        prompts.callEnded("call", title: "Zoom call")
        #expect(await during.value == .atTheEnd)
        try await Task.sleep(for: .milliseconds(100))
        let after = Task { await prompts.ask(title: "Zoom call", recordingID: "call") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(panel.isVisible && panel.isKeyWindow && panel.firstResponder === editor && panel.frame == frame)
        #expect(editor.string == text && editor.selectedRange() == selected && editor.markedRange() == marked)
        prompts.withdraw("call") // not this one any more
        #expect(panel.isVisible)

        editor.unmarkText()
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(await after.value == .save(text))
        #expect(!prompts.isPending)
    }

    /// Nobody has the keyboard in it: the call's end doesn't take it from another app.
    @Test(.timeLimit(.minutes(1))) func theCallEndsWithoutTheKeyboard() async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let during = Task { await prompts.ask(title: "Zoom call", recordingID: "call", duringCall: 3) }
        while !prompts.isPending { await Task.yield() }
        let panel = try #require(panel("Zoom call")), keyWindow = NSApp.keyWindow
        prompts.callEnded("call", title: "Renamed in the library")
        #expect(await during.value == .atTheEnd)
        let after = Task { await prompts.ask(title: "Renamed in the library", recordingID: "call") }
        try await Task.sleep(for: .milliseconds(100))
        #expect(panel.isVisible && !panel.isKeyWindow && NSApp.keyWindow === keyWindow)
        #expect((panel.initialFirstResponder as? NSTextField)?.stringValue == "Renamed in the library")
        panel.cancelOperation(nil)
        #expect(await after.value == .save(nil))
    }

    /// Before the files are finished, whatever is answered is the answer. Esc keeps the default title.
    @Test(.timeLimit(.minutes(1)), arguments: [true, false]) func answeredBeforeTheFilesAreFinished(saves: Bool) async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let (during, panel, editor) = try await typing("Weekly sync", in: prompts)
        prompts.callEnded("call", title: "Zoom call")
        if saves { editor.doCommand(by: #selector(NSResponder.insertNewline(_:))) } else { panel.cancelOperation(nil) }
        #expect(await during.value == .atTheEnd)
        #expect(!prompts.isPending)
        #expect(await prompts.ask(title: "Zoom call", recordingID: "call") == .save(saves ? "Weekly sync" : nil))
        #expect(!prompts.isPending)
        #expect(prompts.settle("call") == .save(nil)) // given once
    }

    /// Where "Save at the End" was, "Don't Save" does nothing for a moment. Then it does.
    @Test(.timeLimit(.minutes(1))) func aLateClickDiscardsNothing() async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let (during, panel, _) = try await typing("Weekly sync", in: prompts)
        prompts.callEnded("call", title: "Zoom call")
        #expect(await during.value == .atTheEnd)
        try clickBesideSave(panel) // before it's drawn anew
        try await Task.sleep(for: .milliseconds(200))
        try clickBesideSave(panel)
        try await Task.sleep(for: .milliseconds(200))
        #expect(panel.isVisible)
        try await Task.sleep(for: .seconds(1))
        try clickBesideSave(panel)
        while prompts.isPending { try await Task.sleep(for: .milliseconds(10)) }
        #expect(prompts.settle("call") == .discard)
    }

    /// Another call's panel shows: the question that waited is asked once, after the call.
    @Test(.timeLimit(.minutes(1))) func aWaitingQuestionIsAskedOnce() async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let first = Task { await prompts.ask(title: "First", recordingID: "first") }
        let panel = try await waitForPanel(prompts)
        let during = Task { await prompts.ask(title: "Second", recordingID: "second", duringCall: 3) }
        try await Task.sleep(for: .milliseconds(50))
        prompts.callEnded("second", title: "Second")
        #expect(await during.value == .atTheEnd)
        let after = Task { await prompts.ask(title: "Second", recordingID: "second") }
        try await Task.sleep(for: .milliseconds(50))
        panel.cancelOperation(nil)
        #expect(await first.value == .save(nil))
        try #require(self.panel("Second")).cancelOperation(nil)
        #expect(await after.value == .save(nil))
        #expect(!prompts.isPending)
    }

    /// Quitting, or the next call's prompt, before and after the call ended: nobody waits, and what's typed is the name.
    @Test(.timeLimit(.minutes(1)), arguments: ["during", "finishing", "asked"]) func whatIsTypedCountsWhenNobodyIsAsked(when: String) async throws {
        let prompts = CallNamePrompts()
        let (during, _, _) = try await typing("Weekly sync", in: prompts)
        if when != "during" { prompts.callEnded("call", title: "Zoom call") }
        let after = when == "asked" ? Task { await prompts.ask(title: "Zoom call", recordingID: "call") } : nil
        if after != nil { try await Task.sleep(for: .milliseconds(50)) }
        prompts.keepDefaults()
        #expect(!prompts.isPending)
        #expect(await during.value == .atTheEnd)
        if let after { #expect(await after.value == .save("Weekly sync")) } else { #expect(prompts.settle("call") == .save("Weekly sync")) }
        #expect(prompts.settle("call") == .save(nil))
    }

    /// Taken back, or put off with Esc: the next question begins with the name typed. Its Esc still means the default title.
    @Test(.timeLimit(.minutes(1)), arguments: ["taken back", "Esc", "waiting"]) func theNextQuestionBeginsWithWhatWasTyped(how: String) async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let (during, panel, _) = try await typing("Weekly sync", in: prompts)
        if how == "Esc" { panel.cancelOperation(nil) } else { prompts.withdraw("call") }
        #expect(await during.value == .atTheEnd)
        if how == "waiting" { // asked during the call again, behind another panel, until it ends
            let other = Task { await prompts.ask(title: "Other", recordingID: "other") }
            let shown = try await waitForPanel(prompts)
            let again = Task { await prompts.ask(title: "Zoom call", recordingID: "call", duringCall: 3) }
            try await Task.sleep(for: .milliseconds(50))
            prompts.callEnded("call", title: "Zoom call")
            #expect(await again.value == .atTheEnd)
            shown.cancelOperation(nil)
            #expect(await other.value == .save(nil))
        }
        let after = Task { await prompts.ask(title: "Zoom call", recordingID: "call") }
        let next = try await waitForPanel(prompts)
        #expect((next.initialFirstResponder as? NSTextField)?.stringValue == "Weekly sync")
        next.cancelOperation(nil)
        #expect(await after.value == .save(nil))
    }

    /// The panels take the keyboard: what's typed on this Mac during the tests isn't for them.
    static let ignoresKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { _ in nil } != nil

    /// Asked during the call, clicked into, and typed over.
    private func typing(_ text: String, in prompts: CallNamePrompts) async throws -> (Task<CallNameDecision, Never>, NSPanel, NSTextView) {
        #expect(Self.ignoresKeys)
        let during = Task { await prompts.ask(title: "Zoom call", recordingID: "call", duringCall: 3) }
        while !prompts.isPending { await Task.yield() }
        let panel = try #require(panel("Zoom call"))
        panel.makeKey()
        let editor = try #require((panel.initialFirstResponder as? NSTextField)?.currentEditor() as? NSTextView)
        editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        return (during, panel, editor)
    }

    private func panel(_ title: String) -> NSPanel? {
        NSApp.windows.lazy.compactMap { $0 as? NSPanel }.first { $0.isVisible && ($0.initialFirstResponder as? NSTextField)?.stringValue == title }
    }

    private func clickBesideSave(_ panel: NSPanel) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            panel.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: 210, y: 27), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                            windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
    }

    private func waitForPanel(_ prompts: CallNamePrompts) async throws -> NSPanel {
        while !prompts.isPending {
            try Task.checkCancellation()
            await Task.yield()
        }
        return try #require(NSApp.keyWindow as? NSPanel)
    }
}
