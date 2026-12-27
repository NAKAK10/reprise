import AppKit
import Testing
@testable import Reprise

@MainActor @Suite(.serialized) struct CallNamePromptTests {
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

    private func waitForPanel(_ prompts: CallNamePrompts) async throws -> NSPanel {
        while !prompts.isPending {
            try Task.checkCancellation()
            await Task.yield()
        }
        return try #require(NSApp.keyWindow as? NSPanel)
    }
}
