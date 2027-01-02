import Foundation

/// Token counts from a single assistant message in a Claude Code transcript.
public struct UsageRecord: Equatable, Sendable {
    public let timestamp: Date
    public let model: String
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheWriteTokens: Int
    public let cacheReadTokens: Int
    /// The part of `cacheWriteTokens` kept for an hour.
    public let cacheWrite1hTokens: Int

    public init(timestamp: Date, model: String, inputTokens: Int, outputTokens: Int,
                cacheWriteTokens: Int, cacheReadTokens: Int) {
        self.init(timestamp: timestamp, model: model,
                  counts: TokenCounts(input: inputTokens, output: outputTokens,
                                      cacheWrite: cacheWriteTokens, cacheRead: cacheReadTokens))
    }

    public init(timestamp: Date, model: String, counts: TokenCounts) {
        self.timestamp = timestamp
        self.model = model
        inputTokens = counts.input
        outputTokens = counts.output
        cacheWriteTokens = counts.cacheWrite
        cacheReadTokens = counts.cacheRead
        cacheWrite1hTokens = counts.cacheWrite1h
    }

    public var counts: TokenCounts {
        TokenCounts(input: inputTokens, output: outputTokens, cacheWrite: cacheWriteTokens,
                    cacheRead: cacheReadTokens, cacheWrite1h: cacheWrite1hTokens)
    }
}
