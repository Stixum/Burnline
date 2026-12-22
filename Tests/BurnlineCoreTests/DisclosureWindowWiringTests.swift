import Testing
import Foundation

// Source-text pins for a window defect with no rule to move into Core. The
// pattern and its caveats are `HistoryReloadWiringTests`.
//
// On macOS 27 a `.windowResizability(.contentSize)` window does not follow a
// height change made inside an animation: its minimum and maximum become the
// new height and its frame keeps the old one, so the content is cut off at both
// ends with no way to scroll to it. `DisclosureGroup` animates its own toggle,
// so opening Advanced in Settings hid "Cache read" and "Output", and opening
// "Set up manually" in Setup hid the snippet (measured 2026-12-22 on 27.3).
// It worked on macOS 26: 1.6 measured 853 with Advanced open in October, and
// the same 1.6 source stays at its closed height on 27.3.

private func appSources() throws -> [(name: String, text: String)] {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // BurnlineCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // package root
        .appendingPathComponent("Sources/Burnline")
    return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "swift" }
        .map { url in
            // Comments out, so prose naming the control is not counted as one.
            let code = try String(contentsOf: url, encoding: .utf8)
                .split(separator: "\n")
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
                .joined(separator: " ")
            return (url.lastPathComponent,
                    code.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        }
}

@Test func everyDisclosureOpensWithoutAnimationSoItsWindowCanFollow() throws {
    var found = 0
    for source in try appSources() {
        // With arguments, or as `DisclosureGroup { … } label: { … }`, which has
        // none and always animates.
        for control in source.text.matches(of: /\bDisclosureGroup ?(?=[({])/) {
            found += 1
            // The arguments end where the content closure begins.
            let arguments = source.text[control.range.upperBound...].prefix { $0 != "{" }
            #expect(arguments.contains(/isExpanded: \$\w+\.unanimated\)/),
                    "\(source.name): DisclosureGroup\(arguments)")
        }
    }
    // Advanced in Settings, and "Set up manually" in Setup.
    #expect(found == 2)
}

@Test func unanimatedTurnsAnimationOffForTheChange() throws {
    let theme = try #require(try appSources().first { $0.name == "Theme.swift" }).text
    let start = try #require(theme.range(of: "var unanimated: Binding<Value> {"))
    let body = theme[start.upperBound...].prefix(300)
    #expect(body.contains("transaction.disablesAnimations = true"))
    // The write itself, not `self.transaction(_:)`, which left the window cut off.
    #expect(body.contains("withTransaction(transaction) { wrappedValue = value }"))
}

@Test func settingsScrollsWhenTheScreenIsTooShortForIt() throws {
    let settings = try #require(try appSources().first { $0.name == "SettingsView.swift" }).text
    // After `.fixedSize`, so the content keeps its own height inside the scroll.
    #expect(settings.contains(
        ".fixedSize(horizontal: false, vertical: true) .fitsItsScreen(flashingOn: showingAdvanced)"))
}

// Tab into a field below the fold left it there: SwiftUI's `ScrollView` does
// not follow the keyboard focus on macOS, not even while you type in the field
// (measured 2026-12-22 on 27.3, in the active window).
@Test func settingsScrollsToTheControlThatTakesTheKeyboardFocus() throws {
    let fits = try #require(try appSources().first { $0.name == "FitsItsScreen.swift" }).text
    #expect(fits.contains("focus = window.observe(\\.firstResponder)"))
    #expect(fits.contains("control.scrollToVisible("))
}
