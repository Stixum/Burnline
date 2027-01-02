import Testing
import Foundation
@testable import BurnlineCore

// One rule: the archive never claims, closes or replaces what was not read.
// A claimed bucket is never read again and a window row is written once, so
// each of these was a permanent hole with no gap flagged (review 2026-12-21,
// BL-2, BL-4, BL-6 and BL-8).

// MARK: - Fixtures

private let claimStep = Int(Bucket.seconds)
private let claimSchedule = ResetSchedule(weekday: 5, hour: 9, minute: 0,
                                          timeZone: TimeZone(identifier: "UTC")!)

private func claimDirectory() throws -> URL {
    let url = Scratch.root
        .appendingPathComponent("burnline-claim-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// The bucket being filled right now. Everything here is relative to the real
/// clock, because the writer takes its own.
private func openBucket() -> Int { Bucket.key(for: Date()) * claimStep }

private func claimCell(_ bucket: Int, output: Int = 1) -> HistoryRow {
    HistoryRow(bucket: bucket, project: "bus-times", model: "claude-opus-5",
               counts: TokenCounts(output: output))
}

private func cacheHolding(_ outputs: [Int: Int]) -> ScanCache {
    var state = FileState()
    for (bucket, output) in outputs {
        state.cells[String(bucket / claimStep)] = ["claude-opus-5": TokenCounts(output: output)]
    }
    var cache = ScanCache()
    cache.files = ["/p/projects/-x-bus-times/a.jsonl": state]
    return cache
}

/// One 60-second flush, as `UsageStore.flushHistory` runs it.
private func flush(_ cache: ScanCache, into writer: HistoryWriter) async {
    let payload = HistoryArchive.payload(from: cache, coverage: await writer.currentCoverage(),
                                         through: Int(Date().timeIntervalSince1970))
    await writer.commit(payload: payload, filledBy: "scan", observation: nil)
}

private func setAsideWindows(in directory: URL) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasPrefix("windows.jsonl.before-") }
}

// MARK: - BL-4: a folder that could not be read

@Test func aFillThatOpenedNoTranscriptsClaimsNothing() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let writer = HistoryWriter(store: HistoryStore(directory: directory), schedule: claimSchedule)
    let range = (openBucket() - 40 * claimStep)...(openBucket() - claimStep)

    // `~/.claude/projects` on a disk that is not mounted yet.
    let read = try HistoryFill(rootURL: directory.appendingPathComponent("not-mounted"))
        .cells(inBuckets: range)
    await writer.commit(payload: .init(fill: read, span: range), filledBy: "fill", observation: nil)

    #expect(await writer.currentCoverage().ranges.isEmpty)
}

// MARK: - BL-8: a bucket that closed during the read

@Test func aBucketStillOpenWhenTheReadBeganIsNotClaimed() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let closedSince = openBucket() - claimStep
    // Ten minutes after it closed, so only the read's start can hold it back.
    let now = Date(timeIntervalSince1970: Double(closedSince + claimStep + 600))
    let writer = HistoryWriter(store: HistoryStore(directory: directory), schedule: claimSchedule, clock: { now })
    let read = HistoryFill.Result(
        rows: [claimCell(closedSince)], truncated: false, filesOpened: 1, workingDirectories: [:],
        readStartedAt: Date(timeIntervalSince1970: Double(closedSince + 300)))

    await writer.commit(payload: .init(fill: read, span: (closedSince - 4 * claimStep)...closedSince),
                        filledBy: "fill", observation: nil)

    #expect(await writer.currentCoverage().ranges == [(closedSince - 4 * claimStep)...(closedSince - claimStep)])
}

/// Before the first file, not after the last: the read is what takes the time.
@Test func aFillSaysWhenItsReadBegan() throws {
    let mac = ClockMac()
    mac.session("a", at: Date(), [(Date(), 5)])
    let seen = FirstReport()
    let before = Date()
    let read = try HistoryFill(rootURL: mac.root).cells(inBuckets: openBucket()...openBucket()) { _ in
        seen.record(Date())
        Thread.sleep(forTimeInterval: 0.02)
    }
    let began = try #require(read.readStartedAt)
    #expect(read.filesOpened == 1)
    #expect(began >= before && began <= seen.first)
}

