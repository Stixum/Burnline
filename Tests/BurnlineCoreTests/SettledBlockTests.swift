import Testing
import Foundation
@testable import BurnlineCore

// BL-14. Claude Code writes a message to disk a little after the time the
// message carries: of 465 lines timed on 2026-12-29, half took under 3 seconds
// and the slowest took 81. A block claimed the moment it ended was never read
// again, so the late line was lost from History for good.

private let settleStep = Int(Bucket.seconds)
private let settleBlock = 1_798_761_600     // a block start: divisible by 900
private let settleSchedule = ResetSchedule(weekday: 5, hour: 9, minute: 0,
                                           timeZone: TimeZone(identifier: "UTC")!)

/// Seconds after `settleBlock` ended.
private func afterTheEnd(_ seconds: Int) -> Date {
    Date(timeIntervalSince1970: Double(settleBlock + settleStep + seconds))
}

private final class SettleClock: @unchecked Sendable {
    var now: Date
    init(_ now: Date) { self.now = now }
}

private struct SettleMac {
    let store: HistoryStore
    let writer: HistoryWriter
    let clock: SettleClock

    init() {
        let clock = SettleClock(afterTheEnd(0))
        store = HistoryStore(directory: Scratch.root.appendingPathComponent("burnline-settle-\(UUID().uuidString)"))
        writer = HistoryWriter(store: store, schedule: settleSchedule, clock: { clock.now })
        self.clock = clock
    }

    /// One flush, whose scan began `scanned` and whose commit ran `committed`.
    func flush(output: Int, scanned: Date, committed: Date, folder: String = "-x-bus-times") async {
        var state = FileState()
        state.cells[String(settleBlock / settleStep)] = ["claude-opus-5": TokenCounts(output: output)]
        let cache = ScanCache(files: ["/p/projects/\(folder)/a.jsonl": state])
        let payload = HistoryArchive.payload(from: cache, coverage: await writer.currentCoverage(),
                                             through: Int(scanned.timeIntervalSince1970))
        clock.now = committed
        await writer.commit(payload: payload, filledBy: "scan", observation: nil)
    }

    func output() throws -> Int {
        let at = Date(timeIntervalSince1970: Double(settleBlock))
        return try store.rows(in: at...at).rows.reduce(0) { $0 + $1.output }
    }
}

@Test func aLineThatReachesTheDiskAfterItsBlockEndedIsStillCounted() async throws {
    let mac = SettleMac()
    await mac.flush(output: 100, scanned: afterTheEnd(5), committed: afterTheEnd(5))
    #expect(await mac.writer.currentCoverage().ranges.isEmpty)
    await mac.flush(output: 1_000, scanned: afterTheEnd(130), committed: afterTheEnd(130))
    #expect(try mac.output() == 1_000)
}

/// Claude Code moves the transcript when a chat enters or leaves a worktree. A
/// block saved before it is closed would be saved again under the new folder,
/// and count twice for good.
@Test func aChatThatMovesWhileItsBlockSettlesIsCountedOnce() async throws {
    let mac = SettleMac()
    await mac.flush(output: 100, scanned: afterTheEnd(5), committed: afterTheEnd(5))
    await mac.flush(output: 100, scanned: afterTheEnd(130), committed: afterTheEnd(130), folder: "-x-recipes")
    #expect(try mac.output() == 100)
    #expect(await mac.writer.currentCoverage().ranges == [settleBlock...settleBlock])
}

@Test func aBlockIsClosedTwoMinutesAfterItEnds() async throws {
    let mac = SettleMac()
    await mac.flush(output: 100, scanned: afterTheEnd(119), committed: afterTheEnd(119))
    #expect(await mac.writer.currentCoverage().ranges.isEmpty)
    await mac.flush(output: 100, scanned: afterTheEnd(120), committed: afterTheEnd(120))
    #expect(await mac.writer.currentCoverage().ranges == [settleBlock...settleBlock])
}

/// A first scan can take minutes. What counts is when the files were read, not
/// when the result was saved.
@Test func theTwoMinutesAreCountedFromWhenTheScanBegan() async throws {
    let mac = SettleMac()
    await mac.flush(output: 100, scanned: afterTheEnd(10), committed: afterTheEnd(300))
    #expect(await mac.writer.currentCoverage().ranges.isEmpty)
    #expect(try mac.output() == 0)
}

/// The launch read has the same wait, from the same rule.
@Test func theLaunchReadWaitsTwoMinutesToo() async throws {
    let mac = SettleMac()
    func fill(_ began: Date) async {
        let read = HistoryFill.Result(
            rows: [HistoryRow(bucket: settleBlock, project: "bus-times", model: "claude-opus-5",
                              counts: TokenCounts(output: 1))],
            truncated: false, filesOpened: 1, workingDirectories: [:], readStartedAt: began)
        mac.clock.now = began.addingTimeInterval(30)
        await mac.writer.commit(payload: .init(fill: read, span: settleBlock...settleBlock),
                                filledBy: "fill", observation: nil)
    }
    await fill(afterTheEnd(119))
    #expect(await mac.writer.currentCoverage().ranges.isEmpty)
    await fill(afterTheEnd(120))
    #expect(await mac.writer.currentCoverage().ranges == [settleBlock...settleBlock])
}

/// A block an older version claimed the moment it ended is not "the future":
/// taking it back would open a gap on every update that lands in those minutes.
@Test func aBlockClaimedTheMomentItEndedIsNotTakenBack() async throws {
    let mac = SettleMac()
    try mac.store.appendCoverage(CoverageRecord(from: settleBlock, through: settleBlock, filledBy: "scan"))
    let clock = mac.clock
    let writer = HistoryWriter(store: mac.store, schedule: settleSchedule, clock: { clock.now })
    clock.now = afterTheEnd(20)
    await writer.commit(payload: .init(rows: [], span: nil), filledBy: "scan", observation: nil)
    #expect(await writer.currentCoverage().ranges == [settleBlock...settleBlock])
}
