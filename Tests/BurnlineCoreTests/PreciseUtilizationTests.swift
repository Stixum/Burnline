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
    #expect(u.scopedLimits.first?.percent == 14.6)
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
    #expect(u.scopedLimits.first?.percent == 15)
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

/// 🔴 The precise figure is undocumented. Read outside the whole figure's own
/// point (a 0 to 1 fraction, a rounding instead of a ceiling), it would move
/// the week by more than the ceiling can, and a drop of two points opens a
/// false re-grant. The whole figure stands.
@Test func aOneDecimalFigureOutsideTheWholeFiguresPointIsNotRead() throws {
    for (bad, why) in [("0.113", "a fraction"), ("12.5", "above the ceiling"),
                       ("10.9", "more than a point below"), ("113", "a different unit")] {
        let u = try decode("""
        {"fetchedAtMs":1,"utilization":{"seven_day":{"utilization":12,"utilization_precise":\(bad),
         "resets_at":"\(reset)"}}}
        """)
        #expect(u.sevenDay?.percent == 12, "\(why): \(bad)")
    }
    // Both ends of the point are in it.
    #expect(UsageUtilization.precise(11, else: 12) == 11)
    #expect(UsageUtilization.precise(12, else: 12) == 12)
    // No whole figure to check against: the precise one is all there is.
    #expect(UsageUtilization.precise(11.3, else: nil) == 11.3)
}

@Test func theSplitByAppIsReadInAnthropicsOrderWithTheWeeksReset() throws {
    let split = try #require(try decode(current).surfaceBreakdown)
    #expect(split.shares.map(\.name) == ["Claude Code", "Chats", "Cowork", "Other"])
    #expect(split.shares.map(\.percent) == [91, 7, 2, 0])
    #expect(split.resetsAt == UsageUtilization.date(from: reset))
    #expect(split.fetchedAt == Date(timeIntervalSince1970: 1_766_000_000))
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

private let fetched = Date(timeIntervalSince1970: 1_766_076_681)   // Thu Dec 18, 16:51:21 UTC

private func split(_ shares: [(String, Double)]) -> UsageUtilization.SurfaceBreakdown {
    .init(shares: shares.map { .init(name: $0.0, percent: $0.1) }, resetsAt: Date(timeIntervalSince1970: 0),
          fetchedAt: fetched)
}

private func sharesRow(_ shares: [(String, Double)]) -> Snapshot.SurfaceShares? {
    Snapshot.SurfaceShares(split(shares), timeZone: TimeZone(identifier: "UTC")!)
}

@Test func theRowNamesTheTwoLargestAppsAndCountsTheRest() throws {
    let row = try #require(sharesRow([("Claude Code", 91), ("Chats", 7),
                                                         ("Cowork", 2), ("Other", 0)]))
    #expect(row.value == "Claude Code 91% · Chats 7% · +1")
    #expect(row.tooltip.contains("Cowork 2%"))
    #expect(!row.tooltip.contains("Other"))
}

/// With the refresh off the split can be days old, so the tooltip dates it.
@Test func theTooltipSaysWhenTheSplitWasFetched() throws {
    let row = try #require(sharesRow([("Claude Code", 91), ("Chats", 9)]))
    #expect(row.tooltip.hasPrefix("As of Thu Dec 18, 4:51 PM. "))
}

/// Equal shares keep Anthropic's order, whichever comes first.
@Test func equalSharesKeepAnthropicsOrder() throws {
    #expect(try #require(sharesRow([("Chats", 40), ("Claude Code", 40), ("Cowork", 20)])).value
            == "Chats 40% · Claude Code 40% · +1")
    #expect(try #require(sharesRow([("Claude Code", 40), ("Chats", 40), ("Cowork", 20)])).value
            == "Claude Code 40% · Chats 40% · +1")
}