private final class FirstReport: @unchecked Sendable {
    private(set) var first = Date.distantFuture
    func record(_ date: Date) { first = min(first, date) }
}

// MARK: - BL-6: a week file that could not be read

@Test func aRewriteRefusesAWeekFileItCannotRead() throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = HistoryStore(directory: directory)
    let bucket = openBucket() - 40 * claimStep
    try store.append(rows: [claimCell(bucket, output: 7)])
    let file = directory.appendingPathComponent(HistoryFileName.forBucket(bucket))
    let original = try Data(contentsOf: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)

    #expect(throws: (any Error).self) {
        try store.replaceRows(in: bucket...bucket, where: { _ in true }, with: [claimCell(bucket)])
    }

    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    #expect(try Data(contentsOf: file) == original)
}

// MARK: - BL-2: a clock that was ahead

/// An archive whose last flush ran with the clock three days ahead: the usage
/// up to an hour ago is archived, and everything from there to three days from
/// now is claimed.
private func archiveClaimedAhead(_ directory: URL, anchor: Date?) throws -> (HistoryStore, Int) {
    let store = HistoryStore(directory: directory)
    let stepped = openBucket() - 4 * claimStep
    try store.append(rows: [claimCell(stepped - claimStep, output: 100)])
    try store.appendCoverage(CoverageRecord(from: stepped - 40 * claimStep,
                                            through: stepped - claimStep, filledBy: "scan"))
    try store.appendCoverage(CoverageRecord(from: stepped, through: stepped + 3 * 96 * claimStep,
                                            filledBy: "scan"))
    if let anchor { try store.saveManifest(HistoryManifest(lastObservedReset: anchor)) }
    return (store, stepped)
}

@Test func usageAfterAClockThatWasAheadIsArchivedOnceItIsRight() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let (store, stepped) = try archiveClaimedAhead(directory, anchor: Date().addingTimeInterval(2 * 86_400))
    // Work done since, in buckets the wrong clock had already claimed.
    let cache = cacheHolding([stepped - claimStep: 100, stepped: 200, stepped + 2 * claimStep: 300])

    // The first flush withdraws the claim, the second archives.
    let writer = HistoryWriter(store: store, schedule: claimSchedule)
    await flush(cache, into: writer)
    await flush(cache, into: writer)

    let rows = try store.rows(in: Date(timeIntervalSince1970: 0)...Date()).rows
    #expect(rows.reduce(0) { $0 + $1.counts.output } == 600)
    let lastClosed = (Bucket.key(for: Date() - HistoryWriter.settlingTime) - 1) * claimStep
    #expect(await writer.currentCoverage().ranges == [(stepped - 40 * claimStep)...lastClosed])
    // From the log too, or a relaunch would claim it all again.
    #expect(try store.loadCoverage().ranges == [(stepped - 40 * claimStep)...lastClosed])
}

/// The log keeps the claim that was taken back. A later second of clock drift
/// must not find it again and withdraw everything claimed since.
@Test func aClaimTakenBackOnceDoesNotTakeNewerOnesWithIt() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let (store, stepped) = try archiveClaimedAhead(directory, anchor: Date().addingTimeInterval(2 * 86_400))
    let open = openBucket()
    try store.appendCoverage(CoverageRecord(from: stepped, through: stepped + 3 * 96 * claimStep,
                                            filledBy: "clock", withdrawn: true))
    try store.appendCoverage(CoverageRecord(from: stepped, through: open - claimStep, filledBy: "scan"))
    // Claimed a moment before the clock was set back into this bucket.
    try store.appendCoverage(CoverageRecord(from: open, through: open, filledBy: "scan"))

    let writer = HistoryWriter(store: store, schedule: claimSchedule)
    await writer.commit(payload: .init(rows: [], span: nil), filledBy: "scan", observation: nil)

    #expect(await writer.currentCoverage().ranges == [(stepped - 40 * claimStep)...(open - claimStep)])
}

