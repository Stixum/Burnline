import Foundation

/// Turns raw transcript bytes into usage records.
///
/// Holds its own date formatters, so create one per scan rather than sharing a
/// global — Foundation formatters are not `Sendable`.
public struct TranscriptParser {
    /// Which counting rule produced a figure. Bump it whenever a change alters
    /// what the same transcript totals to: the history archive records the
    /// version its cells were counted by, and `HistoryWriter.rangeToHeal`
    /// re-reads whatever an older version archived that the transcripts still
    /// hold.
    ///
    /// 1 — one record per transcript line (to 1.5): a multi-block message
    /// counted once per block. 2 — one record per message, per-field maximum
    /// across its lines (1.5.1). 3 — project names from the transcripts' own
    /// `cwd` (see `ProjectName`), so a heal renames what it re-reads. 4: the
    /// 1-hour part of the cache writes, which costs more.
    public static let version = 4

    /// The first version whose totals and project names still stand. An archive
    /// counted by it or a later one keeps them, and a heal only fills in the
    /// kinds of cache write (`HistoryWriter.fillKinds`). An older one is
    /// replaced: 1 counted too high, and 2 had other project names. Move it up
    /// when a change makes the same transcript total to less, or renames a
    /// project; a change that adds another figure needs a fill of its own.
    static let firstWithTodaysTotals = 3

