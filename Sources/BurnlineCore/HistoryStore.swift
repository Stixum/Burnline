import Foundation

/// All file I/O for `~/Library/Application Support/Burnline/history/`.
///
/// ```
/// manifest.json      version, last reset seen, parser version, recount to repeat
/// coverage.jsonl     which bucket ranges are archived
/// tracking.json      capture observations
/// windows.jsonl      one row per completed weekly window
/// projects.json      encoded transcript folder → project name, write-once
/// 2026-W33.jsonl     raw-token cells, one file per ISO week
/// ```
///
/// **Writes are at-least-once; reads deduplicate.** A crash between writing
/// rows and writing the coverage record leaves orphan rows behind, which a
/// later fill rewrites — coverage is the only duplicate guard at write time, so
/// `rows(in:)` resolves the collision on `(bucket, project, model)` with the
/// last occurrence winning. A bucket belongs to exactly one file
/// (`HistoryFileName` is a pure function of the bucket, in UTC), so file order
/// then line order makes "last" unambiguous. It also hardens the archive
/// against the hand-editing that a plain-text, spreadsheet-readable format
/// invites.
///
/// A `struct` rather than a class, matching `RateLimitStore`: under Swift 6 a
/// non-`Sendable` class handed to an actor and then used again by the caller is
/// a region-isolation error. That is also why the skipped-line count is
/// **returned** from `rows(in:)` rather than accumulated in a property —
/// mutable state is exactly what would block plain `Sendable` conformance, and
/// nothing needs it to persist.
public struct HistoryStore: Sendable {
    public let directory: URL

    /// Injected, never resolved from `ApplicationSupport` in here: every test
    /// must be able to point this somewhere disposable. Writing to the real
    /// archive from a test would corrupt an artifact that cannot be rebuilt,
    /// because Claude Code deletes transcripts after 30 days.
    public init(directory: URL) {
        self.directory = directory
    }

    // MARK: - JSON

    /// ⚠️ **Every encoder and decoder in this file comes from here.**
    ///
    /// A default `JSONEncoder` writes a `Date` as a reference-date `Double`, so
    /// `windows.jsonl` would carry `808617600` where the format calls for
    /// `"2026-08-15T12:00:00Z"` — unreadable to a human and useless in a
    /// spreadsheet, which is half the point of a plain-text archive. Pinning it
    /// in one shared place is what stops a later call site from quietly
    /// reintroducing the default.
    private enum JSON {
        static var encoder: JSONEncoder {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return encoder
        }

        static var decoder: JSONDecoder {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return decoder
        }
    }

    // MARK: - Cell rows

    /// Appends one complete, newline-terminated buffer per file.
    ///
    /// One buffer per file rather than one write per row: a partial line at the
    /// end of a cell file is indistinguishable from a corrupt one on read, and
    /// a single write keeps the window in which that can happen as small as the
    /// filesystem allows.
    public func append(rows: [HistoryRow]) throws {
        guard !rows.isEmpty else { return }
        createDirectory()

        var byFile: [String: [HistoryRow]] = [:]
        for row in rows { byFile[HistoryFileName.forBucket(row.bucket), default: []].append(row) }

        let encoder = JSON.encoder
        for (name, group) in byFile {
            var buffer = Data()
            for row in group {
                buffer.append(try encoder.encode(row))
                buffer.append(newline)
            }
            try appendData(buffer, to: directory.appendingPathComponent(name))
        }
    }

    /// Archived rows whose bucket falls inside `range`, deduplicated.
    ///
    /// `skipped` counts lines that would not decode. A corrupt line is never
    /// fatal — one bad line must not cost the rest of the archive — but a
    /// *silent* skip is how an archive quietly loses half of itself, so the
    /// count comes back for the diagnostic probe to report.
    public func rows(in range: ClosedRange<Date>) throws -> (rows: [HistoryRow], skipped: Int) {
        var resolved: [HistoryRow.Key: HistoryRow] = [:]
        var skipped = 0

        for name in HistoryFileName.forRange(from: range.lowerBound, to: range.upperBound) {
            let read: (values: [HistoryRow], skipped: Int) =
                decodeLines(at: directory.appendingPathComponent(name))
            skipped += read.skipped
            for row in read.values
            where range.contains(Date(timeIntervalSince1970: Double(row.bucket))) {
                // Last occurrence wins: file order, then line order.
                resolved[row.key] = row
            }
        }

        let sorted = resolved.values
            .sorted { ($0.bucket, $0.project, $0.model) < ($1.bucket, $1.project, $1.model) }
        return (sorted, skipped)
    }