/// A first launch under a wrong clock claims 31 days in one line. Only what
/// the scan cache still holds is taken back, or the older weeks would show a
/// gap until the next launch.
@Test func aLongClaimIsTakenBackOnlyAsFarAsTheCacheReaches() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = HistoryStore(directory: directory)
    let open = openBucket()
    try store.appendCoverage(CoverageRecord(from: open - 30 * 96 * claimStep, through: open + 96 * claimStep,
                                            filledBy: "fill"))
    try store.saveManifest(HistoryManifest(lastObservedReset: Date().addingTimeInterval(86_400)))

    let writer = HistoryWriter(store: store, schedule: claimSchedule)
    await writer.commit(payload: .init(rows: [], span: nil), filledBy: "scan", observation: nil)

    let coverage = await writer.currentCoverage()
    #expect(coverage.contains(open - 14 * 96 * claimStep))
    #expect(!coverage.contains(open - 12 * 96 * claimStep))
}

/// With no reset ever seen there is no server time to check the clock
/// against, so only what the next launch can still re-read is withdrawn.
@Test func withNoResetEverSeenOnlyARebuildableClaimIsWithdrawn() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let (store, stepped) = try archiveClaimedAhead(directory, anchor: nil)
    let writer = HistoryWriter(store: store, schedule: claimSchedule)
    await flush(ScanCache(), into: writer)
    #expect(await !writer.currentCoverage().contains(stepped))

    let far = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: far) }
    let farStore = HistoryStore(directory: far)
    try farStore.appendCoverage(CoverageRecord(from: stepped, through: stepped + 60 * 96 * claimStep,
                                               filledBy: "scan"))
    let farWriter = HistoryWriter(store: farStore, schedule: claimSchedule)
    await flush(ScanCache(), into: farWriter)
    #expect(await farWriter.currentCoverage().contains(stepped))
}

/// 🔴 The opposite fault. A clock that is BEHIND makes the whole true archive
/// look like the future. A reset Anthropic reported is server time: a week
/// before it has certainly passed, so a clock earlier than that is the wrong
/// one and nothing is touched.
@Test func aClockThatIsBehindWithdrawsNothing() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let (store, _) = try archiveClaimedAhead(directory, anchor: Date().addingTimeInterval(8 * 86_400))
    try store.appendWindows([weekEnding(in: 86_400)])
    let before = try store.loadCoverage()
    let writer = HistoryWriter(store: store, schedule: claimSchedule)

    await flush(ScanCache(), into: writer)

    #expect(await writer.currentCoverage() == before)
    #expect(try store.loadWindows().count == 1)
    #expect(try setAsideWindows(in: directory).isEmpty)
}

private func weekEnding(in seconds: TimeInterval) -> WindowRow {
    let end = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + seconds).rounded())
    return WindowRow(start: end.addingTimeInterval(-7 * 86_400), end: end, counts: TokenCounts(output: 9),
                     finalPercent: 40, finalPercentAt: Date(timeIntervalSince1970: 0),
                     finalPercentSource: "live", boundsSource: .observed, observedResetsAt: end)
}

/// Rows are written once, so a week closed early kept its half-week totals
/// for good. The old file is kept beside the new one.
@Test func aWeekClosedBeforeItEndedIsReopenedAndTheOldFileKept() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = HistoryStore(directory: directory)
    let early = weekEnding(in: 3 * 86_400)
    let ended = weekEnding(in: 3 * 86_400 - 7 * 86_400)
    try store.appendWindows([ended, early])
    let original = try Data(contentsOf: directory.appendingPathComponent("windows.jsonl"))
    let writer = HistoryWriter(store: store, schedule: claimSchedule)

    await flush(ScanCache(), into: writer)

    #expect(try store.loadWindows() == [ended])
    let kept = try setAsideWindows(in: directory)
    #expect(kept.count == 1)
    #expect(try kept.first.map { try Data(contentsOf: $0) } == original)

    // Once, not on every flush.
    await flush(ScanCache(), into: writer)
    #expect(try setAsideWindows(in: directory).count == 1)
}

