import AppKit
import Testing
@testable import Reprise

@MainActor struct CallNamePromptTests {
    @Test(.timeLimit(.minutes(1))) func selectsTheTitleAndPromptsInOrder() async throws {
        let prompts = CallNamePrompts()
        defer { prompts.keepDefaults() }
        let first = Task { await prompts.ask(title: "Zoom call", recordingID: "first") }
        while !prompts.isPending {
            try Task.checkCancellation()
            await Task.yield()
        }
        let second = Task { await prompts.ask(title: "Calendar event", recordingID: "second") }
        let panel = try #require(NSApp.keyWindow as? NSPanel)
        let field = try #require(panel.initialFirstResponder as? NSTextField)
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(editor.string == "Zoom call")
        #expect(editor.selectedRange() == NSRange(location: 0, length: editor.string.utf16.count))

        editor.string = " Weekly sync "
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        #expect(await first.value == "Weekly sync")

        while !prompts.isPending {
            try Task.checkCancellation()
            await Task.yield()
        }
        let next = try #require(NSApp.keyWindow as? NSPanel)
        #expect((next.initialFirstResponder as? NSTextField)?.stringValue == "Calendar event")
        next.cancelOperation(nil)
        #expect(await second.value == nil)
    }
}
