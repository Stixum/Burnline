import Testing
import Foundation
@testable import BurnlineCore

// The one-decimal figure, and Anthropic's split of the week across its apps.
// Shaped from the block observed 2026-12-18, figures changed.

private let reset = "2026-12-25T07:00:00.000000+00:00"

private func decode(_ json: String) throws -> UsageUtilization {
    try JSONDecoder().decode(UsageUtilization.self, from: Data(json.utf8))
}

private let current = """
{"fetchedAtMs":1766000000000,"utilization":{
  "seven_day":{"utilization":12,"utilization_precise":11.3,"resets_at":"\(reset)"},
  "five_hour":{"utilization":4,"utilization_precise":3.2,"resets_at":"2026-12-18T20:00:00+00:00"},
  "seven_day_breakdown":{"window_started_at":"2026-12-18T07:00:00+00:00","as_of":"2026-12-18T16:51:21+00:00",
    "rows":[{"key":"claude_code","display_name":"Claude Code","percent":91,"percent_of_limit":10},
            {"key":"chat","display_name":"Chats","percent":7,"percent_of_limit":1},
            {"key":"cowork","display_name":"Cowork","percent":2,"percent_of_limit":0},
            {"key":"other","display_name":"Other","percent":0,"percent_of_limit":0}]},
  "limits":[
    {"kind":"weekly_all","percent":12,"percent_precise":11.3,"severity":"normal","resets_at":"\(reset)"},
    {"kind":"weekly_scoped","percent":15,"percent_precise":14.6,"severity":"normal","resets_at":"\(reset)",
     "scope":{"model":{"display_name":"Fable"}}}]}}
"""

/// 🔴 The whole figure is a ceiling (11.3 → 12), so it overstated the week
/// by up to a point and disagreed with the status line, which rounds to one
/// decimal.
@Test func theOneDecimalFigureIsReadInPlaceOfTheRoundedUpOne() throws {
    let u = try decode(current)
    #expect(u.sevenDay?.percent == 11.3)
    #expect(u.fiveHour?.percent == 3.2)
    #expect(u.scopedWeekly?.percent == 14.6)
    #expect(u.asCapture()?.sevenDay.usedPercent == 11.3)
}