    /// Throws when a cell file touching `range` is there and cannot be read.
    /// `rows(in:)` reads such a file as empty.
    func checkReadable(_ range: ClosedRange<Int>) throws {
        for name in HistoryFileName.forRange(from: Date(timeIntervalSince1970: Double(range.lowerBound)),
                                             to: Date(timeIntervalSince1970: Double(range.upperBound))) {
            let file = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) { _ = try Data(contentsOf: file) }
        }
    }

    /// Rewrites every cell file touching `range`: rows whose bucket is in
    /// `range` and accepted by `replaces` are dropped, and the given rows that
    /// pass the same test take their place. Each file is rewritten whole,
    /// atomically.
    ///
    /// ⚠️ The only non-append write to a cell file, and it exists for one job:
    /// restating cells a superseded `TranscriptParser` counted. Append cannot
    /// express it — dedupe-on-read keeps the last row per key, so an old key
    /// the new count no longer produces would survive, inflated, forever.
    ///
    /// A line that will not decode is kept byte for byte. It is skipped on
    /// read either way, and a rewrite is not the place to decide it is
    /// garbage.
    ///
    /// A crash part-way leaves some files restated and some not. Both are
    /// read correctly, and the caller has not yet recorded the heal, so the
    /// next launch restates them all again — the operation is idempotent.
    public func replaceRows(in range: ClosedRange<Int>, where replaces: (Int) -> Bool,
                            with rows: [HistoryRow]) throws {
        func inScope(_ bucket: Int) -> Bool { range.contains(bucket) && replaces(bucket) }

        var incoming: [String: [HistoryRow]] = [:]
        for row in rows where inScope(row.bucket) {
            incoming[HistoryFileName.forBucket(row.bucket), default: []].append(row)
        }
        let names = Set(HistoryFileName.forRange(
            from: Date(timeIntervalSince1970: Double(range.lowerBound)),
            to: Date(timeIntervalSince1970: Double(range.upperBound))
        )).union(incoming.keys)

        createDirectory()
        let decoder = JSON.decoder
        let encoder = JSON.encoder
        for name in names.sorted() {
            let file = directory.appendingPathComponent(name)
            // 🔴 Only a file that is not there may be started fresh. One that
            // exists and cannot be read (permissions, an I/O error) throws:
            // read as empty, it was replaced by the new rows alone.
            let existing = FileManager.default.fileExists(atPath: file.path)
                ? try Data(contentsOf: file) : Data()
            var buffer = Data()
            var dropped = false
            for line in existing.split(separator: newline) {
                if let row = try? decoder.decode(HistoryRow.self, from: Data(line)), inScope(row.bucket) {
                    dropped = true
                    continue
                }
                buffer.append(contentsOf: line)
                buffer.append(newline)
            }
            let added = incoming[name] ?? []
            guard dropped || !added.isEmpty else { continue }
            for row in added {
                buffer.append(try encoder.encode(row))
                buffer.append(newline)
            }
            try buffer.write(to: file, options: .atomic)
        }
    }

    // MARK: - Coverage

    public func appendCoverage(_ record: CoverageRecord) throws {
        createDirectory()
        var buffer = try JSON.encoder.encode(record)
        buffer.append(newline)
        try appendData(buffer, to: url("coverage.jsonl"))
    }

    /// Rebuilt from the log every time. An absent log is an empty archive, not
    /// an error — the first launch has nothing to read.
    public func loadCoverage() throws -> Coverage {
        let read: (values: [CoverageRecord], skipped: Int) = decodeLines(at: url("coverage.jsonl"))
        return Coverage(records: read.values)
    }

    // MARK: - Windows

    public func appendWindows(_ rows: [WindowRow]) throws {
        guard !rows.isEmpty else { return }
        createDirectory()
        let encoder = JSON.encoder
        var buffer = Data()
        for row in rows {
            buffer.append(try encoder.encode(row))
            buffer.append(newline)
        }
        try appendData(buffer, to: url("windows.jsonl"))
    }

    /// Rewrites `windows.jsonl` whole, atomically. A line that will not decode
    /// is kept byte for byte, as in `replaceRows`, and a file that exists but
    /// cannot be read throws.
    ///
    /// ⚠️ One of two non-append writes to a `.jsonl` in this directory (the
    /// other is `replaceRows`), used for two jobs: dropping rows whose GRID the
    /// app has stopped believing in, and restating the totals of rows a
    /// superseded parser counted. Append can express neither. Safe because `HistoryWriter`
    /// is the sole writer and calls this from inside the actor — but a caller
    /// reaching for this to "clean up" or "dedupe" is a caller about to lose a
    /// row that cannot be recomputed. Windows carry `finalPercent`, Anthropic's
    /// own figure, which nothing but `tracking.json` can reconstruct — and
    /// entries recorded before 2026-09-01 were pruned on write and are gone.
    public func replaceWindows(_ rows: [WindowRow]) throws {
        createDirectory()
        let encoder = JSON.encoder
        let decoder = JSON.decoder
        let file = url("windows.jsonl")
        let existing = FileManager.default.fileExists(atPath: file.path) ? try Data(contentsOf: file) : Data()
        var buffer = Data()
        for line in existing.split(separator: newline)
        where (try? decoder.decode(WindowRow.self, from: Data(line))) == nil {
            buffer.append(contentsOf: line)
            buffer.append(newline)
        }
        for row in rows {
            buffer.append(try encoder.encode(row))
            buffer.append(newline)
        }
        try buffer.write(to: file, options: .atomic)
    }

    /// `replaceWindows`, with the file as it was kept beside it first
    /// (`windows.jsonl.before-<epoch>-<id>`), never deleted. For dropping rows
    /// that carry Anthropic's own figure. Throws, changing nothing, when the
    /// copy cannot be made.
    public func replaceWindowsKeepingACopy(_ rows: [WindowRow]) throws {
        let stamp = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
        try FileManager.default.copyItem(at: url("windows.jsonl"), to: url("windows.jsonl.before-\(stamp)"))
        try replaceWindows(rows)
    }

    public func loadWindows() throws -> [WindowRow] {
        let read: (values: [WindowRow], skipped: Int) = decodeLines(at: url("windows.jsonl"))
        return read.values
    }

    // MARK: - Tracking

    /// Absent, unreadable **or from an incompatible version** all return a
    /// fresh default. Discarded, never migrated — the same doctrine as
    /// `ScanCache` and `RateLimitHighWater`.
    public func loadTracking() throws -> TrackingFile {
        guard let data = try? Data(contentsOf: url("tracking.json")),
              let file = try? JSON.decoder.decode(TrackingFile.self, from: data),
              file.isCompatible
        else { return TrackingFile() }
        return file
    }

    /// ⚠️ Never over an unread file. `tracking.json` is the only record of a
    /// mid-window re-grant and nothing can rebuild it, yet an unreadable or
    /// other-version file loads as empty — and saving one new entry over that
    /// destroyed the rest. Such a file is moved aside first
    /// (`tracking.json.unreadable-<epoch>-<id>`) and kept, never deleted. Here, not in
    /// `loadTracking`: the History window reads tracking too, and only
    /// `HistoryWriter` may change anything in `history/`.
    public func saveTracking(_ file: TrackingFile) throws {
        createDirectory()
        let target = url("tracking.json")
        // "Exists but cannot be read at all" (permissions, an I/O error) is
        // set aside too. Only a file that is not there may be written fresh:
        // testing `Data(contentsOf:)` alone let an unreadable file fall
        // through to the overwrite below.
        let readable = (try? Data(contentsOf: target))
            .flatMap { try? JSON.decoder.decode(TrackingFile.self, from: $0) }?.isCompatible == true
        if FileManager.default.fileExists(atPath: target.path), !readable {
            let stamp = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))"
            try FileManager.default.moveItem(at: target, to: url("tracking.json.unreadable-\(stamp)"))
        }
        try JSON.encoder.encode(file).write(to: target, options: .atomic)
    }

    // MARK: - Project names

    /// Same doctrine as `loadTracking`: absent, unreadable or incompatible is
    /// a fresh registry. Unlike tracking, nothing is lost by it — the writer
    /// re-seeds from `projectNames()`, which still holds every name assigned.
    public func loadProjects() -> ProjectRegistry {
        guard let data = try? Data(contentsOf: url("projects.json")),
              let registry = try? JSON.decoder.decode(ProjectRegistry.self, from: data),
              registry.isCompatible
        else { return ProjectRegistry() }
        return registry
    }

    public func saveProjects(_ registry: ProjectRegistry) throws {
        createDirectory()
        try JSON.encoder.encode(registry).write(to: url("projects.json"), options: .atomic)
    }

    /// Every project name any cell file holds: the evidence a new folder is
    /// seeded from. Reads every week file, so the writer asks once, lazily.
    public func projectNames() -> Set<String> {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil)) ?? []
        var names = Set<String>()
        for file in files where HistoryFileName.isWeekFile(file.lastPathComponent) {
            let read: (values: [HistoryRow], skipped: Int) = decodeLines(at: file)
            for row in read.values { names.insert(row.project) }
        }
        return names
    }

    // MARK: - Manifest

    /// 🔴 A manifest that is missing or cannot be read says nothing about who
    /// counted the cells, so it must not read as "before versioning" (nil): a
    /// heal would then REPLACE an archive whose totals are right, and lose the
    /// cells whose transcripts are gone.
    public func loadManifest() throws -> HistoryManifest {
        guard let data = try? Data(contentsOf: url("manifest.json")),
              let manifest = try? JSON.decoder.decode(HistoryManifest.self, from: data),
              manifest.isCompatible
        else { return HistoryManifest(parserVersion: TranscriptParser.firstWithTodaysTotals) }
        return manifest
    }

    public func saveManifest(_ manifest: HistoryManifest) throws {
        createDirectory()
        try JSON.encoder.encode(manifest).write(to: url("manifest.json"), options: .atomic)
    }

    /// Advances only for a non-nil, strictly later instant. Nil never clears.
    ///
    /// Both halves matter. A launch fill commits before any capture has landed,
    /// so it passes nil — and if nil cleared the anchor, every past window's
    /// bounds would lose the only thing they can be rolled back from. And the
    /// anchor moving *backwards* would re-date windows that were already
    /// written against a later reset.
    public func advanceAnchor(_ instant: Date?) throws {
        guard let instant else { return }
        var manifest = try loadManifest()
        if let current = manifest.lastObservedReset, current >= instant { return }
        manifest.lastObservedReset = instant
        try saveManifest(manifest)
    }

    /// Records which parser the archived cells were counted by. Load, set,
    /// save — so the anchor beside it is carried through untouched.
    public func recordParserVersion(_ version: Int) throws {
        var manifest = try loadManifest()
        guard manifest.parserVersion != version else { return }
        manifest.parserVersion = version
        manifest.recountAgain = nil
        try saveManifest(manifest)
    }

    /// Leaves the archive unmarked, so the recount runs once more at the next
    /// launch. After that second run it is marked as current either way.
    func recordRecountAgain(orVersion version: Int) throws {
        var manifest = try loadManifest()
        guard manifest.recountAgain != true else { return try recordParserVersion(version) }
        manifest.recountAgain = true
        try saveManifest(manifest)
    }

    // MARK: - Files

    private var newline: UInt8 { 0x0A }

    private func url(_ name: String) -> URL {
        directory.appendingPathComponent(name)
    }

    /// Best-effort, exactly like `ApplicationSupport.directory()`. A directory
    /// that cannot be created must not crash the app: the write that follows
    /// throws a real error the caller can log, and every load tolerates a
    /// missing file.
    private func createDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func appendData(_ data: Data, to url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else {
            try data.write(to: url, options: .atomic)
            return
        }
        let handle = try FileHandle(forUpdating: url)
        defer { try? handle.close() }
        // 🔴 A crash or a full disk mid-append leaves half a row and no
        // newline. Appending straight after it fuses the first new row onto
        // the fragment, and both are skipped as one undecodable line — a row
        // that was written whole, lost, and never refilled because coverage
        // marks its bucket archived. Close the torn line first: the fragment
        // is then skipped alone, which is the row that was already gone.
        let end = try handle.seekToEnd()
        var payload = data
        if end > 0 {
            try handle.seek(toOffset: end - 1)
            if try handle.read(upToCount: 1) != Data([newline]) {
                payload = Data([newline]) + data
            }
            try handle.seekToEnd()
        }
        try handle.write(contentsOf: payload)
    }

    /// One JSON value per line. A missing file is an empty result, never an
    /// error; a line that will not decode is counted and skipped. Blank lines
    /// are neither — the trailing newline every write ends with produces one.
    private func decodeLines<T: Decodable>(at url: URL) -> (values: [T], skipped: Int) {
        guard let data = try? Data(contentsOf: url) else { return ([], 0) }
        let decoder = JSON.decoder
        var values: [T] = []
        var skipped = 0
        for line in data.split(separator: newline, omittingEmptySubsequences: false) {
            guard !line.isEmpty else { continue }
            if let value = try? decoder.decode(T.self, from: Data(line)) {
                values.append(value)
            } else {
                skipped += 1
            }
        }
        return (values, skipped)
    }
}
