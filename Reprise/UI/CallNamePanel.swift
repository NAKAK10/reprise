import OSLog
import SwiftUI

@Observable final class CallNamePrompts {
    static let key = "askNameAfterCall"

    private var pending: [(title: String, recordingID: Recording.ID, answer: CheckedContinuation<String?, Never>)] = []
    private var panel: CallNamePanel?

    var isPending: Bool { panel != nil || !pending.isEmpty }

    func ask(title: String, recordingID: Recording.ID) async -> String? {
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
            prompt.answer.resume(returning: nil)
        }
    }

    private func showNext() {
        guard panel == nil, !pending.isEmpty else { return }
        let prompt = pending.removeFirst()
        let next = CallNamePanel(title: prompt.title) { [weak self] title in
            if let title, !title.isEmpty, title != prompt.title {
                log.notice("Call naming prompt resolved: entered title \(title, privacy: .public) for default \(prompt.title, privacy: .public)")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): renamed")
            } else {
                log.notice("Call naming prompt resolved: kept default title \(prompt.title, privacy: .public)")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): kept default title")
            }
            prompt.answer.resume(returning: title)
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
    private var answer: ((String?) -> Void)?

    init(title: String, answer: @escaping (String?) -> Void) {
        self.answer = answer
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = false
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        sharingType = .none
        self.title = String(localized: "Name this call")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        contentView = NSHostingView(rootView: CallNameView(title: title) { [weak self] title in
            self?.finish(with: title)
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
        complete?(nil)
    }

    override func cancelOperation(_ sender: Any?) { close() }

    private func finish(with title: String) {
        let complete = answer
        answer = nil
        close()
        complete?(title.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

private struct CallNameView: View {
    let title: String
    let submit: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Name this call").font(.headline)
            CallNameField(title: title, submit: submit)
            Text("Enter to save · Esc to keep the default")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(width: 320)
    }
}

/// AppKit's field editor selects the current title as soon as the panel becomes key.
private struct CallNameField: NSViewRepresentable {
    let title: String
    let submit: (String) -> Void

    func makeNSView(context: Context) -> Field {
        let field = Field(string: title)
        field.setAccessibilityLabel(String(localized: "Name this call"))
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: Field, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(submit: submit) }

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.initialFirstResponder = self
            if window?.isKeyWindow == true { selectText(nil) }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        let submit: (String) -> Void

        init(submit: @escaping (String) -> Void) { self.submit = submit }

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