/// A week that has ended stays put, to the minute the two reset sources can
/// differ by. Only one that is still running goes.
@Test func aWeekThatHasJustEndedIsNotReopened() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = HistoryStore(directory: directory)
    let base = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded())
    let weeks = [-7 * 86_400 - 1, -1, 59, 7 * 86_400].map { (offset: TimeInterval) -> WindowRow in
        var row = weekEnding(in: 0)
        row.end = base.addingTimeInterval(offset)
        row.start = row.end.addingTimeInterval(-7 * 86_400)
        return row
    }
    try store.appendWindows(weeks)

    let writer = HistoryWriter(store: store, schedule: claimSchedule, clock: { base })
    await writer.commit(payload: .init(rows: [], span: nil), filledBy: "scan", observation: nil)

    #expect(try store.loadWindows() == Array(weeks.dropLast()))
}

/// A line a newer build wrote, or a damaged one, is not this build's to drop.
@Test func reopeningAWeekKeepsTheLinesItCannotRead() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = HistoryStore(directory: directory)
    let ended = weekEnding(in: -4 * 86_400)
    try store.appendWindows([ended])
    let file = directory.appendingPathComponent("windows.jsonl")
    let unreadable = #"{"kind":"from-a-newer-build","end":"soon"}"#
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data((unreadable + "\n").utf8))
    try handle.close()
    try store.appendWindows([weekEnding(in: 3 * 86_400)])

    let writer = HistoryWriter(store: store, schedule: claimSchedule)
    await writer.commit(payload: .init(rows: [], span: nil), filledBy: "scan", observation: nil)

    #expect(try store.loadWindows() == [ended])
    #expect(try String(contentsOf: file, encoding: .utf8).split(separator: "\n").contains { $0 == unreadable })
}

// MARK: - The whole path under a wrong clock

/// A Mac with real transcripts, the real scanner, fill and writer, and a clock
/// that can be wrong. `ahead` is how far, in seconds.
private final class ClockMac {
    let root = Scratch.root
        .appendingPathComponent("burnline-clock-\(UUID().uuidString)")
    var store: HistoryStore { HistoryStore(directory: root.appendingPathComponent("history")) }
    /// `scan-cache.json`: it outlives a relaunch.
    var cache = ScanCache()

    init() { try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }

    @discardableResult
    func session(_ name: String, at modified: Date, _ records: [(at: Date, output: Int)]) -> URL {
        let file = root.appendingPathComponent("projects/-x-bus-times/\(name).jsonl")
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        let formatter = ISO8601DateFormatter()
        let lines = records.map {
            #"{"type":"assistant","timestamp":"\#(formatter.string(from: $0.at))","message":{"model":"claude-opus-5","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":\#($0.output)}}}"#
        }
        try? (lines.joined(separator: "\n") + "\n").write(to: file, atomically: true, encoding: .utf8)
        try? FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        return file
    }

    func writer(ahead: TimeInterval) -> HistoryWriter {
        HistoryWriter(store: store, schedule: claimSchedule, clock: { Date().addingTimeInterval(ahead) })
    }

    /// `UsageStore.refresh`, twice: a repair withdraws, then restates.
    func scanAndFlush(_ writer: HistoryWriter, ahead: TimeInterval) async throws {
        for _ in 0..<2 {
            let now = Date().addingTimeInterval(ahead)
            cache = try TranscriptScanner(rootURL: root).scan(cache: cache, now: now)
            let payload = HistoryArchive.payload(from: cache, coverage: await writer.currentCoverage(),
                                                 through: Int(now.timeIntervalSince1970))
            await writer.commit(payload: payload, filledBy: "scan", observation: nil)
        }
    }

    /// `UsageStore.startHistoryFill`.
    func fill(_ writer: HistoryWriter, ahead: TimeInterval) async throws {
        let now = Date().addingTimeInterval(ahead)
        let fill = HistoryFill(rootURL: root, clock: { Date().addingTimeInterval(ahead) })
        let horizon = Int(now.addingTimeInterval(-HistoryWriter.fillHorizon).timeIntervalSince1970)
        for range in await writer.currentCoverage().uncovered(from: horizon, through: Int(now.timeIntervalSince1970)) {
            await writer.commit(payload: .init(fill: try fill.cells(inBuckets: range), span: range),
                                filledBy: "fill", observation: nil)
        }
    }

