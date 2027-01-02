import Foundation

/// Turns cache cells into archive rows.
public enum HistoryArchive {

    /// Rows to append, plus **the range they establish**.
    public struct Payload: Equatable, Sendable {
        /// ⚠️ From the flush and the fill, `project` holds the ENCODED FOLDER,
        /// not a name: `HistoryWriter` names rows at commit, through its
        /// write-once registry. A `project` with no leading `-` is already a
        /// name and passes through.
        public let rows: [HistoryRow]
        /// nil when nothing was uncovered — there is no new coverage to claim.
        public let span: ClosedRange<Int>?
        /// A fill could not reach `span.lowerBound`; the record still claims
        /// the full requested range so the shortfall is a *known* gap.
        public let truncated: Bool
        /// Encoded folder → the `cwd` values its transcripts named: the
        /// evidence the writer names a folder from.
        public let workingDirectories: [String: Set<String>]
        /// When the read behind `rows` began. What reached the disk later is
        /// not in them, however long the commit takes to come.
        public let readStartedAt: Date?

        /// Explicit and public — the memberwise init is internal, and callers
        /// in other modules must construct this for the fill path.
        public init(rows: [HistoryRow], span: ClosedRange<Int>?, truncated: Bool = false) {
            self.init(rows: rows, span: span, truncated: truncated, workingDirectories: [:])
        }

        public init(rows: [HistoryRow], span: ClosedRange<Int>?, truncated: Bool,
                    workingDirectories: [String: Set<String>], readStartedAt: Date? = nil) {
            self.readStartedAt = readStartedAt
            self.rows = rows
            self.span = span
            self.truncated = truncated
            self.workingDirectories = workingDirectories
        }

        /// The fill path's payload. Use this rather than `rows:` alone, which
        /// would drop the evidence the folders are named from.
        ///
        /// 🔴 A fill that opened no file claims nothing. It does not throw when
        /// the transcript folder is missing or unreadable (a disk not mounted
        /// yet at login), and claimed from that, up to 31 days were marked
        /// archived and never read again. The cost is small: a stretch with
        /// truly nothing in it is asked for again at the next launch.
        public init(fill: HistoryFill.Result, span: ClosedRange<Int>?) {
            self.init(rows: fill.rows, span: fill.filesOpened > 0 ? span : nil, truncated: fill.truncated,
                      workingDirectories: fill.workingDirectories, readStartedAt: fill.readStartedAt)
        }
    }

    /// `closedBefore` is when the scan behind `cache` began.
    public static func payload(from cache: ScanCache, coverage: Coverage,
                               through closedBefore: Int) -> Payload {
        let step = Int(Bucket.seconds)
        let lastClosed = closedBefore - (closedBefore % step) - step
        let earliest = cache.files.values
            .flatMap { $0.cells.keys.compactMap(Int.init) }
            .min()
            .map { $0 * step }
        guard let first = earliest, first <= lastClosed else {
            return Payload(rows: [], span: nil)
        }
        let uncovered = coverage.uncovered(from: first, through: lastClosed)
        guard let lo = uncovered.first?.lowerBound, let hi = uncovered.last?.upperBound else {
            return Payload(rows: [], span: nil)
        }
        return Payload(rows: rows(from: cache, coverage: coverage, through: closedBefore),
                       span: lo...hi, truncated: false,
                       workingDirectories: workingDirectories(in: cache),
                       readStartedAt: Date(timeIntervalSince1970: Double(closedBefore)))
    }

    /// Rows for every CLOSED bucket that coverage does not already hold.
    ///
    /// 🔴 Cells are summed ACROSS transcript files first. `ScanCache.files` is
    /// keyed by path; rows have no file field. Emitting one row per file
    /// produces duplicate keys inside a single commit, and dedupe-on-read then
    /// keeps one file's share and discards the rest — a silent, permanent
    /// undercount in an artifact that cannot be recomputed.
    public static func rows(from cache: ScanCache, coverage: Coverage,
                            through closedBefore: Int) -> [HistoryRow] {
        let step = Int(Bucket.seconds)
        var totals: [HistoryRow.Key: TokenCounts] = [:]

        for (path, state) in cache.files {
            let project = projectDirectory(of: path)
            for (rawKey, byModel) in state.cells {
                guard let index = Int(rawKey) else { continue }
                let start = index * step
                // Closed only when the whole bucket lies behind the mark.
                guard start + step <= closedBefore else { continue }
                guard !coverage.contains(start) else { continue }
                for (model, counts) in byModel {
                    let key = HistoryRow.Key(bucket: start, project: project, model: model)
                    totals[key, default: .zero] += counts
                }
            }
        }

        return totals
            .map { HistoryRow(bucket: $0.key.bucket, project: $0.key.project,
                              model: $0.key.model, counts: $0.value) }
            .sorted { ($0.bucket, $0.project, $0.model) < ($1.bucket, $1.project, $1.model) }
    }

    /// Encoded folder → every `cwd` its cached files have named.
    static func workingDirectories(in cache: ScanCache) -> [String: Set<String>] {
        cache.files.reduce(into: [:]) {
            $0[projectDirectory(of: $1.key), default: []].formUnion($1.value.workingDirectories ?? [])
        }
    }

    /// The encoded project directory a transcript path sits under. Session and
    /// subagent transcripts nest below it, so this is not simply the parent.
    static func projectDirectory(of path: String) -> String {
        let parts = path.split(separator: "/").map(String.init)
        guard let index = parts.firstIndex(of: "projects"), index + 1 < parts.count else {
            return parts.dropLast().last ?? "unknown"
        }
        return parts[index + 1]
    }
}