@Test func theWeeklyAllFallbackReadsItsOneDecimalFigureToo() throws {
    let u = try decode(current.replacingOccurrences(
        of: #""seven_day":{"utilization":12,"utilization_precise":11.3,"resets_at":"\#(reset)"},"#,
        with: #""seven_day":null,"#))
    #expect(u.sevenDay?.percent == 11.3)
}

/// Builds before 2.1.335 had no precise figure on the per-model limit, and
/// builds before that none at all. The whole figure stands in.
@Test func withoutAOneDecimalFigureTheWholeOneStandsIn() throws {
    let u = try decode("""
    {"fetchedAtMs":1,"utilization":{"seven_day":{"utilization":12,"resets_at":"\(reset)"},
     "limits":[{"kind":"weekly_scoped","percent":15,"severity":"normal","scope":{"model":{"display_name":"Fable"}}}]}}
    """)
    #expect(u.sevenDay?.percent == 12)
    #expect(u.scopedWeekly?.percent == 15)
}

@Test func aMalformedOneDecimalFigureCostsNothing() throws {
    for bad in [#""11.3""#, "null", "-1", #"{"x":1}"#] {
        let u = try decode("""
        {"fetchedAtMs":1,"utilization":{"seven_day":{"utilization":12,"utilization_precise":\(bad),
         "resets_at":"\(reset)"}}}
        """)
        #expect(u.sevenDay?.percent == 12, "utilization_precise: \(bad)")
    }
}

@Test func theSplitByAppIsReadInAnthropicsOrderWithTheWeeksReset() throws {
    let split = try #require(try decode(current).surfaceBreakdown)
    #expect(split.shares.map(\.name) == ["Claude Code", "Chats", "Cowork", "Other"])
    #expect(split.shares.map(\.percent) == [91, 7, 2, 0])
    #expect(split.resetsAt == UsageUtilization.date(from: reset))
}

@Test func aSplitRowWithNoNameOrNoShareIsDroppedAlone() throws {
    let u = try decode("""
    {"fetchedAtMs":1,"utilization":{"seven_day":{"utilization":12,"resets_at":"\(reset)"},
     "seven_day_breakdown":{"rows":[{"display_name":"Claude Code","percent":90},
       {"display_name":"","percent":5},{"percent":5},{"display_name":"Chats","percent":"x"},
       {"display_name":"Cowork","percent":10}]}}}
    """)
    #expect(u.surfaceBreakdown?.shares.map(\.name) == ["Claude Code", "Cowork"])
}

@Test func noWeeklyReadingMeansNoSplit() throws {
    let u = try decode("""
    {"fetchedAtMs":1,"utilization":{"seven_day_breakdown":{"rows":[
      {"display_name":"Claude Code","percent":90},{"display_name":"Chats","percent":10}]}}}
    """)
    #expect(u.surfaceBreakdown == nil)
}

// MARK: - The "By app" row

private func split(_ shares: [(String, Double)]) -> UsageUtilization.SurfaceBreakdown {
    .init(shares: shares.map { .init(name: $0.0, percent: $0.1) }, resetsAt: Date(timeIntervalSince1970: 0))
}

@Test func theRowNamesTheTwoLargestAppsAndCountsTheRest() throws {
    let row = try #require(Snapshot.SurfaceShares(split([("Claude Code", 91), ("Chats", 7),
                                                         ("Cowork", 2), ("Other", 0)])))
    #expect(row.value == "Claude Code 91% · Chats 7% · +1")
    #expect(row.tooltip.contains("Cowork 2%"))
    #expect(!row.tooltip.contains("Other"))
}

@Test func theRowRanksBySizeNotByAnthropicsOrder() throws {
    let row = try #require(Snapshot.SurfaceShares(split([("Claude Code", 30), ("Chats", 70)])))
    #expect(row.value == "Chats 70% · Claude Code 30%")
}

/// One app at 100% is not a split.
@Test func oneAppAloneIsNoRow() {
    #expect(Snapshot.SurfaceShares(split([("Claude Code", 100), ("Chats", 0)])) == nil)
    #expect(Snapshot.SurfaceShares(split([("Claude Code", 99.6), ("Chats", 0.4)])) == nil)
    #expect(Snapshot.SurfaceShares(split([])) == nil)
}

@Test func theWidestSurfaceRowFitsThePopover() throws {
    let row = try #require(Snapshot.SurfaceShares(split([("Claude Code", 50), ("Cowork", 30),
                                                         ("Chats", 10), ("Other", 10)])))
    #expect(row.value == "Claude Code 50% · Cowork 30% · +2")
    #expect(RowWidth.pair(Snapshot.SurfaceShares.label, row.value) <= RowWidth.plainRowBudget)
}

@Test func theSnapshotShowsTheSplitOnlyForTheWindowItWasReportedBeside() throws {
    let window = Window(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 604_800),
                        now: Date(timeIntervalSince1970: 1000))
    let shares = [UsageUtilization.SurfaceBreakdown.Share(name: "Claude Code", percent: 80),
                  .init(name: "Chats", percent: 20)]
    let same = UsageUtilization.SurfaceBreakdown(shares: shares, resetsAt: window.end.addingTimeInterval(0.5))
    let ended = UsageUtilization.SurfaceBreakdown(shares: shares, resetsAt: window.start)
    #expect(SnapshotBuilder.surfaceShares(same, in: window) != nil)
    #expect(SnapshotBuilder.surfaceShares(ended, in: window) == nil)
    #expect(SnapshotBuilder.surfaceShares(nil, in: window) == nil)
}
