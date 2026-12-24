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

    /// The remembered spot if it's still on a screen, otherwise this one on `screen`. `staying`: only
    /// if it's on that one.
    func origin(saved: CGPoint?, size: CGSize, on screen: Screen, among screens: [Screen], staying: Bool = false) -> CGPoint {
        if let saved, !staying || self.screen(of: CGRect(origin: saved, size: size), among: screens)?.id == screen.id, screens.contains(where: { $0.visibleFrame.intersects(core(of: CGRect(origin: saved, size: size))) }) { return saved }
        let visible = screen.visibleFrame
        return switch self {
        case .top: CGPoint(x: (screen.frame.midX - size.width / 2).rounded(), y: (visible.maxY - size.height).rounded())
        case .corner: CGPoint(x: (visible.maxX - size.width - 12).rounded(), y: (visible.maxY - size.height - 12).rounded())
        }
    }

    /// The screen a panel is on: the one under the middle of what's seen of it, or the nearest one if
    /// that's between screens.
    func screen(of panel: CGRect, among screens: [Screen]) -> Screen? {
        let core = core(of: panel), middle = CGPoint(x: core.midX, y: core.midY)
        let distance = { (rect: CGRect) in
            hypot(max(rect.minX - middle.x, 0, middle.x - rect.maxX), max(rect.minY - middle.y, 0, middle.y - rect.maxY))
        }
        return screens.first { $0.frame.contains(middle) } ?? screens.min { distance($0.frame) < distance($1.frame) }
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
    /// The display the panel is on, once it's put there.
    private(set) var display: Display.ID?
    /// Picked anew, the panel goes to the user's spot on any screen. From then on only while that's on
    /// its own: displays moved around may have put the spot on another.
    private var isSettled = false
    /// The panel goes to the user's spot, if there is one. Not once its screen was gone.
    private var usesSaved = true
    /// Where Reprise itself or the user last put the panel. `setFrameOrigin` posts `didMove` too, and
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
        (usesSaved, isSettled) = (true, false)
    }

    /// Takes the panel to this display: to the user's spot if that's on it. It isn't remembered.
    func move(_ panel: NSPanel?, to display: Display.ID) {
        guard display != self.display else { return }
        self.display = display
        (usesSaved, isSettled) = (true, true)
        if let panel { put(panel) }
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
        let origin = spot.origin(saved: saved, size: size, on: screen, among: screens, staying: isSettled)
        usesSaved = origin == saved
        display = spot.screen(of: CGRect(origin: origin, size: size), among: screens)?.id
        isSettled = true
        return origin
    }

    /// For the panel's `windowDidMove`: only a drag picks a spot.
    func moved(_ panel: NSPanel) {
        guard panel.isVisible, panel.frame.origin != placed, NSScreen.screens.map(\.frame) == frames else { return }
        placed = panel.frame.origin
        UserDefaults.standard.set(NSStringFromPoint(placed), forKey: key)
        usesSaved = true
        display = spot.screen(of: panel.frame, among: Self.screens)?.id
    }

    /// Forgets the user's spot. `staying`: the panel goes to its usual one on the same screen.
    func reset(_ panel: NSPanel?, staying: Bool = false) {
        UserDefaults.standard.removeObject(forKey: key)
        if !staying { pickScreen() }
        if let panel { put(panel) }
    }

    private static var screens: [PanelSpot.Screen] {
        NSScreen.screens.compactMap { screen in
            screen.displayID.map { PanelSpot.Screen(id: $0, frame: screen.frame, visibleFrame: screen.visibleFrame) }
        }
    }
}
