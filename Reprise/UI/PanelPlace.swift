import AppKit

/// Where a panel shows when it isn't where the user dragged it.
nonisolated enum PanelSpot {
    /// Centered under the menu bar.
    case top
    /// In the top right corner.
    case corner

    /// A connected screen, as AppKit has it: y goes up from the main one's bottom.
    struct Screen {
        let id: Display.ID
        let frame: CGRect
        let visibleFrame: CGRect
    }

    /// The screen to show on: the call's, otherwise the one with the pointer.
    static func screen(call: Display.ID?, mouse: CGPoint, among screens: [Screen]) -> Screen? {
        screens.first { $0.id == call }
            ?? screens.first { NSMouseInRect(mouse, $0.frame, false) } // the pointer at the very top, in the menu bar, counts too
            ?? screens.first
    }

    /// The remembered spot if it's still on a screen, otherwise this one on `screen`.
    func origin(saved: CGPoint?, size: CGSize, on screen: Screen, among screens: [Screen]) -> CGPoint {
        if let saved, screens.contains(where: { $0.visibleFrame.intersects(core(of: CGRect(origin: saved, size: size))) }) { return saved }
        let visible = screen.visibleFrame
        return switch self {
        case .top: CGPoint(x: (screen.frame.midX - size.width / 2).rounded(), y: (visible.maxY - size.height).rounded())
        case .corner: CGPoint(x: (visible.maxX - size.width - 12).rounded(), y: (visible.maxY - size.height - 12).rounded())
        }
    }

    /// The part to have on a screen, or the panel is as good as gone: the pill at its smallest, not
    /// the clear panel around it, or the middle of the other one.
    private func core(of panel: CGRect) -> CGRect {
        switch self {
        case .top: CGRect(x: panel.midX - 50, y: panel.maxY - 40, width: 100, height: 32)
        case .corner: panel.insetBy(dx: panel.width / 4, dy: panel.height / 4)
        }
    }
}

/// Puts a panel on the screen in use, or where the user dragged it, and remembers that spot.
/// The screen is picked once, and kept until it's picked anew or disconnected: a display connected
/// meanwhile doesn't take the panel, even if the user's spot is on it.
final class PanelPlace {
    private let key: String
    private let spot: PanelSpot
    private let call: () -> MeetingApp?
    private var display: Display.ID?
    /// The panel goes to the user's spot, if there is one. Not once its screen was gone.
    private var usesSaved = true
    /// Where Reprise itself last put the panel. `setFrameOrigin` posts `didMove` too, and
    /// remembering those spots would pin the panel there after a display change.
    private var placed = CGPoint.zero
    /// The screens then. Once they change, macOS moves windows by itself, before it says so.
    private var frames: [CGRect] = []

    /// `key`: the setting that keeps the user's spot. `call`: the app of the call the panel is about.
    init(key: String, spot: PanelSpot, call: @escaping () -> MeetingApp?) {
        (self.key, self.spot, self.call) = (key, spot, call)
    }

    func pickScreen() {
        display = Self.screenInUse(call())
        usesSaved = true
    }

    /// Takes the windows' bounds as they are now: no permission, and nothing to wait for.
    private static func screenInUse(_ app: MeetingApp?) -> Display.ID? {
        #if DEBUG
        if DebugSnapshots.isRunning { return CGMainDisplayID() } // the studio films that one
        #endif
        let displays = Displays.connected()
        let shows = displays.count > 1 ? app.flatMap { Displays.showingCall(in: $0, among: displays) } : nil
        return PanelSpot.screen(call: shows, mouse: NSEvent.mouseLocation, among: screens)?.id
    }

    func put(_ panel: NSPanel) {
        guard let origin = origin(for: panel.frame.size) else { return }
        placed = origin
        frames = NSScreen.screens.map(\.frame)
        panel.setFrameOrigin(origin)
    }

    func origin(for size: CGSize) -> CGPoint? {
        let screens = Self.screens
        if !screens.contains(where: { $0.id == display }) { display = Self.screenInUse(call()) }
        guard let screen = screens.first(where: { $0.id == display }) else { return nil }
        let saved = usesSaved ? UserDefaults.standard.string(forKey: key).map(NSPointFromString) : nil
        let origin = spot.origin(saved: saved, size: size, on: screen, among: screens)
        usesSaved = origin == saved
        return origin
    }

    /// For the panel's `windowDidMove`: only a drag picks a spot.
    func moved(_ panel: NSPanel) {
        guard panel.isVisible, panel.frame.origin != placed, NSScreen.screens.map(\.frame) == frames else { return }
        UserDefaults.standard.set(NSStringFromPoint(panel.frame.origin), forKey: key)
        usesSaved = true
    }

    /// Forgets the user's spot.
    func reset(_ panel: NSPanel?) {
        UserDefaults.standard.removeObject(forKey: key)
        pickScreen()
        if let panel { put(panel) }
    }

    private static var screens: [PanelSpot.Screen] {
        NSScreen.screens.compactMap { screen in
            screen.displayID.map { PanelSpot.Screen(id: $0, frame: screen.frame, visibleFrame: screen.visibleFrame) }
        }
    }
}
