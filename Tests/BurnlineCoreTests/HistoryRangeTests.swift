import Testing
import Foundation
@testable import BurnlineCore

// BL-13. "Where it went" listed finished weeks only, so "what is burning it
// right now?" had no answer.

private let rangeStep = Int(Bucket.seconds)
/// 30 seconds past a block start: Anthropic's reset is not always on one.
private let liveStart = Date(timeIntervalSince1970: 1_798_761_630)
private let liveEnd = liveStart.addingTimeInterval(7 * 86_400)
private let lastStart = liveStart.addingTimeInterval(-7 * 86_400)

private func rangeCell(_ bucket: Int, output: Int) -> HistoryRow {
    HistoryRow(bucket: bucket, project: "bus-times", model: "claude-sonnet-5", counts: TokenCounts(output: output))
}
private func finished(_ start: Date) -> WindowRow {
    WindowRow(start: start, end: start.addingTimeInterval(7 * 86_400), counts: .zero, finalPercent: nil,
              finalPercentAt: nil, finalPercentSource: nil, boundsSource: .observed, observedResetsAt: nil)
}

/// The block the reset falls in began before it, so it is last week's.
private let straddling = rangeCell(1_798_761_600, output: 1)
private let early = rangeCell(1_798_761_600 + rangeStep, output: 2)
private let late = rangeCell(1_798_761_600 + 600 * rangeStep, output: 4)
private let nextWeek = rangeCell(1_798_761_600 + 673 * rangeStep, output: 8)
private let older = rangeCell(1_798_761_600 - 900 * rangeStep, output: 16)
private let rangeCells = [older, straddling, early, late, nextWeek]

private func pick(_ range: HistoryRange) -> [HistoryRow] {
    range.cells(rangeCells, windows: [finished(lastStart)], currentStart: liveStart, currentEnd: liveEnd)
}

@Test func historyOpensOnThisWeek() {
    #expect(HistoryRange.initial == .currentWeek)
}

@Test func thisWeekHoldsExactlyTheLiveWeeksCells() {
    #expect(pick(.currentWeek) == [early, late])
    #expect(pick(.window(start: lastStart)) == [straddling])
    #expect(pick(.allCoverage) == rangeCells)
}

/// The bars and the "This week" curve above them come from one set of cells.
@Test func thisWeeksBarsAddUpToItsCurve() {
    let bars = HistoryQuery.breakdown(cells: pick(.currentWeek), by: .project, weights: .default, limit: 10)
    let curve = HistoryQuery.burnCurve(cells: rangeCells, start: liveStart, end: liveEnd, weights: .default)
    #expect(bars.reduce(0) { $0 + $1.units } == curve.last?.units)
}

/// A rebuilt archive can lose the week that was picked. The picker and the bars
/// fall back together.
@Test func aWeekThatIsNoLongerThereFallsBackToThisWeek() {
    let windows = [finished(lastStart)]
    #expect(HistoryRange.window(start: liveStart.addingTimeInterval(-21 * 86_400)).resolved(in: windows) == .currentWeek)
    #expect(pick(.window(start: liveStart.addingTimeInterval(-21 * 86_400))) == [early, late])
    for kept in [HistoryRange.window(start: lastStart), .currentWeek, .allCoverage] {
        #expect(kept.resolved(in: windows) == kept)
    }
}

/// "For this period" reads as finished. In the first minutes after a reset the
/// week has only just begun.
@Test func anEmptyThisWeekSaysThereIsNothingYet() {
    #expect(HistoryRange.currentWeek.emptyText == "Nothing to show yet this week.")
    #expect(HistoryRange.allCoverage.emptyText == "Nothing archived for this period.")
    #expect(HistoryRange.window(start: lastStart).emptyText == "Nothing archived for this period.")
}

/// Text pins: the window starts on `initial`, and the list offers "This week"
/// first and shows what the bars show.
@Test func theHistoryWindowOffersThisWeekAndOpensOnIt() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ file: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent("Sources/Burnline/\(file)"), encoding: .utf8)
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
    let window = try source("HistoryWindow.swift")
    #expect(window.contains("@State private var range = HistoryRange.initial"))
    #expect(window.contains("range.resolved(in: model.scoreboard.map(\\.window))"))
    let breakdown = try source("HistoryBreakdown.swift")
    #expect(breakdown.contains(#"selection: $range) { Text(HistoryOverlay.currentWeekLabel).tag(HistoryRange.currentWeek) ForEach(windows"#))
    #expect(breakdown.contains("Text(range.emptyText)"))
}
