import Testing
import Foundation
@testable import BurnlineCore

// What each model costs, per token class. The expected figures are the dollar
// prices themselves, copied from the official table, so a wrong ratio cannot be
// "confirmed" by a test that repeats the same arithmetic.

private let perMillion = 1_000_000

/// Dollars per 1M tokens for one model, from
/// https://platform.claude.com/docs/en/about-claude/pricing, read 2026-12-21.
struct ListPrice: Sendable, CustomTestStringConvertible {
    let model: String
    let input, cacheWrite, cacheRead, output: Double
    var testDescription: String { model }
}

private let listPrices: [ListPrice] = [
    .init(model: "claude-fable-5-2", input: 8, cacheWrite: 10, cacheRead: 0.20, output: 40),
    .init(model: "claude-mythos-5-2", input: 8, cacheWrite: 10, cacheRead: 0.20, output: 40),
    .init(model: "claude-fable-5-1", input: 10, cacheWrite: 12.50, cacheRead: 0.25, output: 50),
    .init(model: "claude-mythos-5-1", input: 10, cacheWrite: 12.50, cacheRead: 0.25, output: 50),
    .init(model: "claude-fable-5", input: 10, cacheWrite: 12.50, cacheRead: 1, output: 50),
    .init(model: "claude-mythos-5", input: 10, cacheWrite: 12.50, cacheRead: 1, output: 50),
    .init(model: "claude-opus-5-6", input: 4, cacheWrite: 5, cacheRead: 0.20, output: 20),
    .init(model: "claude-opus-5-5", input: 4, cacheWrite: 5, cacheRead: 0.20, output: 20),
    .init(model: "claude-opus-5", input: 5, cacheWrite: 6.25, cacheRead: 0.50, output: 25),
    .init(model: "claude-opus-4-8", input: 5, cacheWrite: 6.25, cacheRead: 0.50, output: 25),
    .init(model: "claude-opus-4-5-20251101", input: 5, cacheWrite: 6.25, cacheRead: 0.50, output: 25),
    .init(model: "claude-sonnet-5-6", input: 2, cacheWrite: 2.50, cacheRead: 0.10, output: 10),
    .init(model: "claude-sonnet-5-5", input: 2, cacheWrite: 2.50, cacheRead: 0.10, output: 10),
    .init(model: "claude-sonnet-5", input: 2, cacheWrite: 2.50, cacheRead: 0.20, output: 10),
    .init(model: "claude-sonnet-4-6", input: 3, cacheWrite: 3.75, cacheRead: 0.30, output: 15),
    .init(model: "claude-sonnet-4-5-20250929", input: 3, cacheWrite: 3.75, cacheRead: 0.30, output: 15),
    // The price for prompts up to 100,000 tokens. Longer ones cost 5 times as
    // much, and are counted at this price too: the prompt's size is not kept.
    .init(model: "claude-haiku-5-5", input: 0.10, cacheWrite: 0.125, cacheRead: 0.01, output: 0.50),
    .init(model: "claude-haiku-4-5-20251001", input: 1, cacheWrite: 1.25, cacheRead: 0.10, output: 5),
    // Bare names, as Claude Code can write them, take the family's own entry.
    .init(model: "fable", input: 10, cacheWrite: 12.50, cacheRead: 1, output: 50),
    .init(model: "opus", input: 5, cacheWrite: 6.25, cacheRead: 0.50, output: 25),
    .init(model: "sonnet", input: 2, cacheWrite: 2.50, cacheRead: 0.20, output: 10),
    .init(model: "haiku", input: 1, cacheWrite: 1.25, cacheRead: 0.10, output: 5),
]

private func units(_ counts: TokenCounts, _ model: String, _ weights: Weights = .default) -> Double {
    ConsumptionModel.units(for: counts, model: model, weights: weights)
}

private func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= 1e-9 * max(1, abs(a), abs(b)) }

@Test(arguments: listPrices)
func everyTokenClassIsWeighedAtTheModelsListPrice(price: ListPrice) {
    // One unit is one Sonnet 5 input token: $2 per 1M.
    func expected(_ dollars: Double) -> Double { dollars / 2 * Double(perMillion) }
    #expect(close(units(TokenCounts(input: perMillion), price.model), expected(price.input)))
    #expect(close(units(TokenCounts(cacheWrite: perMillion), price.model), expected(price.cacheWrite)))
    #expect(close(units(TokenCounts(cacheRead: perMillion), price.model), expected(price.cacheRead)))
    #expect(close(units(TokenCounts(output: perMillion), price.model), expected(price.output)))
}

