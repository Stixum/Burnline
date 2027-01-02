import Testing
import Foundation

// Source-text pins for the per-model limit's app wiring, in the style of
// `HistoryReloadWiringTests`: `Sources/Burnline` has no test target, the
// decisions are in Core (`ScopedLimit.rowStyle`, `PollDecision.interval`,
// `NotificationDecision`), and these only check that the app calls them.
// Whitespace is collapsed before matching, so they pin call sites, not
// formatting.

private func appFile(_ name: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // BurnlineCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // package root
    let text = try String(contentsOf: root.appendingPathComponent("Sources/Burnline/\(name)"),
                          encoding: .utf8)
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

@Test func theRefreshBandsOnTheModelLimitToo() throws {
    let store = try appFile("UsageStore.swift")
    #expect(store.contains("scopedWeeklyPercent: snapshot.highestScopedPercent,"))
}

@Test func thePopoverDrawsTheModelLimitByItsGrade() throws {
    let popover = try appFile("PopoverView.swift")
    #expect(popover.contains("if let scoped = snapshot.scopedWeekly { scopedRow(scoped) }"))
    #expect(popover.contains("switch scoped.rowStyle {"))
    #expect(popover.contains("case .warning: symbolRow(\"exclamationmark.triangle.fill\", scoped.rowLabel, scoped.rowValue, tint: Theme.warning)"))
    #expect(popover.contains("case .critical: symbolRow(\"exclamationmark.octagon.fill\", scoped.rowLabel, scoped.rowValue, tint: Theme.danger)"))
    #expect(popover.contains(".help(scoped.rowHelp)"))
}

/// The model-limit line goes dim with the three steppers above it when
/// notifications are off. It sat below the group that is dimmed, so it read as
/// something that still alerts.
@Test func theModelLimitLineDimsWithTheOtherAlertsWhenNotificationsAreOff() throws {
    let settings = try appFile("SettingsView.swift")
    let section = try #require(settings.range(of: "var notificationsSection: some View {")?.upperBound)
    let text = settings[section...]
    let group = try #require(text.range(of: "Group {")?.upperBound)
    let end = try #require(text.range(of: "} .disabled(!store.settings.notifications.enabled)")?.lowerBound)
    #expect(text[group..<end].contains("Also alerts when Anthropic marks a model's own weekly limit"))
    #expect(text[end...].contains(".opacity(store.settings.notifications.enabled ? 1 : 0.45)"))
}
