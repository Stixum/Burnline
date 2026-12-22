import Foundation

/// Pure: token counts → weighted units.
public enum ConsumptionModel {

    /// What one model's tokens weigh, beyond the general weights.
    public struct ModelRate: Equatable, Sendable {
        public let multiplier: Double
        public let cacheRead: Double
    }

    public static func rate(for model: String, weights: Weights) -> ModelRate {
        let lowered = model.lowercased()
        for candidate in weights.modelMultipliers where lowered.contains(candidate.match.lowercased()) {
            let own = weights.usesModelCacheReads ? candidate.cacheRead : nil
            return ModelRate(multiplier: candidate.multiplier, cacheRead: own ?? weights.cacheRead)
        }
        return ModelRate(multiplier: weights.defaultMultiplier, cacheRead: weights.cacheRead)
    }

    public static func units(for record: UsageRecord, weights: Weights) -> Double {
        units(for: TokenCounts(input: record.inputTokens, output: record.outputTokens,
                               cacheWrite: record.cacheWriteTokens, cacheRead: record.cacheReadTokens),
              model: record.model, weights: weights)
    }

    public static func totalUnits(for records: [UsageRecord], weights: Weights) -> Double {
        records.reduce(0) { $0 + units(for: $1, weights: weights) }
    }

    /// Model id → rate, resolved once.
    ///
    /// `Weights.modelMultipliers` is an ordered array matched by substring, on
    /// purpose, so matching is deterministic. Doing that lookup per cell — three
    /// times per rebuild — reopens a performance question that was measured and
    /// closed. Resolve against the exact model strings present, then multiply.
    public struct ResolvedRates: Sendable {
        private let table: [String: ModelRate]
        private let fallback: ModelRate

        public init(models: some Sequence<String>, weights: Weights) {
            var table: [String: ModelRate] = [:]
            for model in models where table[model] == nil {
                table[model] = ConsumptionModel.rate(for: model, weights: weights)
            }
            self.table = table
            self.fallback = ModelRate(multiplier: weights.defaultMultiplier, cacheRead: weights.cacheRead)
        }

        public subscript(model: String) -> ModelRate { table[model] ?? fallback }
    }

    public static func units(for counts: TokenCounts, model: String, weights: Weights) -> Double {
        units(for: counts, rate: rate(for: model, weights: weights), weights: weights)
    }

    /// Takes the whole rate, not the multiplier alone: a caller holding only a
    /// multiplier would weigh cache reads at the wrong price.
    public static func units(for counts: TokenCounts, rate: ModelRate, weights: Weights) -> Double {
        let base = Double(counts.input) * weights.input
            + Double(counts.cacheWrite) * weights.cacheWrite
            + Double(counts.cacheRead) * rate.cacheRead
            + Double(counts.output) * weights.output
        return base * rate.multiplier
    }
}