/// The names are Anthropic's and can change. Two that would not fit fall
/// back to the leader alone, and a leader too long to fit is cut.
@Test func longNamesFallBackToTheLeaderAlone() throws {
    let pair = try #require(sharesRow([("Claude Code", 60), ("Claude in Chrome", 40)]))
    #expect(pair.value == "Claude Code 60% · +1")
    #expect(pair.tooltip.contains("Claude in Chrome 40%"))

    let long = try #require(sharesRow([("Claude for Chrome Extension and Desktop", 60), ("Chats", 30), ("Cowork", 10)]))
    #expect(long.value.hasPrefix("Claude for Chrome"))
    #expect(long.value.hasSuffix("… 60% · +2"))
    #expect(long.tooltip.contains("Claude for Chrome Extension and Desktop 60%"))
    for value in [pair.value, long.value] {
        #expect(RowWidth.pair(Snapshot.SurfaceShares.label, value) <= RowWidth.plainRowBudget, "\(value)")
    }
    // The control: the pair it refused would not have fitted.
    #expect(RowWidth.pair(Snapshot.SurfaceShares.label, "Claude Code 60% · Claude in Chrome 40%")
            > RowWidth.plainRowBudget)
}

/// 🔴 Width, not characters. Two names of 17 characters in wide letters
/// overflowed the row under the old character budget; two of 21 in narrow
/// ones were cut though they fitted.
@Test func wideNamesAreFittedByWidthNotByCharacters() throws {
    let wide = try #require(sharesRow([("WWWWWWWWWWW", 60), ("MMMMMM", 40)]))
    #expect(wide.value == "WWWWWWWWWWW 60% · +1")
    #expect(RowWidth.pair(Snapshot.SurfaceShares.label, "WWWWWWWWWWW 60% · MMMMMM 40%") > RowWidth.plainRowBudget)

    let narrow = try #require(sharesRow([("Claude iOS", 60), ("Little list", 40)]))
    #expect(narrow.value == "Claude iOS 60% · Little list 40%")
    #expect(RowWidth.pair(Snapshot.SurfaceShares.label, narrow.value) <= RowWidth.plainRowBudget)
}

/// A leader too wide alone keeps as much of its name as fits, and no more:
/// one more character would overflow.
@Test func aLeaderTooWideAloneKeepsTheLongestNameThatFits() throws {
    let name = "Claude for Chrome Extension and Desktop"
    let row = try #require(sharesRow([(name, 60), ("Chats", 30), ("Cowork", 10)]))
    let kept = try #require(row.value.split(separator: "…").first).count
    #expect(kept > 1)
    #expect(RowWidth.pair(Snapshot.SurfaceShares.label, row.value) <= RowWidth.plainRowBudget)
    let longer = name.prefix(kept + 1).trimmingCharacters(in: .whitespaces) + "… 60% · +2"
    #expect(RowWidth.pair(Snapshot.SurfaceShares.label, longer) > RowWidth.plainRowBudget)
    #expect(!row.value.contains(" …"))
}

/// A cut that lands just after a space drops the space: "Claude for…",
/// never "Claude for …". The name is built so the cut must land there: the
/// filler with " …" fits the row, the filler with " W…" does not.
@Test func aCutNameNeverEndsInASpaceBeforeItsEllipsis() throws {
    let label = Snapshot.SurfaceShares.label
    func row(_ name: String) -> String { "\(name) 60% · +2" }
    let filler = try #require((1...80).lazy.map { String(repeating: "a", count: $0) }.first {
        RowWidth.pair(label, row($0 + " …")) <= RowWidth.plainRowBudget
            && RowWidth.pair(label, row($0 + " W…")) > RowWidth.plainRowBudget
    })
    let shares = try #require(sharesRow([(filler + " WWWWWWWW", 60), ("Chats", 30), ("Cowork", 10)]))
    #expect(shares.value == row(filler + "…"))
}