/// The first match wins, so an entry that contains an earlier one never matches.
@Test func noDefaultEntryIsHiddenBehindAnEarlierOne() {
    let matches = Weights.default.modelMultipliers.map(\.match)
    for (index, match) in matches.enumerated() {
        for earlier in matches[..<index] {
            #expect(!match.contains(earlier), "\(match) can never match: \(earlier) comes first")
        }
    }
}

// MARK: - An edited "Cache read" is the user's own number

@Test(arguments: listPrices.map(\.model), [0.0, 0.05, 0.2])
func anEditedCacheReadAppliesToEveryModelAsTyped(model: String, typed: Double) {
    var weights = Weights.default
    weights.cacheRead = typed
    let reads = units(TokenCounts(cacheRead: perMillion), model, weights)
    let input = units(TokenCounts(input: perMillion), model, weights)
    #expect(close(reads, input * typed))
}

@Test func editingAnotherWeightLeavesTheModelsCacheReadPriceInForce() {
    var weights = Weights.default
    weights.output = 7
    #expect(close(units(TokenCounts(cacheRead: perMillion), "claude-opus-5-6", weights),
                  0.20 / 2 * Double(perMillion)))
}

@Test func settingsSaysWhichCacheReadPriceIsInForce() {
    var weights = Weights.default
    let own = weights.cacheReadExplanation
    #expect(own.contains("their own lower cache read price"))
    weights.cacheRead = 0.2
    #expect(weights.cacheReadExplanation != own)
    // It names the number that turns the models' own prices back on.
    #expect(weights.cacheReadExplanation.contains("back to 0.1 "))
    weights.cacheRead = 0.1
    #expect(weights.cacheReadExplanation == own)
}

/// A text pin: the app target has no tests, so this only proves the line is
/// under the field it explains.
@Test func settingsShowsTheCacheReadLineUnderItsField() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let view = try String(contentsOf: root.appendingPathComponent("Sources/Burnline/SettingsView.swift"),
                          encoding: .utf8)
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(view.contains(#"weightRow("Cache read", $store.settings.weights.cacheRead) "#
                          + "Text(store.settings.weights.cacheReadExplanation)"))
}

// MARK: - Saved settings

