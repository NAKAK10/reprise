import OSLog
import SwiftUI

enum CallNameDecision: Equatable {
    case save(String?)
    case discard
}

@Observable final class CallNamePrompts {
    static let key = "askNameAfterCall"

    private var pending: [(title: String, recordingID: Recording.ID, answer: CheckedContinuation<CallNameDecision, Never>)] = []
    private var panel: CallNamePanel?

    var isPending: Bool { panel != nil || !pending.isEmpty }

    func ask(title: String, recordingID: Recording.ID) async -> CallNameDecision {
        await withCheckedContinuation { answer in
            pending.append((title, recordingID, answer))
            log.notice("Call naming prompt queued for default title \(title, privacy: .public)")
            DebugLog.shared.write("naming", "Call naming prompt queued for \(recordingID)")
            showNext()
        }
    }

    func keepDefaults() {
        let queued = pending
        pending.removeAll()
        panel?.close()
        for prompt in queued {
            log.notice("Call naming prompt resolved: kept default title \(prompt.title, privacy: .public)")
            DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): kept default title")
            prompt.answer.resume(returning: .save(nil))
        }
    }

    private func showNext() {
        guard panel == nil, !pending.isEmpty else { return }
        let prompt = pending.removeFirst()
        let next = CallNamePanel(title: prompt.title) { [weak self] decision in
            switch decision {
            case .discard:
                log.notice("Call naming prompt resolved for \(prompt.recordingID, privacy: .public): discarded")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): discarded")
            case .save(let title?) where !title.isEmpty && title != prompt.title:
                log.notice("Call naming prompt resolved: entered title \(title, privacy: .public) for default \(prompt.title, privacy: .public)")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): renamed")
            case .save:
                log.notice("Call naming prompt resolved: kept default title \(prompt.title, privacy: .public)")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): kept default title")
            }
            prompt.answer.resume(returning: decision)
            self?.panel = nil
            self?.showNext()
        }
        panel = next
        next.present()
        log.notice("Call naming prompt shown with default title \(prompt.title, privacy: .public)")
        DebugLog.shared.write("naming", "Call naming prompt shown for \(prompt.recordingID)")
    }
}

private final class CallNamePanel: NSPanel, NSWindowDelegate {
    private var answer: ((CallNameDecision) -> Void)?

    init(title: String, answer: @escaping (CallNameDecision) -> Void) {
        self.answer = answer
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        sharingType = .none
        self.title = String(localized: "Save this call?")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        contentView = NSHostingView(rootView: CallNameView(title: title) { [weak self] decision in
            self?.finish(with: decision)
        })
        delegate = self
    }

    override var canBecomeKey: Bool { true }

    func present() {
        if let contentView { setContentSize(contentView.fittingSize) }
        if let screen = NSScreen.screens.first {
            let bounds = screen.visibleFrame
            setFrameOrigin(NSPoint(x: bounds.maxX - frame.width - 12, y: bounds.maxY - frame.height - 12))
        }
        makeKeyAndOrderFront(nil)
    }

    func windowDidBecomeKey(_ notification: Notification) {
        (initialFirstResponder as? NSTextField)?.selectText(nil)
    }

    func windowWillClose(_ notification: Notification) {
        let complete = answer
        answer = nil
        complete?(.save(nil))
    }

    override func cancelOperation(_ sender: Any?) { close() }

    private func finish(with decision: CallNameDecision) {
        let complete = answer
        answer = nil
        close()
        complete?(decision)
    }
}

private struct CallNameView: View {
    @State private var title: String
    let submit: (CallNameDecision) -> Void

    init(title: String, submit: @escaping (CallNameDecision) -> Void) {
        _title = State(initialValue: title)
        self.submit = submit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Save this call?").font(.headline)
            CallNameField(title: $title, submit: save)
            Text("Enter to save · Esc to save with the default title")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Reprise keeps the last 5 calls you don't save, outside the library folder.")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Don't Save") { submit(.discard) }
                Button("Save") { save(title) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private func save(_ title: String) {
        submit(.save(title.trimmingCharacters(in: .whitespacesAndNewlines)))
    }
}

/// AppKit's field editor selects the current title as soon as the panel becomes key.
private struct CallNameField: NSViewRepresentable {
    @Binding var title: String
    let submit: (String) -> Void

    func makeNSView(context: Context) -> Field {
        let field = Field(string: title)
        field.setAccessibilityLabel(String(localized: "Name this call"))
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(title: $title, submit: submit) }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.initialFirstResponder = self
            if window?.isKeyWindow == true { selectText(nil) }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        @Binding var title: String
        let submit: (String) -> Void

        init(title: Binding<String>, submit: @escaping (String) -> Void) {
            _title = title
            self.submit = submit
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            title = field.currentEditor()?.string ?? field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)): submit(textView.string)
            case #selector(NSResponder.cancelOperation(_:)): control.window?.close()
            default: return false
            }
            return true
        }
    }
}
