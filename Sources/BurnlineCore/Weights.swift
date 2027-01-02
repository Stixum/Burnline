import Foundation

/// Substring match against a model id, in priority order.
public struct ModelMultiplier: Equatable, Sendable, Codable {
    public var match: String
    public var multiplier: Double
    /// What a cache read costs on this model, as a share of its input price.
    /// Nil means the general `Weights.cacheRead`. Optional, so a list saved
    /// before it existed still loads.
    public var cacheRead: Double?

    public init(match: String, multiplier: Double) {
        self.init(match: match, multiplier: multiplier, cacheRead: nil)
    }

    public init(match: String, multiplier: Double, cacheRead: Double?) {
        self.match = match
        self.multiplier = multiplier
        self.cacheRead = cacheRead
    }
}

/// How token classes and models convert into abstract "units".
///
/// The absolute scale is irrelevant — calibration divides it out. Only the
/// relative weighting matters, because that governs how the estimate responds
/// when the usage *mix* changes. Defaults are price-proportional with Sonnet
/// as the 1.0 baseline.
public struct Weights: Equatable, Sendable, Codable {
    public var input: Double
    /// At its default, the price of a 5-minute cache write, and a 1-hour one
    /// uses `cacheWrite1h`. Any other number is the user's, and applies to both
    /// kinds as typed.
    public var cacheWrite: Double
    /// The general cache-read weight. At its default, a model with a price of
    /// its own uses that instead. Any other number is the user's, and applies
    /// to every model as typed. See `usesModelCacheReads`.
    public var cacheRead: Double
    public var output: Double
    /// Ordered — first substring match wins, so the result is deterministic.
    /// A dictionary would iterate in an unspecified order.
    public var modelMultipliers: [ModelMultiplier]
    public var defaultMultiplier: Double

    public init(input: Double, cacheWrite: Double, cacheRead: Double, output: Double,
                modelMultipliers: [ModelMultiplier], defaultMultiplier: Double) {
        self.input = input
        self.cacheWrite = cacheWrite
        self.cacheRead = cacheRead
        self.output = output
        self.modelMultipliers = modelMultipliers
        self.defaultMultiplier = defaultMultiplier
    }

