import Testing
import Foundation

// Source-text pins for two popover defects with no rule to move into Core
// (Sean, 2026-12-07). The pattern and its caveats are `HistoryReloadWiringTests`.
//
// 1. The light frame. On macOS 27 a `MenuBarExtra(.window)` window grows when
//    its content grows and never shrinks back: the installed 1.9 popover sat at
//    300 × 349 around 300 × 300 of content, the gap drawn as light Liquid Glass.
//    `.containerBackground(_, for: .window)` does not paint that window, so the
//    window has to follow the content. The `BURNLINE_OPEN_POPOVER` window
//    already had `.windowResizability(.contentSize)`, which is why no harness
//    shot ever showed the gap.
// 2. The faint spinner. `ProgressView` ignores `.foregroundStyle`, and
//    `.disabled` dims whatever the button draws: 2.19:1 against the background,
//    under the 3:1 a mark needs. The glyph stays the accent arrow and turns.

private func appSource(_ file: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // BurnlineCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // package root
    let text = try String(contentsOf: root.appendingPathComponent("Sources/Burnline/\(file)"),
                          encoding: .utf8)
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// The text of `MenuBarExtra { … }` through the scene's last modifier: up to
/// the next scene, which is the Settings window.
private func menuBarExtraScene() throws -> Substring {
    let app = try appSource("BurnlineApp.swift")
    let start = try #require(app.range(of: "MenuBarExtra {"))
    let end = try #require(app.range(of: "Window(\"Burnline Settings\"", range: start.upperBound..<app.endIndex))
    return app[start.lowerBound..<end.lowerBound]
}

@Test func theMenuBarPopoverWindowFollowsItsContentSize() throws {
    let scene = try menuBarExtraScene()
    #expect(scene.contains(".menuBarExtraStyle(.window)"))
    #expect(scene.contains(".windowResizability(.contentSize)"))
}

@Test func theRefreshGlyphIsNeverASpinnerOrDimmedWhilePolling() throws {
    let popover = try appSource("PopoverView.swift")
    #expect(!popover.contains("ProgressView("))
    #expect(!popover.contains(".disabled(store.isPolling)"))
    // The busy state is the arrow turning, driven by the one guard.
    #expect(popover.contains(".turning(store.isPolling)"))
}
