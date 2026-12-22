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
    let url = FileManager.default.temporaryDirectory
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
    let writer = HistoryWriter(store: HistoryStore(directory: directory), schedule: claimSchedule)
    let closedSince = openBucket() - claimStep
    let read = HistoryFill.Result(
        rows: [claimCell(closedSince)], truncated: false, filesOpened: 1, workingDirectories: [:],
        readStartedAt: Date(timeIntervalSince1970: Double(closedSince + 60)))

    await writer.commit(payload: .init(fill: read, span: (closedSince - 4 * claimStep)...closedSince),
                        filledBy: "fill", observation: nil)

    #expect(await writer.currentCoverage().ranges == [(closedSince - 4 * claimStep)...(closedSince - claimStep)])
}

@Test func aFillSaysWhenItsReadBegan() throws {
    let directory = try claimDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let before = Date()
    let read = try HistoryFill(rootURL: directory).cells(inBuckets: 0...claimStep)
    let began = try #require(read.readStartedAt)
    #expect(began >= before && began <= Date())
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
    let lastClosed = openBucket() - claimStep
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
