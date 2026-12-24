import AppKit

/// A display the screen can be recorded from.
nonisolated struct Display: Identifiable, Hashable, Sendable {
    let id: CGDirectDisplayID
    /// The same once the display is connected again, which `id` may not be.
    let uuid: String
    let name: String
    /// As the window server has it: y goes down from the main display's top.
    let frame: CGRect
}

nonisolated extension Display {
    init(id: CGDirectDisplayID, name: String = "") {
        let uuid = CGDisplayCreateUUIDFromDisplayID(id).map { CFUUIDCreateString(nil, $0.takeRetainedValue()) as String }
        self.init(id: id, uuid: uuid ?? "\(id)", name: name, frame: CGDisplayBounds(id))
    }

    enum Choice: Equatable {
        /// The setting: a display's UUID, or nil for the one that shows the call. That one too while
        /// the display set isn't connected.
        case setting(String?)
        /// Picked for the recording going on: this one or none, never a screen that wasn't meant.
        case only(ID)
    }

    struct Pick: Equatable {
        let id: ID
        let automatic: Bool
    }

    /// The display to record. `call`: the one that shows the call, if there is one.
    static func pick(_ choice: Choice, call: ID?, main: ID, among displays: [Display]) -> Pick? {
        switch choice {
        case .only(let id):
            return displays.contains { $0.id == id } ? Pick(id: id, automatic: false) : nil
        case .setting(let uuid):
            if let uuid, let set = displays.first(where: { $0.uuid == uuid }) { return Pick(id: set.id, automatic: false) }
            let id = [call, main].compactMap(\.self).first { id in displays.contains { $0.id == id } } ?? displays.first?.id
            return id.map { Pick(id: $0, automatic: true) }
        }
    }

    /// The display under the window of the call's tab, or under the call app's largest window.
    static func showingCall(in windows: [(title: String?, frame: CGRect)], tabTitle: String?, among displays: [Display]) -> ID? {
        let area = { (rect: CGRect) in rect.isNull ? 0 : rect.width * rect.height }
        // A browser's window is titled after its tab in front: the call's, when it's on.
        let window = windows.first { window in tabTitle.map { !$0.isEmpty && window.title?.contains($0) == true } == true }
            ?? windows.max { area($0.frame) < area($1.frame) }
        return window.flatMap { window in
            displays.max { area($0.frame.intersection(window.frame)) < area($1.frame.intersection(window.frame)) }?.id
        }
    }

    /// What to call each one: its name, and where it stands if another has the same name.
    static func names(of displays: [Display]) -> [ID: String] {
        var names: [ID: String] = [:]
        for (name, same) in Dictionary(grouping: displays, by: \.name) {
            let sorted = same.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }
            switch sorted.count {
            case 1: names[sorted[0].id] = name
            case 2 where sorted[0].frame.maxX <= sorted[1].frame.minX:
                names[sorted[0].id] = String(localized: "\(name) (Left)")
                names[sorted[1].id] = String(localized: "\(name) (Right)")
            case 2:
                let (top, bottom) = sorted[0].frame.minY < sorted[1].frame.minY ? (sorted[0], sorted[1]) : (sorted[1], sorted[0])
                names[top.id] = String(localized: "\(name) (Top)")
                names[bottom.id] = String(localized: "\(name) (Bottom)")
            default: // from the left
                for (number, display) in sorted.enumerated() { names[display.id] = "\(name) (\(number + 1))" }
            }
        }
        return names
    }
}

/// The displays connected now. macOS says when they change: nothing is polled.
@Observable final class Displays {
    var all = Displays.connected()
    /// The display that showed the call when `findCall` last looked.
    var call: Display.ID?

    var names: [Display.ID: String] { Display.names(of: all) }

    init() {
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                let now = Displays.connected()
                if let self, self.all != now { self.all = now } // it's also sent when the Dock moves
            }
        }
    }

    static func connected() -> [Display] {
        NSScreen.screens.compactMap { screen in
            screen.displayID.map { Display(id: $0, name: screen.localizedName) }
        }
    }

    /// Looked up as a list of the displays shows, to mark the call's.
    func findCall(in app: MeetingApp?) {
        guard all.count > 1 else { return }
        call = app.flatMap { Self.showingCall(in: $0, among: all) }
    }

    /// The display that shows the app's call. Windows have no titles without the Screen Recording
    /// permission: it's the app's largest window then.
    static func showingCall(in app: MeetingApp, among displays: [Display]) -> Display.ID? {
        let windows = app.windows().map { (title: $0[kCGWindowName as String] as? String,
                                           frame: ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } ?? .null) }
        return Display.showingCall(in: windows, tabTitle: app.isBrowser ? app.page : nil, among: displays)
    }
}

extension NSScreen {
    var displayID: Display.ID? { deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID }
}
