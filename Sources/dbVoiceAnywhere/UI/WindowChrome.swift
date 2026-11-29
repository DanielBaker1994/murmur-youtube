import AppKit
import SwiftUI

/// Removes a window's title bar the way Ghostty's `macos-titlebar-style = hidden` does: no
/// title, no traffic lights, content running to the top edge, and the rounded corners and
/// resizing of a normal window kept.
///
/// The window stays `.titled` on purpose. Dropping that style removes the rounded corners
/// and the system shadow, and a borderless window can't become key, so its text fields
/// would stop taking input. Instead the title bar is made transparent, its contents are
/// hidden, and the content view is extended underneath it.
///
/// Without the buttons, the window is closed with Escape or ⌘W and moved by dragging any
/// empty part of the panel.
private struct HiddenTitleBarAccessor: NSViewRepresentable {
    /// Receives the height the hidden title bar still reserves at the top of the window.
    let onInset: @MainActor (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView { Probe(onInset: onInset) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    /// Configures the window as soon as SwiftUI places this view in one. SwiftUI can hand
    /// the content to a fresh window each time a scene reopens, so it runs on every move.
    private final class Probe: NSView {
        /// Removed when the view leaves its window, which AppKit reports through
        /// `viewDidMoveToWindow` with `window == nil`.
        private var escapeMonitor: Any?
        private let onInset: @MainActor (CGFloat) -> Void

        init(onInset: @escaping @MainActor (CGFloat) -> Void) {
            self.onInset = onInset
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("not used from a nib") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
            escapeMonitor = nil
            guard let window else { return }

            window.styleMask.insert(.fullSizeContentView)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            // The Settings scene gives its window a preferences toolbar, which draws an
            // opaque band across the top even with the title bar hidden.
            window.toolbar = nil
            window.titlebarSeparatorStyle = .none
            window.isMovableByWindowBackground = true
            for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                window.standardWindowButton(button)?.isHidden = true
            }

            // Read after this pass, once AppKit has laid the window out with the new style.
            // SwiftUI's own geometry reports zero for this inset, so AppKit is the source.
            DispatchQueue.main.async { [weak window, onInset] in
                onInset(window?.contentView?.safeAreaInsets.top ?? 0)
            }

            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak window] event in
                guard let window, event.window === window,
                      event.keyCode == Self.escapeKeyCode,
                      event.modifierFlags.isDisjoint(with: [.command, .option, .control, .shift])
                else { return event }
                // In a field with something typed in it, the first Escape only leaves the
                // field, so a half-written search or entry isn't lost to a stray keypress;
                // the next one closes. An empty field — the search box takes focus as the
                // window opens — doesn't hold the window open.
                if let editor = window.firstResponder as? NSTextView, !editor.string.isEmpty {
                    window.makeFirstResponder(nil)
                    return nil
                }
                // `close()`, not `performClose(_:)`: the latter simulates a click on the
                // close button, which is hidden, so it would only beep.
                window.close()
                return nil
            }
        }

        private static let escapeKeyCode: UInt16 = 53
    }
}

extension View {
    /// Hides the window's title bar, Ghostty-style. See `HiddenTitleBarAccessor`.
    func hiddenTitleBar() -> some View {
        modifier(CollapseTitleBarInset())
            // SwiftUI draws its own toolbar backdrop over the top of the window, separately
            // from AppKit's title bar, and puts it back after the window is configured.
            .toolbar(removing: .title)
            .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    }
}

/// Pulls content up into the space the hidden title bar still reserves.
///
/// AppKit keeps reporting the title bar's height as a top safe-area inset after it's
/// hidden, and SwiftUI sizes the window as content *plus* that inset. `ignoresSafeArea`
/// alone moves the content up but leaves the window that much too tall, as an empty band
/// along the bottom; resizing the window from AppKit doesn't stick, because SwiftUI puts
/// the size back. Shrinking the content's own height by the inset instead makes SwiftUI's
/// arithmetic come out to exactly the content. Backgrounds that ignore the safe area still
/// paint the full window.
private struct CollapseTitleBarInset: ViewModifier {
    @State private var inset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .padding(.top, -inset)
            .background(HiddenTitleBarAccessor { inset = $0 })
    }
}
