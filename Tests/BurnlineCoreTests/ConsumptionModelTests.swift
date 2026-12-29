import Testing
import Foundation
@testable import BurnlineCore

private func record(model: String, input: Int = 0, output: Int = 0,
                    cacheWrite: Int = 0, cacheRead: Int = 0) -> UsageRecord {
    UsageRecord(timestamp: Date(timeIntervalSince1970: 0), model: model,
                inputTokens: input, outputTokens: output,
                cacheWriteTokens: cacheWrite, cacheReadTokens: cacheRead)
}

@Test func weightsTokenClassesIndependently() {
    let weights = Weights.default
    let sonnet = record(model: "claude-sonnet-5", input: 100, output: 10,
                        cacheWrite: 40, cacheRead: 1000)
    // 100*1.0 + 40*1.25 + 1000*0.1 + 10*5.0 = 100 + 50 + 100 + 50 = 300, x1.0
    #expect(abs(ConsumptionModel.units(for: sonnet, weights: weights) - 300) < 1e-9)
}

// Price-proportional against Sonnet 5 ($2 / $10 per 1M), plus the bare aliases
// Claude Code writes into transcripts. Every token class of every model is
// checked against its dollar price in ModelWeightsTests.
@Test(arguments: [
    ("claude-sonnet-5", 1.0), ("sonnet", 1.0),
    ("claude-opus-5", 2.5), ("claude-opus-4-8", 2.5), ("opus", 2.5),
    ("claude-opus-5-5", 2.0),
    ("claude-fable-5", 5.0), ("claude-fable-5-1", 5.0), ("fable", 5.0),
    ("claude-haiku-4-5-20251001", 0.5),
])
func defaultMultiplierFollowsCurrentPrices(model: String, expected: Double) {
    #expect(ConsumptionModel.rate(for: model, weights: .default).multiplier == expected)
}

// "opus" is a substring of "claude-opus-5-5" and the first match wins, so the
// more specific entry must come first or Opus 5.5 silently prices as Opus 5.
@Test func opus55IsMatchedBeforeGenericOpus() throws {
    let matches = Weights.default.modelMultipliers.map(\.match)
    let specific = try #require(matches.firstIndex(of: "opus-5-5"))
    let generic = try #require(matches.firstIndex(of: "opus"))
    #expect(specific < generic)
}

@Test func opusCostsTwoAndAHalfTimesSonnet() {
    let weights = Weights.default
    let sonnet = record(model: "claude-sonnet-5", output: 100)
    let opus = record(model: "claude-opus-5", output: 100)
    let ratio = ConsumptionModel.units(for: opus, weights: weights)
        / ConsumptionModel.units(for: sonnet, weights: weights)
    #expect(abs(ratio - 2.5) < 1e-9)
}

@Test func unknownModelFallsBackToDefaultMultiplier() {
    let weights = Weights.default
    let unknown = record(model: "some-future-model", output: 100)
    // 100 * 5.0 * 1.0
    #expect(abs(ConsumptionModel.units(for: unknown, weights: weights) - 500) < 1e-9)
}

@Test func modelMatchingIsCaseInsensitive() {
    let weights = Weights.default
    let shouty = record(model: "CLAUDE-OPUS-5", output: 100)
    #expect(abs(ConsumptionModel.units(for: shouty, weights: weights) - 1250) < 1e-9)
}

@Test func modelMatchingIsDeterministicallyOrdered() {
    // First match in the ordered list wins, every time.
    var weights = Weights.default
    weights.modelMultipliers = [
        ModelMultiplier(match: "opus", multiplier: 2),
        ModelMultiplier(match: "claude", multiplier: 99),
    ]
    let subject = record(model: "claude-opus-5", output: 1)
    for _ in 0..<50 {
        #expect(ConsumptionModel.units(for: subject, weights: weights) == 10) // 1*5.0*2
    }
}

@Test func emptyRecordCostsNothing() {
    #expect(ConsumptionModel.units(for: record(model: "claude-opus-5"), weights: .default) == 0)
}

@Test func totalSumsRecords() {
    let records = [record(model: "claude-sonnet-5", output: 10),
                   record(model: "claude-sonnet-5", output: 20)]
    #expect(abs(records.reduce(0) { $0 + ConsumptionModel.units(for: $1, weights: .default) } - 150) < 1e-9)
}

@Test func resolvedMultipliersAgreeWithSubstringMatching() {
    let models = ["claude-opus-5", "claude-opus-5-6", "claude-sonnet-5", "claude-haiku-4-5-20251001", "mystery-model"]
    let resolved = ConsumptionModel.ResolvedRates(models: models, weights: .default)
    for model in models {
        #expect(resolved[model] == ConsumptionModel.rate(for: model, weights: .default))
    }
}

@Test func resolvedMultipliersFallBackForUnseenModel() {
    let resolved = ConsumptionModel.ResolvedRates(models: ["claude-opus-5"], weights: .default)
    #expect(resolved["never-seen"].multiplier == Weights.default.defaultMultiplier
            && resolved["never-seen"].cacheRead == Weights.default.cacheRead)
}

@Test func weightsRawCountsMatchesRecordPath() {
    let counts = TokenCounts(input: 100, output: 10, cacheWrite: 20, cacheRead: 5_000)
    let record = UsageRecord(timestamp: Date(), model: "claude-opus-5",
                             inputTokens: 100, outputTokens: 10,
                             cacheWriteTokens: 20, cacheReadTokens: 5_000)
    let viaCounts = ConsumptionModel.units(for: counts, model: "claude-opus-5", weights: .default)
    let viaRecord = ConsumptionModel.units(for: record, weights: .default)
    #expect(abs(viaCounts - viaRecord) < 1e-9)
}