/// The row's value is measured in the monospaced-digit face, as drawn: 1s
/// are narrower than other digits in the proportional face, so a value full
/// of them tells the two apart.
@Test func theRowsValueIsMeasuredWithMonospacedDigits() {
    let label = Snapshot.SurfaceShares.label
    let value = "111 11% · 111 11% · +11"
    #expect(abs(PopoverText.rowWidth(label, value) - RowWidth.pair(label, value)) < 0.01)
    #expect(abs(RowWidth.width(value, .digits) - RowWidth.width(value, .label)) > 1)
}

/// A name thousands of characters long is cut in a bounded number of tries,
/// not one per character (5,000 took 2.4 s uncapped).
@Test func aVeryLongNameIsCutQuickly() throws {
    let name = String(repeating: "Claude ", count: 715)
    let started = Date()
    let row = try #require(sharesRow([(name, 60), ("Chats", 30), ("Cowork", 10)]))
    #expect(Date().timeIntervalSince(started) < 0.5)
    #expect(RowWidth.pair(Snapshot.SurfaceShares.label, row.value) <= RowWidth.plainRowBudget)
    #expect(row.value.hasSuffix("… 60% · +2"))
}

/// VoiceOver hears every share with its whole name, which the row may cut.
@Test func voiceOverHearsEveryNameUncut() throws {
    let name = "Claude for Chrome Extension and Desktop"
    let row = try #require(sharesRow([(name, 60), ("Chats", 30), ("Cowork", 10)]))
    #expect(!row.value.contains(name))
    #expect(row.spokenValue == "\(name) 60%, Chats 30%, Cowork 10%")
}

/// Core measures with CoreText so it needs no AppKit; the tests measure with
/// AppKit. The two must agree, or Core fits rows to the wrong width.
@Test func coresWidthsMatchAppKits() {
    #expect(PopoverText.plainRowBudget == RowWidth.plainRowBudget)
    for text in ["By app", "Claude Code 58% · Cowork 31% · +2", "WWWWWWWWWWW 60% · +1", "0000", "1111"] {
        #expect(abs(PopoverText.width(text, digits: false) - RowWidth.width(text, .label)) < 0.01, "\(text)")
        #expect(abs(PopoverText.width(text, digits: true) - RowWidth.width(text, .digits)) < 0.01, "\(text)")
    }
}

@Test func theRowRanksBySizeNotByAnthropicsOrder() throws {
    let row = try #require(sharesRow([("Claude Code", 30), ("Chats", 70)]))
    #expect(row.value == "Chats 70% · Claude Code 30%")
}

/// One app at 100% is not a split.
@Test func oneAppAloneIsNoRow() {
    #expect(sharesRow([("Claude Code", 100), ("Chats", 0)]) == nil)
    #expect(sharesRow([("Claude Code", 99.6), ("Chats", 0.4)]) == nil)
    #expect(sharesRow([]) == nil)
}

@Test func theWidestSurfaceRowFitsThePopover() throws {
    let row = try #require(sharesRow([("Claude Code", 50), ("Cowork", 30),
                                                         ("Chats", 10), ("Other", 10)]))
    #expect(row.value == "Claude Code 50% · Cowork 30% · +2")
    #expect(RowWidth.pair(Snapshot.SurfaceShares.label, row.value) <= RowWidth.plainRowBudget)
}

@Test func theSnapshotShowsTheSplitOnlyForTheWindowItWasReportedBeside() throws {
    let window = Window(start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 604_800),
                        now: Date(timeIntervalSince1970: 1000))
    let shares = [UsageUtilization.SurfaceBreakdown.Share(name: "Claude Code", percent: 80),
                  .init(name: "Chats", percent: 20)]
    let same = UsageUtilization.SurfaceBreakdown(shares: shares, resetsAt: window.end.addingTimeInterval(0.5),
                                                 fetchedAt: window.now)
    let ended = UsageUtilization.SurfaceBreakdown(shares: shares, resetsAt: window.start, fetchedAt: window.now)
    #expect(SnapshotBuilder.surfaceShares(same, in: window) != nil)
    #expect(SnapshotBuilder.surfaceShares(ended, in: window) == nil)
    #expect(SnapshotBuilder.surfaceShares(nil, in: window) == nil)
}
