import Foundation

/// Raw token counts for one cell. Deliberately *un*weighted.
///
/// Weighted units are an interpretation of these numbers under one set of
/// `Weights`; the numbers themselves are facts. The archive stores facts, so a
/// weight change re-renders history instead of invalidating it — the one place
/// where the `ScanCache` remedy (rescan) is unavailable, because Claude Code
/// deletes transcripts after 30 days.
public struct TokenCounts: Equatable, Sendable, Codable {
    public var input: Int
    public var output: Int
    public var cacheWrite: Int
    public var cacheRead: Int
    /// How many of `cacheWrite` are kept for an hour, which costs more. A part
    /// of it, never on top of it. 0 in anything saved before parser version 4.
    public var cacheWrite1h: Int

    public init(input: Int = 0, output: Int = 0, cacheWrite: Int = 0, cacheRead: Int = 0,
                cacheWrite1h: Int = 0) {
        self.cacheWrite1h = cacheWrite1h
        self.input = input
        self.output = output
        self.cacheWrite = cacheWrite
        self.cacheRead = cacheRead
    }

    public static let zero = TokenCounts()

    public static func + (lhs: TokenCounts, rhs: TokenCounts) -> TokenCounts {
        TokenCounts(input: lhs.input + rhs.input,
                    output: lhs.output + rhs.output,
                    cacheWrite: lhs.cacheWrite + rhs.cacheWrite,
                    cacheRead: lhs.cacheRead + rhs.cacheRead,
                    cacheWrite1h: lhs.cacheWrite1h + rhs.cacheWrite1h)
    }

    /// The same counts with every cache write taken for the 5-minute kind, as
    /// parser versions before 4 took them.
    var withoutCacheWriteKinds: TokenCounts {
        var counts = self
        counts.cacheWrite1h = 0
        return counts
    }

    public static func += (lhs: inout TokenCounts, rhs: TokenCounts) { lhs = lhs + rhs }
}

extension TokenCounts {
    /// Written out because `cacheWrite1h` may be missing: a saved calibration
    /// has none, and one key that will not decode resets every setting.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(input: try container.decode(Int.self, forKey: .input),
                  output: try container.decode(Int.self, forKey: .output),
                  cacheWrite: try container.decode(Int.self, forKey: .cacheWrite),
                  cacheRead: try container.decode(Int.self, forKey: .cacheRead),
                  cacheWrite1h: try container.decodeIfPresent(Int.self, forKey: .cacheWrite1h) ?? 0)
    }
}