    func archived(_ bucket: Int) throws -> Int {
        let at = Date(timeIntervalSince1970: Double(bucket))
        return try store.rows(in: at...at).rows.reduce(0) { $0 + $1.counts.output }
    }

    /// One bucket ten days ago, shared by a session still in use and a
    /// subagent that finished then. The archive stops twelve days ago.
    func twoSessionsTenDaysAgo() throws -> (bucket: Int, finished: URL) {
        let bucket = openBucket() - 10 * 96 * claimStep
        let then = Date(timeIntervalSince1970: Double(bucket + 60))
        try store.appendCoverage(CoverageRecord(from: bucket - 10 * 96 * claimStep,
                                                through: bucket - 2 * 96 * claimStep, filledBy: "scan"))
        session("long", at: Date(), [(then, 1_000), (Date().addingTimeInterval(-3_600), 1)])
        return (bucket, session("finished", at: then, [(then, 300)]))
    }
}

/// 🔴 A scan under a clock ten days ahead trims the long session's old cells
/// but keeps its offset, so they were never read again. The repair then put
/// the finished session's 300 over the 1,300 the launch fill had archived.
@Test func aRepairAfterARestartUnderAWrongClockKeepsTheWholeBucket() async throws {
    let mac = ClockMac()
    let bucket = try mac.twoSessionsTenDaysAgo().bucket
    let ahead: TimeInterval = 10 * 86_400
    let wrong = mac.writer(ahead: ahead)
    try await mac.fill(wrong, ahead: ahead)
    try await mac.scanAndFlush(wrong, ahead: ahead)
    #expect(try mac.archived(bucket) == 1_300)

    let right = mac.writer(ahead: 0)
    try await mac.scanAndFlush(right, ahead: 0)
    #expect(await right.currentCoverage().contains(bucket))
    #expect(try mac.archived(bucket) == 1_300)
    #expect(mac.cache.tokens(from: .distantPast, to: Date())
        == ScanCache.cold(mac.root).tokens(from: .distantPast, to: Date()))
}

/// Nothing is withdrawn here: the false claim lies weeks ahead of the gap. The
/// first flush claimed the gap from the trimmed cache, and the launch fill's
/// whole rows were then dropped as already archived.
@Test func aGapIsNotClaimedFromACacheAWrongClockTrimmed() async throws {
    let mac = ClockMac()
    let (bucket, _) = try mac.twoSessionsTenDaysAgo()
    let ahead: TimeInterval = 60 * 86_400
    let then = Date(timeIntervalSince1970: Double(bucket + 60))
    // Used under the wrong clock, so its file is dated by it.
    mac.session("long", at: Date().addingTimeInterval(ahead),
                [(then, 1_000), (Date().addingTimeInterval(ahead - 3_600), 1)])
    try await mac.scanAndFlush(mac.writer(ahead: ahead), ahead: ahead)

    let right = mac.writer(ahead: 0)
    try await mac.scanAndFlush(right, ahead: 0)
    try await mac.fill(right, ahead: 0)
    #expect(await right.currentCoverage().contains(bucket))
    #expect(try mac.archived(bucket) == 1_300)
}

/// A transcript deleted since cannot be read again. What it left in the
/// archive is all there is.
@Test func aRepairDoesNotShrinkABucketWhoseTranscriptIsGone() async throws {
    let mac = ClockMac()
    let (bucket, finished) = try mac.twoSessionsTenDaysAgo()
    let ahead: TimeInterval = 10 * 86_400
    try await mac.fill(mac.writer(ahead: ahead), ahead: ahead)
    #expect(try mac.archived(bucket) == 1_300)

    try FileManager.default.removeItem(at: finished)
    let right = mac.writer(ahead: 0)
    try await mac.scanAndFlush(right, ahead: 0)
    #expect(await right.currentCoverage().contains(bucket))
    #expect(try mac.archived(bucket) == 1_300)
}

