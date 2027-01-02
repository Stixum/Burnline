import Foundation

/// Reads transcripts over an arbitrary date range and produces archive rows.
///
/// 🔴 **Why this is not `TranscriptScanner`.** The scanner skips any file whose
/// mtime predates the 14-day `ScanCache` retention *before opening it*, then
/// calls `evict(before:)` at the end. Routed through it, a ranged fill would
/// read nothing outside 14 days and evict what it did read. But transcripts
/// survive 30 days (Claude Code's `cleanupPeriodDays` default), and the 15-to-30
/// day band is exactly what a gap fill has to reach. So this reads directly,
/// reusing the pure `TranscriptParser`, and never touches `ScanCache`.
public struct HistoryFill: Sendable {
    public let rootURL: URL

    /// No default root on purpose: a fill that silently walked the real
    /// transcripts is not something a test should be able to do by omission.
    public init(rootURL: URL) {
        self.init(rootURL: rootURL, clock: { Date() })
    }

    /// The Mac's clock. Only a test passes another one.
    private let clock: @Sendable () -> Date

    init(rootURL: URL, clock: @escaping @Sendable () -> Date) {
        self.rootURL = rootURL
        self.clock = clock
    }

    public struct Result: Equatable, Sendable {
        public let rows: [HistoryRow]
        /// True when no record was found at or before `from` — the transcripts
        /// that would have covered the start of the range are already deleted.
        /// This is what makes the resulting gap KNOWABLE rather than merely absent.
        public let truncated: Bool
        /// Files actually opened — pins the mtime lower bound in a test.
        public let filesOpened: Int
        /// Files and folders that could not be read. Their usage is missing
        /// from `rows`, and nothing else says so.
        public internal(set) var filesUnread = 0
        /// Encoded folder → the `cwd` values its transcripts named. `rows`
        /// carry the folder as `project`; `HistoryWriter` names them.
        public let workingDirectories: [String: Set<String>]
        /// When the read began. A bucket that closed after this was not read
        /// to its end, so `HistoryWriter` does not let it be claimed.
        public let readStartedAt: Date?

        public init(rows: [HistoryRow], truncated: Bool, filesOpened: Int) {
            self.init(rows: rows, truncated: truncated, filesOpened: filesOpened, workingDirectories: [:])
        }

        public init(rows: [HistoryRow], truncated: Bool, filesOpened: Int,
                    workingDirectories: [String: Set<String>], readStartedAt: Date? = nil) {
            self.readStartedAt = readStartedAt
            self.rows = rows
            self.truncated = truncated
            self.filesOpened = filesOpened
            self.workingDirectories = workingDirectories
        }
    }

    /// How far a fill has got, for a caller that has to sit through ~20 seconds
    /// of it and say something meaningful the whole time.
    ///
    /// ⚠️ `filesOpened` here counts candidates the fill has *finished with*, so
    /// it runs one ahead of `Result.filesOpened` for any file that could not be
    /// read. The divergence is deliberate and the two fields keep their own
    /// meanings: `Result.filesOpened` stays the narrow "files genuinely read",
    /// because a test uses it to pin the mtime bound, while progress must always
    /// reach its total — a bar that stops at 2,399 of 2,400 because one
    /// transcript was deleted mid-fill reads as exactly the hang this removes.
    /// The gap between enumerating and opening is now ~20 seconds wide, which is
    /// long enough for Claude Code's own cleanup to make that happen.
    public struct Progress: Equatable, Sendable {
        public let filesOpened: Int
        public let filesTotal: Int

        public init(filesOpened: Int, filesTotal: Int) {
            self.filesOpened = filesOpened
            self.filesTotal = filesTotal
        }

        /// Where a determinate bar sits, 0...1.
        ///
        /// Here rather than in a view body: a range with nothing to read still
        /// reports (see `cells(from:to:onProgress:)`), so the zero denominator
        /// is a real case and not a defensive guard. Clamped because the two
        /// counts are advanced by different rules — see the note above.
        public var fraction: Double {
            guard filesTotal > 0 else { return 0 }
            return min(1, Double(filesOpened) / Double(filesTotal))
        }
    }

    /// Records in `[from, to]`, folded into rows. Both bounds inclusive.
    ///
    /// ⚠️ An overload rather than a defaulted `onProgress`, for the same reason
    /// `ApplicationSupport.directory()` is one: a default argument generator is
    /// emitted into each *caller's* object file, so adding one renames the
    /// symbol every existing caller references and breaks incremental builds
    /// until an unrelated file is touched. It delegates, so there is one
    /// implementation rather than two that can drift.
    public func cells(from: Date, to: Date) throws -> Result {
        try cells(from: from, to: to, onProgress: { _ in })
    }