    // By hand, like `BurnlineSettings`: a weight missing from the file, or not
    // a number, gets its own default and the others are kept. The list of models
    // counts as one weight.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func lenient<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
        }
        let usual = Weights.default
        self.init(input: lenient(.input, usual.input), cacheWrite: lenient(.cacheWrite, usual.cacheWrite),
                  cacheRead: lenient(.cacheRead, usual.cacheRead), output: lenient(.output, usual.output),
                  modelMultipliers: lenient(.modelMultipliers, usual.modelMultipliers),
                  defaultMultiplier: lenient(.defaultMultiplier, usual.defaultMultiplier))
    }

    /// Weights are relative, so a spread wider than this is already meaningless.
    /// The ceiling exists to keep `weight × tokens` finite: unbounded above, a
    /// number typed into `settings.json` overflows the product to
    /// infinity, and infinity then propagates into every downstream figure.
    public static let maximumWeight: Double = 1_000_000

    /// Clamps every weight into `0...maximumWeight`.
    ///
    /// Zero is legitimate — it means "ignore this token class" — but a negative
    /// weight makes units run backwards, so the estimate would *fall* as tokens
    /// are burned. Nothing stops either extreme being typed into
    /// `settings.json`, and `Double.nan` survives a plain `max(0,)` untouched.
    public func sanitized() -> Weights {
        func clamp(_ value: Double) -> Double {
            guard !value.isNaN else { return 0 }
            return min(max(0, value), Weights.maximumWeight)
        }
        return Weights(
            input: clamp(input),
            cacheWrite: clamp(cacheWrite),
            cacheRead: clamp(cacheRead),
            output: clamp(output),
            modelMultipliers: modelMultipliers.map {
                ModelMultiplier(match: $0.match, multiplier: clamp($0.multiplier),
                                cacheRead: $0.cacheRead.map(clamp))
            },
            defaultMultiplier: clamp(defaultMultiplier)
        )
    }

    /// What a cache write kept for an hour weighs: 2 times the input price on
    /// every model (the price page named under `default`, read 2027-01-01). Not
    /// saved, since it follows `cacheWrite`.
    public var cacheWrite1h: Double { cacheWrite == Weights.default.cacheWrite ? 2 : cacheWrite }

    /// Whether each model's own cache-read price is in force: only while the
    /// general weight is at its default, so an edited one is never overridden.
    public var usesModelCacheReads: Bool { cacheRead == Weights.default.cacheRead }

    /// Every `modelMultipliers` list `default` has ever shipped, oldest first.
    /// Settings has no field for multipliers, so a stored list equal to one
    /// of these is a default the user never chose, and `migrated()` replaces
    /// it. ⚠️ When `default` changes, append the outgoing list here, or every
    /// existing install keeps it forever: settings.json persists the whole list.
    static let retiredDefaultModelMultipliers: [[ModelMultiplier]] = [
        // Opus 4-era prices, shipped until 2026-09-22.
        [
            ModelMultiplier(match: "opus", multiplier: 5.0),
            ModelMultiplier(match: "sonnet", multiplier: 1.0),
            ModelMultiplier(match: "haiku", multiplier: 0.27),
        ],
        // Prices of 2026-09-22, before cache reads were priced per model.
        [
            ModelMultiplier(match: "opus-5-5", multiplier: 2.0),
            ModelMultiplier(match: "opus", multiplier: 2.5),
            ModelMultiplier(match: "fable", multiplier: 5.0),
            ModelMultiplier(match: "sonnet", multiplier: 1.0),
            ModelMultiplier(match: "haiku", multiplier: 0.5),
        ],
    ]

    /// Replaces a retired default multiplier list with the current one, and
    /// leaves any other list alone — a hand-edited file is a choice.
    ///
    /// The current list without its cache-read prices is one too: a version
    /// from before they existed drops them when it saves, so going back to it
    /// once would otherwise leave them missing for good.
    public func migrated() -> Weights {
        let withoutCacheReads = Weights.default.modelMultipliers.map {
            ModelMultiplier(match: $0.match, multiplier: $0.multiplier)
        }
        guard (Weights.retiredDefaultModelMultipliers + [withoutCacheReads]).contains(modelMultipliers)
        else { return self }
        var copy = self
        copy.modelMultipliers = Weights.default.modelMultipliers
        return copy
    }

    public static let `default` = Weights(
        input: 1.0,
        cacheWrite: 1.25,
        cacheRead: 0.1,
        output: 5.0,
        // List price relative to Sonnet 5 ($2 / $10 per 1M), and the cache-read
        // price as a share of the model's own input price.
        // Source: https://platform.claude.com/docs/en/about-claude/pricing,
        // read 2026-12-21. Every model there charges 5 times input for output
        // and 1.25 times input for a 5-minute cache write.
        //
        // ⚠️ Substring match, first match wins: a specific entry must come
        // before the family entry it contains.
        //
        // Haiku 5.5 costs 5 times as much for a prompt over 100,000 tokens.
        // The size of a prompt is not kept, so the lower price is always used.
        modelMultipliers: [
            ModelMultiplier(match: "fable-5-2", multiplier: 4.0, cacheRead: 0.025),
            ModelMultiplier(match: "mythos-5-2", multiplier: 4.0, cacheRead: 0.025),
            ModelMultiplier(match: "fable-5-1", multiplier: 5.0, cacheRead: 0.025),
            ModelMultiplier(match: "mythos-5-1", multiplier: 5.0, cacheRead: 0.025),
            ModelMultiplier(match: "fable", multiplier: 5.0),
            ModelMultiplier(match: "mythos", multiplier: 5.0),
            ModelMultiplier(match: "opus-5-6", multiplier: 2.0, cacheRead: 0.05),
            ModelMultiplier(match: "opus-5-5", multiplier: 2.0, cacheRead: 0.05),
            ModelMultiplier(match: "opus", multiplier: 2.5),
            ModelMultiplier(match: "sonnet-5-6", multiplier: 1.0, cacheRead: 0.05),
            ModelMultiplier(match: "sonnet-5-5", multiplier: 1.0, cacheRead: 0.05),
            ModelMultiplier(match: "sonnet-4", multiplier: 1.5),
            ModelMultiplier(match: "sonnet", multiplier: 1.0),
            ModelMultiplier(match: "haiku-5-5", multiplier: 0.05),
            ModelMultiplier(match: "haiku", multiplier: 0.5),
        ],
        defaultMultiplier: 1.0
    )
}