/// Growth still lands, field by field: a bucket read while it was filling is
/// the ordinary reason to write a row twice.
@Test func aRestatedRowOnlyEverGrows() async throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = HistoryStore(directory: directory)
    let bucket = openBucket() - 4 * claimStep
    var partial = claimCell(bucket, output: 100)
    partial.cacheRead = 50
    try store.append(rows: [partial])
    var again = claimCell(bucket, output: 200)
    again.cacheRead = 10

    let writer = HistoryWriter(store: store, schedule: claimSchedule)
    // The same figures again are not a second line.
    let file = directory.appendingPathComponent(HistoryFileName.forBucket(bucket))
    let once = try Data(contentsOf: file)
    await writer.commit(payload: .init(rows: [partial], span: nil), filledBy: "scan", observation: nil)
    #expect(try Data(contentsOf: file) == once)

    await writer.commit(payload: .init(rows: [again], span: bucket...bucket), filledBy: "scan", observation: nil)

    let at = Date(timeIntervalSince1970: Double(bucket))
    #expect(try store.rows(in: at...at).rows.map(\.counts) == [TokenCounts(output: 200, cacheRead: 50)])
}

/// A clock a couple of days behind still falls inside the last reset's week, so
/// it is believed, and the newest days are taken back. They must all return
/// once it is right: cells, coverage and the week that had ended.
@Test func aClockAFewDaysBehindCostsNothingOnceItIsRight() async throws {
    let mac = ClockMac()
    let reset = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded() - 86_400)
    for days in 0..<14 {
        let at = Date().addingTimeInterval(-Double(days) * 86_400 - 3_600)
        mac.session("day-\(days)", at: at, [(at, 100 + days)])
    }
    let first = mac.writer(ahead: 0)
    await first.observe(TrackingEntry(percent: 40, at: reset.addingTimeInterval(-3_600), resetsAt: reset))
    try await mac.fill(first, ahead: 0)
    try await mac.scanAndFlush(first, ahead: 0)
    let everything = Date(timeIntervalSince1970: 0)...Date().addingTimeInterval(86_400)
    let rows = try mac.store.rows(in: everything).rows
    let coverage = await first.currentCoverage().ranges
    let weeks = try mac.store.loadWindows()
    #expect(rows.count == 14)
    #expect(weeks.contains { $0.finalPercent == 40 })

    let behind: TimeInterval = -2 * 86_400
    let wrong = mac.writer(ahead: behind)
    try await mac.fill(wrong, ahead: behind)
    try await mac.scanAndFlush(wrong, ahead: behind)
    #expect(await wrong.currentCoverage().ranges != coverage)
    #expect(try mac.store.loadWindows() != weeks)

    let right = mac.writer(ahead: 0)
    try await mac.scanAndFlush(right, ahead: 0)
    try await mac.fill(right, ahead: 0)
    try await mac.scanAndFlush(right, ahead: 0)
    #expect(try mac.store.rows(in: everything).rows == rows)
    // Everything it held. A slow clock's fill reaches further back, so more is fine.
    let (from, through) = (try #require(coverage.first).lowerBound, try #require(coverage.last).upperBound)
    #expect(await right.currentCoverage().uncovered(from: from, through: through).isEmpty)
    #expect(try mac.store.loadWindows().sorted { $0.end < $1.end } == weeks.sorted { $0.end < $1.end })
}

private extension ScanCache {
    static func cold(_ root: URL) -> ScanCache {
        (try? TranscriptScanner(rootURL: root).scan(cache: ScanCache(), now: Date())) ?? ScanCache()
    }
}

/// The cache as a build before the marker left it: nobody knows what it lost,
/// so it is read again, once. After that an unchanged file is left alone.
@Test func aCacheThatCannotSayWhatItLostIsReadAgainOnce() throws {
    let mac = ClockMac()
    mac.session("a", at: Date(), [(Date().addingTimeInterval(-20 * 86_400), 7),
                                  (Date().addingTimeInterval(-3_600), 5)])
    let scanner = TranscriptScanner(rootURL: mac.root)
    let now = Date()
    let whole = try scanner.scan(cache: ScanCache(), now: now)
    #expect(whole.files.count == 1)

    var old = whole
    old.trimmedBefore = nil
    for path in old.files.keys { old.files[path]?.cells = [:] }
    #expect(try scanner.scan(cache: old, now: now) == whole)

    var marked = whole
    for path in marked.files.keys { marked.files[path]?.cells = [:] }
    #expect(try scanner.scan(cache: marked, now: now.addingTimeInterval(60)) == marked)
}