    private let fractional: ISO8601DateFormatter
    private let plain: ISO8601DateFormatter
    private static let usageNeedle = Data(#""usage""#.utf8)
    private static let newline = UInt8(ascii: "\n")

    public init() {
        fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
    }

    /// The last message seen and the counts already emitted for it. Hand it
    /// back as `after:` on the next read of the same file.
    public struct Continuation: Equatable, Sendable, Codable {
        public let id: String
        public let counts: TokenCounts
        public init(id: String, counts: TokenCounts) {
            self.id = id
            self.counts = counts
        }
    }

    public struct Parsed: Equatable, Sendable {
        public let records: [UsageRecord]
        public let lastMessage: Continuation?
        /// Every `cwd` the usage lines named. One of them is the project root
        /// the transcript's directory encodes; see `ProjectName`.
        public let workingDirectories: Set<String>
    }

    /// Parses whole lines only. `data` must end at a line boundary.
    public func parse(_ data: Data) -> [UsageRecord] {
        parse(data, after: nil).records
    }

    /// One `UsageRecord` per *message*, not per line.
    ///
    /// Claude Code writes one assistant line per content block (text,
    /// tool_use, …), and every block of a message restates the same
    /// `message.id`. Top-level transcripts repeat the usage byte-for-byte;
    /// subagent transcripts carry a PROVISIONAL figure on the early lines and
    /// the real one on the last. Measured 2026-10-01 across 5,218 files:
    /// 72,989 such groups, every field non-decreasing across a group, and
    /// first-line-wins undercounting output tokens by 49%. The usage is
    /// cumulative for the message, so a message's figure is the maximum of
    /// each field across its lines — which is also right when they are equal.
    ///
    /// `after` is the last message the caller saw in this file and the counts
    /// already credited to it. A message's lines can straddle an incremental
    /// read boundary, and the continuation emits only the increase. A line
    /// with no id is never merged: no evidence of a repeat means count it.
    public func parse(_ data: Data, after continuation: Continuation?) -> Parsed {
        var pass = pass(after: continuation)
        pass.consume(data)
        return pass.parsed
    }

    func pass(after continuation: Continuation?) -> Pass {
        Pass(parser: self, after: continuation)
    }

    /// One read of a file, fed whole lines in as many pieces as the caller
    /// likes. Where the pieces are cut changes nothing in `parsed`.
    struct Pass {
        private let parser: TranscriptParser
        private let decoder = JSONDecoder()
        private var records: [UsageRecord] = []
        private var workingDirectories = Set<String>()

        // The open group: its id, the per-field maximum seen so far, what has
        // already been credited for it (by an earlier read, or by the record
        // below), and where its record sits in `records` once one exists.
        private var currentId: String?
        private var currentMax: TokenCounts
        private var credited: TokenCounts
        private var currentIndex: Int?

        fileprivate init(parser: TranscriptParser, after continuation: Continuation?) {
            self.parser = parser
            currentId = continuation?.id
            currentMax = continuation?.counts ?? .zero
            credited = continuation?.counts ?? .zero
        }

        var parsed: Parsed {
            Parsed(records: records,
                   lastMessage: currentId.map { Continuation(id: $0, counts: currentMax) },
                   workingDirectories: workingDirectories)
        }

        mutating func consume(_ data: Data) {
            for line in data.split(separator: TranscriptParser.newline, omittingEmptySubsequences: true) {
                let lineData = Data(line)
                // Cheap prefilter: most lines are tool results and never mention usage.
                guard lineData.range(of: TranscriptParser.usageNeedle) != nil else { continue }
                guard let raw = try? decoder.decode(TranscriptLine.self, from: lineData) else { continue }
                guard raw.type == "assistant",
                      let usage = raw.message?.usage,
                      let stamp = raw.timestamp,
                      let timestamp = parser.date(from: stamp) else { continue }
                if let cwd = raw.cwd { workingDirectories.insert(cwd) }

                let counts = TokenCounts(input: usage.inputTokens ?? 0,
                                         output: usage.outputTokens ?? 0,
                                         cacheWrite: usage.cacheCreationInputTokens ?? 0,
                                         cacheRead: usage.cacheReadInputTokens ?? 0,
                                         cacheWrite1h: usage.cacheCreation?.ephemeral1hInputTokens ?? 0)
                let model = raw.message?.model ?? ""

                if let id = raw.message?.id, id == currentId {
                    let grown = TranscriptParser.max(currentMax, counts)
                    guard grown != currentMax else { continue }
                    currentMax = grown
                    let delta = TranscriptParser.difference(grown, credited)
                    credited = grown
                    if let index = currentIndex {
                        records[index] = UsageRecord(timestamp: records[index].timestamp, model: records[index].model,
                                                     counts: records[index].counts + delta)
                    } else {
                        records.append(UsageRecord(timestamp: timestamp, model: model, counts: delta))
                        currentIndex = records.count - 1
                    }
                    continue
                }

                currentId = raw.message?.id
                currentMax = counts
                credited = counts
                records.append(UsageRecord(timestamp: timestamp, model: model, counts: counts))
                currentIndex = currentId == nil ? nil : records.count - 1
            }
        }
    }

    private static func max(_ a: TokenCounts, _ b: TokenCounts) -> TokenCounts {
        TokenCounts(input: Swift.max(a.input, b.input), output: Swift.max(a.output, b.output),
                    cacheWrite: Swift.max(a.cacheWrite, b.cacheWrite),
                    cacheRead: Swift.max(a.cacheRead, b.cacheRead),
                    cacheWrite1h: Swift.max(a.cacheWrite1h, b.cacheWrite1h))
    }

    /// `a − b`, never below zero per field; `a` is a per-field maximum that
    /// already includes `b`.
    private static func difference(_ a: TokenCounts, _ b: TokenCounts) -> TokenCounts {
        TokenCounts(input: Swift.max(0, a.input - b.input), output: Swift.max(0, a.output - b.output),
                    cacheWrite: Swift.max(0, a.cacheWrite - b.cacheWrite),
                    cacheRead: Swift.max(0, a.cacheRead - b.cacheRead),
                    cacheWrite1h: Swift.max(0, a.cacheWrite1h - b.cacheWrite1h))
    }

    private func date(from string: String) -> Date? {
        fractional.date(from: string) ?? plain.date(from: string)
    }
}

/// Only the keys we need. `usage.iterations` is deliberately absent — it
/// restates the same totals per turn and would double-count.
private struct TranscriptLine: Decodable {
    let type: String?
    let timestamp: String?
    let cwd: String?
    let message: Message?

    struct Message: Decodable {
        let id: String?
        let model: String?
        let usage: Usage?
    }

    struct Usage: Decodable {
        let inputTokens: Int?
        let outputTokens: Int?
        let cacheCreationInputTokens: Int?
        let cacheReadInputTokens: Int?
        let cacheCreation: CacheCreation?

        enum CodingKeys: String, CodingKey {
            case inputTokens = "input_tokens"
            case outputTokens = "output_tokens"
            case cacheCreationInputTokens = "cache_creation_input_tokens"
            case cacheReadInputTokens = "cache_read_input_tokens"
            case cacheCreation = "cache_creation"
        }
    }

    /// `cache_creation_input_tokens` again, by how long each part is kept.
    struct CacheCreation: Decodable {
        let ephemeral1hInputTokens: Int?

        enum CodingKeys: String, CodingKey {
            case ephemeral1hInputTokens = "ephemeral_1h_input_tokens"
        }

        /// Never throws. This block only refines a price, and a shape it does
        /// not know must not cost the whole line.
        init(from decoder: Decoder) throws {
            let container = try? decoder.container(keyedBy: CodingKeys.self)
            ephemeral1hInputTokens = try? container?.decodeIfPresent(Int.self, forKey: .ephemeral1hInputTokens)
        }
    }
}
