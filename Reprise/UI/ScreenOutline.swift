import SwiftUI

/// Lights up the edge of the display that will be recorded once the pill is dropped there. Clicks go
/// through it, and like the pill it's kept out of recordings and screen shares.
///
/// Made for each showing, as `IslandPanel`: nothing stays with the window server between drags.
final class ScreenOutline: NSPanel {
    private static var shown: ScreenOutline?
    private let display: Display.ID

    /// Under the pill being dragged.
    static func show(on display: Display.ID, name: String, under pill: NSPanel) {
        guard shown?.display != display else { return }
        hide()
        guard let screen = NSScreen.screens.first(where: { $0.displayID == display }) else { return }
        let outline = ScreenOutline(display, on: screen, name: name)
        shown = outline
        outline.alphaValue = 0
        outline.order(.below, relativeTo: pill.windowNumber)
        fade(outline, to: 1)
    }

    static func hide() {
        guard let outline = shown else { return }
        shown = nil
        fade(outline, to: 0) { outline.close() }
    }

    /// At once with Reduce Motion.
    private static func fade(_ outline: ScreenOutline, to alpha: CGFloat, then done: @escaping @MainActor () -> Void = {}) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            outline.alphaValue = alpha
            return done()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            outline.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated { done() }
        }
    }

    private init(_ display: Display.ID, on screen: NSScreen, name: String) {
        self.display = display
        super.init(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        isReleasedWhenClosed = false // ARC owns it; close() must not release it again
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        sharingType = .none
        contentView = NSHostingView(rootView: ScreenOutlineView(name: name))
    }

    override var canBecomeKey: Bool { false }
}

struct ScreenOutlineView: View {
    let name: String

    var body: some View {
        ZStack(alignment: .bottom) {
            Rectangle().strokeBorder(.red.opacity(0.5), lineWidth: 10).blur(radius: 8)
            Rectangle().strokeBorder(.red, lineWidth: 4)
            Label("Release to record \(name)", systemImage: "rectangle.inset.filled.badge.record")
                .font(.title3.weight(.medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 18)
                .frame(height: 44)
                .background(.black.opacity(0.7), in: .capsule)
                .padding(.bottom, 120) // over the Dock
        }
        .ignoresSafeArea() // the notch
        .environment(\.colorScheme, .dark)
        .accessibilityHidden(true) // only while the pointer drags
    }
}