/// The marker moves only when cells go, or an idle Mac would save the whole
/// cache every quarter hour.
@Test func theCacheIsMarkedOnlyWhenItLosesCells() {
    let now = Date()
    var state = FileState(modifiedAt: now, size: 1, offset: 1)
    let old = Bucket.key(for: now.addingTimeInterval(-3 * 86_400))
    state.cells = [String(old): ["claude-opus-5": TokenCounts(output: 1)]]
    let whole = ScanCache(files: ["a.jsonl": state], trimmedBefore: 0)

    var untouched = whole
    untouched.evict(before: now.addingTimeInterval(-4 * 86_400))
    #expect(untouched == whole)

    var trimmed = whole
    let cutoff = now.addingTimeInterval(-2 * 86_400)
    trimmed.evict(before: cutoff)
    #expect(trimmed.trimmedBefore == Bucket.key(for: cutoff))
    #expect(trimmed.isWhole(from: cutoff))
    #expect(!trimmed.isWhole(from: cutoff.addingTimeInterval(-Bucket.seconds)))
}

@Test func aRewriteRefusesAWindowsFileItCannotRead() throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = HistoryStore(directory: directory)
    try store.appendWindows([weekEnding(in: -86_400)])
    let file = directory.appendingPathComponent("windows.jsonl")
    let original = try Data(contentsOf: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
    #expect(throws: (any Error).self) { try store.replaceWindows([]) }
    try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
    #expect(try Data(contentsOf: file) == original)
}

/// With nothing old enough to trim, the cache still says it is whole. Unsaid,
/// every 60-second scan would be a cold one.
@Test func aScanThatTrimmedNothingIsNotRepeatedFromZero() throws {
    let mac = ClockMac()
    mac.session("a", at: Date(), [(Date().addingTimeInterval(-3_600), 5)])
    let scanner = TranscriptScanner(rootURL: mac.root)
    let now = Date()
    var cache = try scanner.scan(cache: ScanCache(), now: now)
    #expect(cache.files.count == 1)
    for path in cache.files.keys { cache.files[path]?.cells = [:] }
    #expect(try scanner.scan(cache: cache, now: now.addingTimeInterval(60)) == cache)
}

// MARK: - The withdrawal record

@Test func aWithdrawalRemovesWhatCameBeforeItAndNotWhatComesAfter() {
    let b = 1_786_924_800
    func at(_ n: Int) -> Int { b + n * claimStep }
    let claim = CoverageRecord(from: at(0), through: at(9), filledBy: "scan")
    let withdrawal = CoverageRecord(from: at(4), through: at(20), filledBy: "clock", withdrawn: true)
    #expect(Coverage(records: [claim, withdrawal]).ranges == [at(0)...at(3)])
    #expect(Coverage(records: [withdrawal, claim]).ranges == [at(0)...at(9)])

    let middle = CoverageRecord(from: at(4), through: at(5), filledBy: "clock", withdrawn: true)
    #expect(Coverage(records: [claim, middle]).ranges == [at(0)...at(3), at(6)...at(9)])
    let again = CoverageRecord(from: at(4), through: at(5), filledBy: "scan")
    #expect(Coverage(records: [claim, middle, again]).ranges == [at(0)...at(9)])
}

/// An ordinary claim's line is what 1.11 writes, byte for byte in its fields.
@Test func anOrdinaryClaimDoesNotMentionWithdrawal() throws {
    let line = try JSONEncoder().encode(CoverageRecord(from: 0, through: 900, filledBy: "scan"))
    #expect(!String(decoding: line, as: UTF8.self).contains("withdrawn"))
}
