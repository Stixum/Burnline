import SwiftUI
import AppKit
import BurnlineCore

extension View {
    /// For a `.windowResizability(.contentSize)` window that can outgrow a
    /// laptop: the window follows the content as before, stops at the height of
    /// the screen it is on, and scrolls from there. The scroll bar shows itself
    /// for a moment when `trigger` changes, since nothing else says there is more.
    ///
    /// The content needs its own height (`.fixedSize` vertically) first.
    func fitsItsScreen(flashingOn trigger: some Equatable) -> some View {
        modifier(FitsItsScreen(trigger: trigger))
    }
}

@MainActor private struct FitsItsScreen<Trigger: Equatable>: ViewModifier {
    let trigger: Trigger
    private static var titleBar: CGFloat {
        NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height
    }
    /// The main screen until the window says which one it is on.
    @State private var visibleHeight = NSScreen.main?.visibleFrame.height

    func body(content: Content) -> some View {
        HugsContent(visibleHeight: visibleHeight, titleBar: Self.titleBar) {
            ScrollView(.vertical) { content }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicatorsFlash(trigger: trigger)
        }
        .background(ScreenReader { visibleHeight = $0 })
    }
}

/// A `ScrollView` takes whatever height it is offered, which would leave a
/// `.contentSize` window with nothing to follow. This one asks it for its
/// content's height and offers it exactly that, or the screen's if smaller.
private struct HugsContent: Layout {
    let visibleHeight: CGFloat?
    let titleBar: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let scroll = subviews.first else { return .zero }
        let ideal = scroll.sizeThatFits(.unspecified)
        return CGSize(width: ideal.width,
                      height: WindowFit.contentHeight(ideal: ideal.height,
                                                      visibleHeight: visibleHeight.map { Double($0) },
                                                      titleBar: titleBar))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// Reports the visible height of the window's screen, now and when the window
/// or the screens change, keeps a window that grew on that screen, and scrolls
/// to whatever takes the keyboard focus.
private struct ScreenReader: NSViewRepresentable {
    let onChange: @MainActor (CGFloat) -> Void

    func makeNSView(context: Context) -> ReaderView { ReaderView(onChange: onChange) }
    func updateNSView(_ view: ReaderView, context: Context) {}

    final class ReaderView: NSView {
        private let onChange: @MainActor (CGFloat) -> Void
        private var lastHeight: CGFloat = 0
        private var focus: NSKeyValueObservation?

        init(onChange: @escaping @MainActor (CGFloat) -> Void) {
            self.onChange = onChange
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("not from a nib") }

        private var visibleFrame: NSRect? { window?.screen?.visibleFrame }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            focus = nil
            guard let window else { return }
            lastHeight = window.frame.height
            center.addObserver(self, selector: #selector(screenChanged),
                               name: NSWindow.didChangeScreenNotification, object: window)
            center.addObserver(self, selector: #selector(screenChanged),
                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
            center.addObserver(self, selector: #selector(windowResized),
                               name: NSWindow.didResizeNotification, object: window)
            focus = window.observe(\.firstResponder) { [weak self] _, _ in
                // Next turn: a text field's editor is not in place yet.
                DispatchQueue.main.async { self?.showFocus() }
            }
            screenChanged()
        }

        /// SwiftUI's `ScrollView` does not follow the keyboard on macOS: Tab went
        /// to a field below the fold, and typing changed it unseen.
        private func showFocus() {
            var responder = window?.firstResponder
            // A focused text field hands over to the window's shared editor.
            if let editor = responder as? NSTextView, editor.isFieldEditor {
                responder = editor.delegate as? NSView
            }
            // Controls only: the scroll view's own content can have the focus
            // too, and showing all of that would jump to the top.
            guard let control = responder as? NSControl, control.window === window else { return }
            control.scrollToVisible(control.bounds.insetBy(dx: 0, dy: -18))
        }

        @objc private func screenChanged() {
            // Next turn: this can arrive while SwiftUI is updating the view.
            DispatchQueue.main.async { [weak self] in
                guard let self, let height = visibleFrame?.height else { return }
                onChange(height)
            }
        }

        @objc private func windowResized() {
            guard let window, let visible = visibleFrame else { return }
            let grew = window.frame.height > lastHeight
            lastHeight = window.frame.height
            guard grew else { return }
            let bottom = WindowFit.bottomEdge(of: window.frame.minY, height: window.frame.height,
                                              visible: visible.minY...visible.maxY)
            if bottom != window.frame.minY {
                window.setFrameOrigin(NSPoint(x: window.frame.minX, y: bottom))
            }
        }
    }
}
