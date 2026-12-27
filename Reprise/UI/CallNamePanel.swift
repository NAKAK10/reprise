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

    private struct Prompt {
        let title: String
        let recordingID: Recording.ID
        let app: MeetingApp?
        /// Asked during the call: how often its sound is added once it's saved.
        var minutes: Int?
        /// The name typed when it was asked before, to go on with.
        var typed: String?
        /// Typing began during the call: when nobody is to be asked any more, what's typed counts.
        var keepsTyped = false
        /// None once the call ended, until its files are finished and `ask` comes for the answer.
        var answer: CheckedContinuation<CallNameDecision, Never>?
    }

    private var pending: [Prompt] = []
    private var panel: CallNamePanel?
    /// What the panel asks, while it shows.
    @ObservationIgnored private var shown: Prompt?
    /// Given after the call ended and before `ask` came for them.
    @ObservationIgnored private var answers: [Recording.ID: CallNameDecision] = [:]
    /// Typed during the call and not saved.
    @ObservationIgnored private var drafts: [Recording.ID: String] = [:]

    var isPending: Bool { panel != nil || !pending.isEmpty }

    /// `app`: the call's, to ask on the screen it's on. `duringCall`: it goes on, and once it's saved, its
    /// sound is added every so many minutes. That panel doesn't take the keyboard from the app in use.
    func ask(title: String, recordingID: Recording.ID, app: MeetingApp? = nil, duringCall minutes: Int? = nil) async -> CallNameDecision {
        if let answer = answers.removeValue(forKey: recordingID) { return answer }
        return await withCheckedContinuation { answer in
            if let shown, shown.recordingID == recordingID, shown.answer == nil { // since the call
                self.shown?.answer = answer
                return
            }
            let typed = drafts.removeValue(forKey: recordingID)
            pending.append(Prompt(title: title, recordingID: recordingID, app: app, minutes: minutes, typed: typed, keepsTyped: typed != nil, answer: answer))
            log.notice("Call naming prompt queued for default title \(title, privacy: .public)")
            DebugLog.shared.write("naming", "Call naming prompt queued for \(recordingID)")
            showNext()
        }
    }

    /// Nobody is to be asked now: the calls keep their titles, or get the names typed since they were asked about during the call.
    func keepDefaults() {
        let queued = pending
        pending.removeAll()
        closeKeepingTyped()
        for prompt in queued {
            guard prompt.minutes == nil else {
                takeBack(prompt)
                continue
            }
            let kept = prompt.typed == nil ? "default title" : "typed title"
            log.notice("Call naming prompt resolved: kept \(kept, privacy: .public) \(prompt.typed ?? prompt.title, privacy: .public)")
            DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): kept \(kept)")
            prompt.answer?.resume(returning: .save(prompt.typed))
        }
    }

    /// Takes back the question asked during the call, if it isn't answered yet. What's typed is kept for the next one.
    func withdraw(_ id: Recording.ID) {
        let waiting = pending.filter { $0.recordingID == id && $0.minutes != nil }
        pending.removeAll { $0.recordingID == id && $0.minutes != nil }
        for prompt in waiting { takeBack(prompt) }
        if let shown, shown.recordingID == id, shown.minutes != nil { panel?.close() }
    }

    /// The call ended, and it's to be asked about: the panel asking during it stays, with all that's typed,
    /// and is the one after it from now on. A question that didn't show yet is taken back, for `ask` to come.
    /// `title`: the call's now.
    func callEnded(_ id: Recording.ID, title: String) {
        guard let panel, let prompt = shown, prompt.recordingID == id, prompt.minutes != nil else { return withdraw(id) }
        shown = Prompt(title: title, recordingID: id, app: prompt.app, keepsTyped: true)
        panel.callEnded(title: panel.typed == prompt.title ? title : nil)
        log.notice("Call naming prompt goes on after the call for \(id, privacy: .public)")
        DebugLog.shared.write("naming", "Call naming prompt goes on after the call for \(id)")
        prompt.answer?.resume(returning: .atTheEnd)
    }

    /// For a call that ended and isn't to be asked about: the answer given since, or the name typed so far, if any.
    func settle(_ id: Recording.ID) -> CallNameDecision {
        if shown?.recordingID == id { closeKeepingTyped() }
        let typed = drafts.removeValue(forKey: id)
        return answers.removeValue(forKey: id) ?? .save(typed)
    }

    private func takeBack(_ prompt: Prompt) {
        drafts[prompt.recordingID] = prompt.typed
        prompt.answer?.resume(returning: .atTheEnd)
    }

    private func closeKeepingTyped() {
        if let shown, shown.minutes == nil, shown.keepsTyped, let typed = panel?.typed, typed != shown.title {
            panel?.finish(with: .save(typed))
        } else {
            panel?.close()
        }
    }

    private func showNext() {
        guard panel == nil, !pending.isEmpty else { return }
        let prompt = pending.removeFirst()
        let next = CallNamePanel(title: prompt.typed ?? prompt.title, app: prompt.app, minutes: prompt.minutes) { [weak self] decision, typed in
            guard let self, let prompt = shown else { return } // as it is now: the call may have ended since
            switch decision {
            case .discard:
                log.notice("Call naming prompt resolved for \(prompt.recordingID, privacy: .public): discarded")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): discarded")
            case .atTheEnd:
                log.notice("Call naming prompt resolved for \(prompt.recordingID, privacy: .public): at the end")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): at the end")
                if typed != prompt.title { drafts[prompt.recordingID] = typed }
            case .save(let title?) where !title.isEmpty && title != prompt.title:
                log.notice("Call naming prompt resolved: entered title \(title, privacy: .public) for default \(prompt.title, privacy: .public)")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): renamed")
            case .save:
                log.notice("Call naming prompt resolved: kept default title \(prompt.title, privacy: .public)")
                DebugLog.shared.write("naming", "Call naming prompt resolved for \(prompt.recordingID): kept default title")
            }
            if let answer = prompt.answer { answer.resume(returning: decision) } else { answers[prompt.recordingID] = decision }
            panel = nil
            shown = nil
            showNext()
        }
        panel = next
        shown = prompt
        next.present()
        log.notice("Call naming prompt shown with default title \(prompt.title, privacy: .public)")
        DebugLog.shared.write("naming", "Call naming prompt shown for \(prompt.recordingID)")
    }
}