private func loadedWeights(multipliers: String, cacheRead: String = "0.1") throws -> Weights {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("burnline-model-weights-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try """
    {"resetSchedule":{"weekday":6,"hour":2,"minute":0,"timeZoneIdentifier":"America/Chicago"},
     "weights":{"input":1,"cacheWrite":1.25,"cacheRead":\(cacheRead),"output":7,"defaultMultiplier":1,
                "modelMultipliers":\(multipliers)},
     "calibrationAnchors":[],"launchAtLogin":true}
    """.write(to: dir.appendingPathComponent("settings.json"), atomically: true, encoding: .utf8)
    let loaded = SettingsStore(directory: dir).load()
    // The file decoded, rather than falling back to the defaults.
    try #require(loaded.launchAtLogin)
    // The app clamps the weights right after loading them, so every test here
    // sees what the app would use.
    return loaded.weights.sanitized()
}

/// The list 1.5 to 1.11 saved, as it is on disk.
private let septemberList = """
[{"match":"opus-5-5","multiplier":2},{"match":"opus","multiplier":2.5},{"match":"fable","multiplier":5},
 {"match":"sonnet","multiplier":1},{"match":"haiku","multiplier":0.5}]
"""

@Test func theSeptemberPricesMoveToTheCurrentOnes() throws {
    let weights = try loadedWeights(multipliers: septemberList)
    #expect(weights.modelMultipliers == Weights.default.modelMultipliers)
    // The general weights are the user's, and stay.
    #expect(weights.output == 7)
}

@Test func movingToTheCurrentPricesKeepsAnEditedCacheRead() throws {
    let weights = try loadedWeights(multipliers: septemberList, cacheRead: "0.3")
    #expect(weights.modelMultipliers == Weights.default.modelMultipliers)
    #expect(weights.cacheRead == 0.3)
    #expect(close(units(TokenCounts(cacheRead: perMillion), "claude-opus-5-6", weights),
                  2.0 * 0.3 * Double(perMillion)))
}

/// Opening an older Burnline saves the current list without the cache-read
/// prices, which it does not know. Coming back must not leave them missing for good.
@Test func aCurrentListSavedByAnOlderVersionGetsItsCacheReadPricesBack() throws {
    let stripped = Weights.default.modelMultipliers
        .map { #"{"match":"\#($0.match)","multiplier":\#($0.multiplier)}"# }
        .joined(separator: ",")
    let weights = try loadedWeights(multipliers: "[\(stripped)]")
    #expect(close(units(TokenCounts(cacheRead: perMillion), "claude-opus-5-6", weights),
                  0.20 / 2 * Double(perMillion)))
}

@Test func aListEditedByHandKeepsItsOwnPricesAndTheGeneralCacheRead() throws {
    let weights = try loadedWeights(multipliers: #"[{"match":"opus","multiplier":3}]"#)
    #expect(weights.modelMultipliers.count == 1)
    #expect(close(units(TokenCounts(input: perMillion), "claude-opus-5-6", weights), 3 * Double(perMillion)))
    #expect(close(units(TokenCounts(cacheRead: perMillion), "claude-opus-5-6", weights),
                  3 * 0.1 * Double(perMillion)))
}

@Test func aModelsCacheReadPriceSurvivesSavingAndLoading() throws {
    let list = #"[{"match":"opus","multiplier":3,"cacheRead":0.02}]"#
    let weights = try loadedWeights(multipliers: list)
    let again = try JSONDecoder().decode(Weights.self, from: JSONEncoder().encode(weights))
    #expect(close(units(TokenCounts(cacheRead: perMillion), "claude-opus-5-6", again),
                  3 * 0.02 * Double(perMillion)))
}

@Test(arguments: [("-1", 0.0), ("1e300", 1_000_000.0)])
func aModelsCacheReadPriceIsClampedLikeEveryOtherWeight(typed: String, expected: Double) throws {
    let weights = try loadedWeights(multipliers: #"[{"match":"opus","multiplier":1,"cacheRead":\#(typed)}]"#)
    #expect(units(TokenCounts(cacheRead: 1), "claude-opus-5-6", weights) == expected)
}

// MARK: - One answer everywhere

/// The live week, the History charts, both breakdowns, and a calibration
/// reading all weigh the same tokens, so they must agree.
@Test func everyPlaceThatWeighsTokensGivesTheSameFigure() throws {
    let key = Bucket.key(for: Date(timeIntervalSince1970: 1_780_000_000))
    let start = Bucket.start(ofKey: key)
    let end = start.addingTimeInterval(7 * 86_400)
    let counts = TokenCounts(input: 1_000, output: 2_000, cacheWrite: 30_000, cacheRead: 9_000_000)
    let models = ["claude-opus-5-6", "claude-fable-5-2", "claude-haiku-5-5", "claude-sonnet-4-6"]
    // Dollars, by hand from the table: each class in 1M tokens times its price.
    let dollars = (0.001 * 4 + 0.002 * 20 + 0.03 * 5 + 9 * 0.20)
        + (0.001 * 8 + 0.002 * 40 + 0.03 * 10 + 9 * 0.20)
        + (0.001 * 0.10 + 0.002 * 0.50 + 0.03 * 0.125 + 9 * 0.01)
        + (0.001 * 3 + 0.002 * 15 + 0.03 * 3.75 + 9 * 0.30)
    let expected = dollars / 2 * Double(perMillion)

    var cache = ScanCache()
    cache.files["a.jsonl"] = FileState(modifiedAt: start, size: 1, offset: 1,
                                       cells: [String(key): Dictionary(uniqueKeysWithValues: models.map { ($0, counts) })])
    #expect(close(cache.units(from: start, to: end, weights: .default), expected))

    // The archive files a block under its start in seconds, the cache under its index.
    let cells = models.map { HistoryRow(bucket: Int(start.timeIntervalSince1970), project: "bus-times", model: $0, counts: counts) }
    for dimension in [HistoryQuery.Dimension.project, .model] {
        let rows = HistoryQuery.breakdown(cells: cells, by: dimension, weights: .default, limit: 10)
        #expect(close(rows.reduce(0) { $0 + $1.units }, expected))
    }
    let week = WindowRow(start: start, end: end, counts: .zero, finalPercent: nil, finalPercentAt: nil,
                         finalPercentSource: nil, boundsSource: .extrapolated, observedResetsAt: nil)
    let score = HistoryQuery.scoreboard(windows: [week], cells: cells, coverage: Coverage(records: []),
                                        weights: .default, tracking: [])
    #expect(close(try #require(score.first).units, expected))
    let curve = HistoryQuery.burnCurve(cells: cells, start: start, end: end, weights: .default)
    #expect(close(try #require(curve.last).units, expected))

    let anchor = CalibrationAnchor(timestamp: start, observedPercent: 10,
                                   tokensInWindow: cache.tokens(from: start, to: end), weights: .default)
    #expect(close(anchor.units(under: .default), expected))

    let records = models.map {
        UsageRecord(timestamp: start, model: $0, inputTokens: counts.input, outputTokens: counts.output,
                    cacheWriteTokens: counts.cacheWrite, cacheReadTokens: counts.cacheRead)
    }
    #expect(close(records.reduce(0) { $0 + ConsumptionModel.units(for: $1, weights: .default) }, expected))
}
