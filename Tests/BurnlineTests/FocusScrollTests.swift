import AppKit
import SwiftUI
import Testing
@testable import Burnline

// The focus scroll in `FitsItsScreen`, through a real window and scroll view.
// The window is never put on screen and never key, so this runs on a locked
// Mac. The controls are made up: no app data is read.

/// A view that takes the focus without being a control, as the scroll view's
/// own content can.
private final class FocusableView: NSView {
    override var acceptsFirstResponder: Bool { true }
}

private struct Made<V: NSView>: NSViewRepresentable {
    let view: V
    func makeNSView(context: Context) -> V { view }
    func updateNSView(_ view: V, context: Context) {}
}

@MainActor private final class Bench {
    let field = NSTextField(string: "1.25")
    let button = NSButton(title: "Reset", target: nil, action: nil)
    let plain = FocusableView()
    let window: NSWindow
    let hosting: NSView
    let scroll: NSScrollView

    init() throws {
        // Taller than any screen, so the scroll view has somewhere to go.
        let host = NSHostingView(rootView: VStack(spacing: 0) { [field, button, plain] in
            Color.clear.frame(height: 10_000)
            Made(view: field).frame(width: 200, height: 22)
            Color.clear.frame(height: 300)
            Made(view: button).frame(width: 200, height: 22)
            Color.clear.frame(height: 300)
            Made(view: plain).frame(width: 200, height: 22)
            Color.clear.frame(height: 2_000)
        }
        .fixedSize(horizontal: false, vertical: true)
        .fitsItsScreen(flashingOn: false))
        hosting = host
        window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                          styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()

        func find(_ view: NSView) -> NSScrollView? {
            (view as? NSScrollView) ?? view.subviews.lazy.compactMap(find).first
        }
        scroll = try #require(find(host))
        try #require(field.window === window && button.window === window && plain.window === window)
        try #require(!window.isVisible)
        let content = try #require(scroll.documentView)
        try #require(content.frame.height > scroll.contentView.bounds.height + 2_000)
    }

    var offset: CGFloat { scroll.contentView.bounds.minY }

    /// Where the view stops: the control, and 18 points under it.
    func offsetShowing(_ control: NSView) -> CGFloat {
        control.convert(control.bounds, to: scroll.documentView).maxY + 18
            - scroll.contentView.bounds.height
    }

    /// Lets the main queue run, until the view has scrolled or `limit` is up.
    func settle(movedFrom start: CGFloat, limit: Duration = .seconds(2)) async throws {
        let end = ContinuousClock.now + limit
        while offset == start, ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(5)) }
    }

    /// How many observers the window has for its focus, by its own account.
    var focusObservers: Int {
        guard let info = window.observationInfo else { return 0 }
        return Unmanaged<NSObject>.fromOpaque(info).takeUnretainedValue()
            .description.ranges(of: "Key path: firstResponder,").count
    }
}

@MainActor @Suite(.serialized, .enabled(if: NSScreen.main != nil,
                                        "no display: the view has no height to stop at"))
struct FocusScrollTests {
    @Test func aTextFieldBelowTheFoldIsScrolledIntoViewWithItsMargin() async throws {
        let bench = try Bench()
        #expect(bench.offset == 0)
        #expect(bench.window.makeFirstResponder(bench.field))
        // The focus is on the shared editor, not on the field.
        #expect(bench.window.firstResponder is NSTextView)
        try await bench.settle(movedFrom: 0)
        #expect(abs(bench.offset - bench.offsetShowing(bench.field)) < 1)
    }

    @Test func theScrollWaitsForTheNextTurn() async throws {
        let bench = try Bench()
        #expect(bench.window.makeFirstResponder(bench.button))
        #expect(bench.offset == 0)
        try await bench.settle(movedFrom: 0)
        #expect(abs(bench.offset - bench.offsetShowing(bench.button)) < 1)
    }

    @Test func aViewThatIsNotAControlDoesNotScroll() async throws {
        let bench = try Bench()
        #expect(bench.window.makeFirstResponder(bench.plain))
        try await bench.settle(movedFrom: 0, limit: .milliseconds(200))
        #expect(bench.offset == 0)
        // The same window does scroll for a control.
        #expect(bench.window.makeFirstResponder(bench.button))
        try await bench.settle(movedFrom: 0)
        #expect(bench.offset > 0)
    }

    @Test func aViewThatLeftItsWindowStopsWatchingIt() throws {
        let bench = try Bench()
        let watched = bench.focusObservers
        #expect(watched > 0)
        bench.window.contentView = NSView()
        #expect(bench.hosting.window == nil)
        #expect(bench.focusObservers == watched - 1)
    }
}