/// What the panel asks. It changes as the call ends, under the hands of whoever types in it.
@Observable private final class CallNameForm {
    var title: String
    /// Asked during the call: how often its sound is added once it's saved.
    var minutes: Int?
    /// The same, also once the call ended.
    let askedEvery: Int?
    /// Not for a moment after the call ended: a click meant for "Save at the End" would land there.
    var canDiscard = true

    init(title: String, minutes: Int?) { (self.title, self.minutes, askedEvery) = (title, minutes, minutes) }
}

/// In the corner of the screen with the call. Drag it anywhere but by its field and buttons; the
/// spot is remembered.
private final class CallNamePanel: NSPanel, NSWindowDelegate {
    private let place: PanelPlace
    /// With what's in the field as it closes.
    private var answer: ((CallNameDecision, String?) -> Void)?
    private let form: CallNameForm
    private var isDuringCall: Bool { form.minutes != nil }

    /// What's in the field now, also while an input method composes it. None if it's blank.
    var typed: String? {
        guard let field = initialFirstResponder as? NSTextField else { return nil }
        let text = (field.currentEditor()?.string ?? field.stringValue).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    init(title: String, app: MeetingApp?, minutes: Int?, answer: @escaping (CallNameDecision, String?) -> Void) {
        self.answer = answer
        form = CallNameForm(title: title, minutes: minutes)
        place = PanelPlace(key: "callNameOrigin", spot: .corner) { app }
        super.init(contentRect: .zero, styleMask: [.titled, .closable, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false
        isFloatingPanel = true
        becomesKeyOnlyIfNeeded = minutes != nil
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        sharingType = .none
        self.title = String(localized: "Save this call?")
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        contentView = CallNameHost(rootView: CallNameView(form: form) { [weak self] in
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

    /// Asks as after a call from now on, without touching the keyboard, the field or the panel's place.
    /// `title`: for a field nobody typed in, when the call was renamed meanwhile.
    func callEnded(title: String?) {
        if let title, title != form.title {
            form.title = title
            (initialFirstResponder as? NSTextField)?.stringValue = title
        }
        form.minutes = nil
        form.canDiscard = false
        becomesKeyOnlyIfNeeded = false
        Task { [form] in
            try? await Task.sleep(for: .seconds(1))
            form.canDiscard = true
        }
    }

    @objc private func screensChanged() { place.put(self) }

    func windowDidMove(_ notification: Notification) { place.moved(self) }

    func windowDidBecomeKey(_ notification: Notification) {
        (initialFirstResponder as? NSTextField)?.selectText(nil)
    }

    func windowWillClose(_ notification: Notification) {
        let complete = answer
        answer = nil
        complete?(isDuringCall ? .atTheEnd : .save(nil), typed)
    }

    override func cancelOperation(_ sender: Any?) { close() }

    func finish(with decision: CallNameDecision) {
        guard decision != .atTheEnd || isDuringCall else { return } // clicked just as the call ended
        let (complete, typed) = (answer, typed)
        answer = nil
        close()
        complete?(decision, typed)
    }
}

/// A click on a button counts at once, while another app has the keyboard.
private final class CallNameHost: NSHostingView<CallNameView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private struct CallNameView: View {
    @Bindable var form: CallNameForm
    let resetPosition: () -> Void
    let submit: (CallNameDecision) -> Void

    private var minutes: Int? { form.minutes }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(minutes == nil ? "Save this call?" : "Save this call now?").font(.headline).allowsHitTesting(false)
            CallNameField(title: $form.title, submit: save)
            Text(minutes == nil ? "Enter to save · Esc to save with the default title" : "Enter to save · Esc to save at the end")
                .font(.caption)
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
            ZStack(alignment: .topLeading) {
                if let asked = form.askedEvery { // its room stays as the call ends: nothing moves
                    Text("The recording goes on. Reprise puts the sound so far in the library folder and adds what's new every \(asked) min.")
                        .opacity(minutes == nil ? 0 : 1)
                        .accessibilityHidden(minutes == nil)
                }
                if minutes == nil {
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
                    Button("Don't Save") { submit(.discard) }.disabled(!form.canDiscard)
                } else {
                    Button("Save at the End") { submit(.atTheEnd) }
                }
                Button("Save") { save(form.title) }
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
