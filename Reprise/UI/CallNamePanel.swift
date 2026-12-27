import OSLog
import SwiftUI

enum CallNameDecision: Equatable {
    case save(String?)
    case discard
    /// Asked during the call: not now. It's asked about once more after it.
    case atTheEnd
}

@Observable final class CallNamePrompts {
    static let key = "askNameAfterCall"

    private var pending: [(title: String, recordingID: Recording.ID, app: MeetingApp?, minutes: Int?, answer: CheckedContinuation<CallNameDecision, Never>)] = []
    private var panel: CallNamePanel?
    /// The recording asked about during its call, while the panel shows.
    @ObservationIgnored private var shownDuringCall: Recording.ID?

    var isPending: Bool { panel != nil || !pending.isEmpty }

    /// `app`: the call's, to ask on the screen it's on. `duringCall`: it goes on, and once it's saved, its
    /// sound is added every so many minutes. That panel doesn't take the keyboard from the app in use.
    func ask(title: String, recordingID: Recording.ID, app: MeetingApp? = nil, duringCall minutes: Int? = nil) async -> CallNameDecision {
        await withCheckedContinuation { answer in
            pending.append((title, recordingID, app, minutes, answer))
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
            guard prompt.minutes == nil else {
                prompt.answer.resume(returning: .atTheEnd)
                continue
            }
            log.notice("Call naming prompt resolved: kept default title \(prompt.title, privacy: .public)")
            DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): kept default title")
            prompt.answer.resume(returning: .save(nil))
        }
    }

    /// Takes back the question asked during the call, if it isn't answered yet.
    func withdraw(_ id: Recording.ID) {
        let waiting = pending.filter { $0.recordingID == id && $0.minutes != nil }
        pending.removeAll { $0.recordingID == id && $0.minutes != nil }
        for prompt in waiting { prompt.answer.resume(returning: .atTheEnd) }
        if shownDuringCall == id { panel?.close() }
    }

    private func showNext() {
        guard panel == nil, !pending.isEmpty else { return }
        let prompt = pending.removeFirst()
        let next = CallNamePanel(title: prompt.title, app: prompt.app, minutes: prompt.minutes) { [weak self] decision in
            switch decision {
            case .discard:
                log.notice("Call naming prompt resolved for \(prompt.recordingID, privacy: .public): discarded")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): discarded")
            case .atTheEnd:
                log.notice("Call naming prompt resolved for \(prompt.recordingID, privacy: .public): at the end")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): at the end")
            case .save(let title?) where !title.isEmpty && title != prompt.title:
                log.notice("Call naming prompt resolved: entered title \(title, privacy: .public) for default \(prompt.title, privacy: .public)")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): renamed")
            case .save:
                log.notice("Call naming prompt resolved: kept default title \(prompt.title, privacy: .public)")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): kept default title")
            }
            prompt.answer.resume(returning: decision)
            self?.panel = nil
            self?.shownDuringCall = nil
            self?.showNext()
        }
        panel = next
        shownDuringCall = prompt.minutes == nil ? nil : prompt.recordingID
        next.present()
        log.notice("Call naming prompt shown with default title \(prompt.title, privacy: .public)")
        DebugLog.shared.write("naming", "Call naming prompt shown for \(prompt.recordingID)")
    }
}

/// In the corner of the screen with the call. Drag it anywhere but by its field and buttons; the
/// spot is remembered.
private final class CallNamePanel: NSPanel, NSWindowDelegate {
    private let place: PanelPlace
    private var answer: ((CallNameDecision) -> Void)?
    private let isDuringCall: Bool

    init(title: String, app: MeetingApp?, minutes: Int?, answer: @escaping (CallNameDecision) -> Void) {
        self.answer = answer
        isDuringCall = minutes != nil
        place = PanelPlace(key: "callNameOrigin", spot: .corner) { app }
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = isDuringCall
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        sharingType = .none
        self.title = String(localized: "Save this call?")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        contentView = CallNameHost(rootView: CallNameView(title: title, minutes: minutes) { [weak self] in
            self?.place.reset(self)
        } submit: { [weak self] decision in
            self?.finish(with: decision)
        })
        delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }

    override var canBecomeKey: Bool { true }

    func present() {
        if let contentView { setContentSize(contentView.fittingSize) }
        place.put(self)
        // During the call someone may be typing in it, or in another app: a click in the field takes the keyboard.
        if isDuringCall { orderFrontRegardless() } else { makeKeyAndOrderFront(nil) }
    }

    @objc private func screensChanged() { place.put(self) }

    func windowDidMove(_ notification: Notification) { place.moved(self) }

    func windowDidBecomeKey(_ notification: Notification) {
        (initialFirstResponder as? NSTextField)?.selectText(nil)
    }

    func windowWillClose(_ notification: Notification) {
        let complete = answer
        answer = nil
        complete?(isDuringCall ? .atTheEnd : .save(nil))
    }

    override func cancelOperation(_ sender: Any?) { close() }

    private func finish(with decision: CallNameDecision) {
        let complete = answer
        answer = nil
        close()
        complete?(decision)
    }
}

/// A click on a button counts at once, while another app has the keyboard.
private final class CallNameHost: NSHostingView<CallNameView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct CallNameView: View {
    @State private var title: String
    /// Asked during the call: how often its sound is added once it's saved.
    let minutes: Int?
    let resetPosition: () -> Void
    let submit: (CallNameDecision) -> Void

    init(title: String, minutes: Int?, resetPosition: @escaping () -> Void, submit: @escaping (CallNameDecision) -> Void) {
        _title = State(initialValue: title)
        self.minutes = minutes
        self.resetPosition = resetPosition
        self.submit = submit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(minutes == nil ? "Save this call?" : "Save this call now?").font(.headline).allowsHitTesting(false)
            CallNameField(title: $title, submit: save)
            Text(minutes == nil ? "Enter to save · Esc to save with the default title" : "Enter to save · Esc to save at the end")
                .font(.caption)
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
            Group {
                if let minutes {
                    Text("The recording goes on. Reprise puts the sound so far in the library folder and adds what's new every \(minutes) min.")
                } else {
                    Text("Reprise keeps the last 5 calls you don't save, outside the library folder.")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .allowsHitTesting(false)
            HStack {
                Spacer()
                if minutes == nil {
                    Button("Don't Save") { submit(.discard) }
                } else {
                    Button("Save at the End") { submit(.atTheEnd) }
                }
                Button("Save") { save(title) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(16)
        .frame(width: 320)
        // Behind the content, not around it: a drag in the field selects text. The texts let clicks through to it.
        .background {
            Color.clear
                .contentShape(.rect)
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)
                .contextMenu { Button("Move Back to the Corner", systemImage: "arrow.up.right", action: resetPosition) }
        }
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