    /// As above, reporting after each candidate file is consumed.
    public func cells(from: Date, to: Date,
                      onProgress: @Sendable (Progress) -> Void) throws -> Result {
        let readStartedAt = clock()
        let reader = TranscriptReader(parser: TranscriptParser())
        let step = Int(Bucket.seconds)
        var totals: [Cell: TokenCounts] = [:]
        var directories: [String: Set<String>] = [:]
        var filesOpened = 0
        var oldest: Date?

        let (files, unreadable) = candidateFiles(from: from)
        var filesUnread = unreadable

        // Reported before anything is opened, so a caller gets a real
        // denominator up front instead of an indeterminate spinner — and so a
        // range with nothing to read reports at all. Silence there would
        // recreate the ambiguity this parameter exists to remove: no callback
        // cannot be told apart from a fill that never started.
        onProgress(Progress(filesOpened: 0, filesTotal: files.count))

        for (index, url) in files.enumerated() {
            // In a `defer` so a file that could not be read still advances the
            // count; see `Progress`.
            defer { onProgress(Progress(filesOpened: index + 1, filesTotal: files.count)) }

            guard let (parsed, _) = reader.read(url, from: 0, after: nil, tail: .parse) else {
                filesUnread += 1
                continue
            }
            filesOpened += 1

            // Every file examined, not just the ones that emit rows: the display
            // name a directory resolves to depends on which other directories
            // are in the set, so the set has to be the corpus, not the survivors.
            let directory = HistoryArchive.projectDirectory(of: url.path)
            directories[directory, default: []].formUnion(parsed.workingDirectories)

            for record in parsed.records {
                // Dating considers every record, in range or not: one that
                // PREDATES `from` proves the transcripts covering the start of
                // the range still exist, which is precisely what `truncated`
                // asks about.
                if record.timestamp < (oldest ?? .distantFuture) { oldest = record.timestamp }

                guard record.timestamp >= from, record.timestamp <= to else { continue }
                let cell = Cell(bucket: Bucket.key(for: record.timestamp) * step,
                                directory: directory,
                                model: record.model)
                totals[cell, default: .zero] += record.counts
            }
        }

        let rows = totals
            .map { HistoryRow(bucket: $0.key.bucket,
                              project: $0.key.directory,
                              model: $0.key.model,
                              counts: $0.value) }
            .sorted { ($0.bucket, $0.project, $0.model) < ($1.bucket, $1.project, $1.model) }

        // No record at all is truncated, not clean: nothing was found that
        // reaches the start, and claiming coverage never verified is the one
        // answer this archive cannot recover from.
        var result = Result(rows: rows,
                            truncated: (oldest ?? .distantFuture) > from,
                            filesOpened: filesOpened,
                            workingDirectories: directories,
                            readStartedAt: readStartedAt)
        result.filesUnread = filesUnread
        return result
    }

    /// Every record in the buckets a coverage range names, folded into rows.
    ///
    /// 🔴 **How a coverage range must be read.** Its bounds are bucket STARTS
    /// (`Coverage.uncovered`, `HistoryWriter.rangeToHeal`), while
    /// `cells(from:to:)` bounds record timestamps — so `to: range.upperBound`
    /// stops at the first instant of the last bucket, and the commit that
    /// follows claims the whole of it. That lost up to fifteen minutes at the
    /// end of every interior gap, permanently: a claimed bucket is never read
    /// again. This reads through the end of the last bucket and keeps only
    /// rows inside the range, so a record exactly on the next boundary — which
    /// belongs to the next bucket — never rides along.
    ///
    /// An overload pair rather than a defaulted `onProgress`; see
    /// `cells(from:to:)`.
    public func cells(inBuckets range: ClosedRange<Int>) throws -> Result {
        try cells(inBuckets: range, onProgress: { _ in })
    }

    /// As above, reporting after each candidate file is consumed.
    public func cells(inBuckets range: ClosedRange<Int>,
                      onProgress: @Sendable (Progress) -> Void) throws -> Result {
        let read = try cells(from: Date(timeIntervalSince1970: Double(range.lowerBound)),
                             to: Date(timeIntervalSince1970: Double(range.upperBound) + Bucket.seconds),
                             onProgress: onProgress)
        var result = Result(rows: read.rows.filter { range.contains($0.bucket) },
                            truncated: read.truncated,
                            filesOpened: read.filesOpened,
                            workingDirectories: read.workingDirectories,
                            readStartedAt: read.readStartedAt)
        result.filesUnread = read.filesUnread
        return result
    }

    /// Every file this range could possibly draw from, in enumeration order.
    ///
    /// Split out from the read loop so `filesTotal` is settled before the first
    /// file is opened: progress that discovers its own denominator as it goes
    /// can only drive an indeterminate bar, which is what the 20.4-second fill
    /// needed to stop doing. The extra pass costs a directory walk and one
    /// `stat` per file — nothing next to reading ~2,470 of them, and the `stat`
    /// was already being paid here.
    private func candidateFiles(from: Date) -> (files: [URL], unread: Int) {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var unread = 0
        let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles],
            // A folder that cannot be opened is otherwise skipped in silence.
            errorHandler: { _, _ in
                unread += 1
                return true
            }
        )

        var found: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                unread += 1
                continue
            }
            guard values.isRegularFile == true else { continue }

            // The one mtime bound that belongs here. mtime is the last append,
            // so every record in the file precedes it: a file untouched since
            // before the range began cannot hold one inside it. This keeps a
            // gap fill off most of ~2,470 files instead of opening all of them.
            //
            // ⚠️ Deliberately NOT the scanner's retention cutoff, which bounds
            // the other end — escaping that is the point of this type.
            //
            // It lives here rather than in the read loop so the progress total
            // counts files that will actually be read, not everything under the
            // root. A bar against the wrong denominator would crawl to 8% and
            // then finish, which is worse than no bar.
            guard (values.contentModificationDate ?? .distantPast) >= from else { continue }

            found.append(url)
        }
        return (found, unread)
    }

    /// 🔴 The aggregation identity, and it carries no file. Several transcripts
    /// in one project hitting the same 15-minute bucket is the common case
    /// (multiple terminals, plus subagent transcripts), so counts are summed
    /// ACROSS files before any row is emitted — identical to the flush path.
    /// Emit per file instead and dedupe-on-read keeps one file's share and
    /// silently discards the rest: a permanent undercount in an artifact that
    /// cannot be recomputed, because the transcripts behind it are deleted.
    ///
    /// Keyed by the *encoded* directory rather than the display name: names are
    /// resolved once, at the end, over the whole set.
    private struct Cell: Hashable {
        let bucket: Int
        let directory: String
        let model: String
    }
}
