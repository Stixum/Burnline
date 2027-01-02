import Testing
import Foundation
@testable import BurnlineCore

// MARK: - Fixtures

private func writerDirectory() -> URL {
    Scratch.root
        .appendingPathComponent("burnline-writer-\(UUID().uuidString)")
}

private let writerZone = TimeZone(identifier: "America/New_York")!

/// Thursday 09:00 — the shipped `BurnlineSettings` placeholder, which nothing
/// ever writes the real reset back over. Every anchored fixture below disagrees
/// with it deliberately: an implementation that falls back to the schedule
/// produces different bounds and fails, rather than passing quietly.
private let writerSchedule = ResetSchedule(weekday: 5, hour: 9, minute: 0, timeZone: writerZone)

private let writerStep = Int(Bucket.seconds)

private var writerCalendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = writerZone
    return calendar
}

/// Tuesday 2026-06-09 14:15 New York — not the placeholder's weekday, not its
/// time, and comfortably in the past so every fixture bucket is closed no
/// matter when the suite runs.
private let observedReset = writerCalendar.date(
    from: DateComponents(year: 2026, month: 6, day: 9, hour: 14, minute: 15))!

private func plusDays(_ days: Int, _ date: Date) -> Date {
    writerCalendar.date(byAdding: .day, value: days, to: date)!
}

private func epoch(_ date: Date) -> Int { Int(date.timeIntervalSince1970) }

/// The start of the bucket being written right now — never claimable.
private func fillingBucketStart() -> Int {
    Bucket.key(for: Date()) * writerStep
}

private func writerCell(_ bucket: Int, output: Int = 1) -> HistoryRow {
    HistoryRow(bucket: bucket, project: "Burnline", model: "claude-opus-5",
               counts: TokenCounts(output: output))
}

/// ⚠️ RAW lines across every cell file, deliberately not `rows(in:)` — the read
/// path deduplicates, so a writer that appends everything twice still returns
/// the right number of distinct keys.
private func rawCellLines(in directory: URL) throws -> Int {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    var lines = 0
    for name in names where name.hasSuffix(".jsonl") && name.contains("-W") {
        let text = try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
        lines += text.split(separator: "\n").count
    }
    return lines
}

/// Exactly the window that follows the observed reset: `[reset, reset + 7d)`,
/// covered bucket for bucket, with one cell inside it.
private func windowAfterTheReset() -> HistoryArchive.Payload {
    let from = epoch(observedReset)
    let through = epoch(plusDays(7, observedReset)) - writerStep
    return HistoryArchive.Payload(rows: [writerCell(from + writerStep, output: 9)],
                                  span: from...through)
}

/// The row that recorded the reset — the window *before* the anchor, so the one
/// after it is still unwritten.
private func rowThatObservedTheReset() -> WindowRow {
    WindowRow(start: plusDays(-7, observedReset), end: observedReset, counts: .zero,
              finalPercent: nil, finalPercentAt: nil, finalPercentSource: nil,
              boundsSource: .observed, observedResetsAt: observedReset)
}

/// ⚠️ A real reset instant carries a FRACTION. Measured on this machine:
/// `rate-limit-highwater.json` held `sevenDay.resetsAt: 1787295600.181`, and
/// the two capture sources disagree sub-second by design. Nothing rounds it
/// off before it becomes the anchor.
private let fractionalReset = observedReset.addingTimeInterval(0.181)

/// `[fractionalReset, fractionalReset + 7d)`, covered bucket for bucket.
///
/// A window owns the buckets whose START falls inside it, so a start a fraction
/// past a bucket boundary pushes the first owned bucket to the next one — hence
/// the `+ writerStep` rather than reusing `windowAfterTheReset()`.
private func windowAfterAFractionalReset() -> HistoryArchive.Payload {
    let from = epoch(observedReset) + writerStep
    let through = epoch(plusDays(7, observedReset))
    return HistoryArchive.Payload(rows: [writerCell(from, output: 9)], span: from...through)
}

/// A flush that found nothing new — the ordinary 60s case once the archive has
/// caught up.
private func nothingNew() -> HistoryArchive.Payload {
    HistoryArchive.Payload(rows: [], span: nil)
}

// MARK: - The clamp

@Test func theStillFillingBucketIsNeverClaimedAsCovered() async throws {
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let writer = HistoryWriter(store: HistoryStore(directory: dir), schedule: writerSchedule)

    // The fill is asked for everything "up to now" and does not clamp: its span
    // runs into the bucket still being written, and past it.
    let filling = fillingBucketStart()
    await writer.commit(
        payload: HistoryArchive.Payload(
            rows: [writerCell(filling - writerStep), writerCell(filling)],
            span: (filling - 2 * writerStep)...(filling + writerStep)),
        filledBy: "fill", observation: nil)

    let coverage = await writer.currentCoverage()
    #expect(coverage.contains(filling - 2 * writerStep))
    // Claim the filling bucket and the 60s flush skips it forever, because
    // `coverage.contains` is then true: up to 15 minutes of usage dropped on
    // every launch, permanently.
    #expect(!coverage.contains(filling))
    #expect(!coverage.contains(filling + writerStep))
}

@Test func aSpanThatClampsToNothingDoesNotCrashOrClaim() async throws {
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let writer = HistoryWriter(store: HistoryStore(directory: dir), schedule: writerSchedule)

    // Relaunch inside the same 15-minute bucket as the last flush: the only
    // uncovered range IS the still-filling bucket. `lower...clampedUpper` traps
    // when the clamp inverts the range — a crash loop on an ordinary launch.
    let filling = fillingBucketStart()
    await writer.commit(
        payload: HistoryArchive.Payload(rows: [writerCell(filling)], span: filling...filling),
        filledBy: "fill", observation: nil)

    #expect(await writer.currentCoverage().records.isEmpty)
    // Nor are its rows kept. The chat can move to another project folder before
    // the bucket closes, and the next read would save it again beside them.
    #expect(try rawCellLines(in: dir) == 0)
}

// MARK: - Serialization

@Test func concurrentFillAndFlushProduceNoDuplicateRows() async throws {
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let writer = HistoryWriter(store: HistoryStore(directory: dir), schedule: writerSchedule)

    // Both payloads are computed before either commits — the first-launch
    // collision, where the fill and the 60s flush overlap by two buckets.
    let base = fillingBucketStart() - 10 * writerStep
    let fill = HistoryArchive.Payload(rows: (0..<4).map { writerCell(base + $0 * writerStep) },
                                      span: base...(base + 3 * writerStep))
    let flush = HistoryArchive.Payload(rows: (2..<6).map { writerCell(base + $0 * writerStep) },
                                       span: (base + 2 * writerStep)...(base + 5 * writerStep))

    await withTaskGroup(of: Void.self) { group in
        group.addTask { await writer.commit(payload: fill, filledBy: "fill", observation: nil) }
        group.addTask { await writer.commit(payload: flush, filledBy: "scan", observation: nil) }
    }

    // Six distinct buckets, and whichever commit lands second must have
    // filtered its two overlapping rows against the coverage the first claimed.
    // Either order gives 6; an unfiltered writer gives 8.
    #expect(try rawCellLines(in: dir) == 6)
}

@Test func nothingOutsideTheWriterWritesTheHistoryDirectory() async throws {
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    let writer = HistoryWriter(store: store, schedule: writerSchedule)

    let entry = TrackingEntry(percent: 12.5, at: plusDays(-3, observedReset),
                              resetsAt: observedReset)
    await writer.observe(entry)

    // tracking.json is reached through the actor, not by a second owner.
    #expect(try store.loadTracking().entries == [entry])
    let names = Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
    #expect(names == ["tracking.json", "manifest.json"])
}

// MARK: - Windows, tracking and the anchor

/// ⚠️ THIS TEST IS AN INVERSION. It used to be
/// `aTrackedEntryIsPrunedOnlyAfterItsRowIsWritten`, asserting the entries a row
/// consumed were dropped once it landed.
///
/// The rule it policed is gone. `finalPercent` is a single figure and by
/// construction cannot show a drop, so the tracking series is the ONLY record
/// that Anthropic re-granted the allowance mid-window — and pruning it destroyed
/// that record the moment the row was written. Retention measured on the live
/// archive: ~15KB per window, ≈800KB/year against an existing ≈3.9MB/year.
///
/// Everything else here is unchanged and still load-bearing: the row is still
/// written, and it still takes its final percentage from the entry it consumed.
@Test func aTrackedEntryOutlivesTheRowThatConsumedIt() async throws {
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    try store.appendWindows([rowThatObservedTheReset()])
    let writer = HistoryWriter(store: store, schedule: writerSchedule)

    let consumed = TrackingEntry(percent: 61, at: plusDays(3, observedReset),
                                 resetsAt: plusDays(7, observedReset))
    let live = TrackingEntry(percent: 12, at: plusDays(9, observedReset),
                             resetsAt: plusDays(14, observedReset))
    await writer.observe(consumed)
    await writer.observe(live)

    // Covers `[reset, reset + 7d)` only, so the window holding `live` stays
    // unwritten.
    await writer.commit(payload: windowAfterTheReset(), filledBy: "fill", observation: nil)

    let written = try store.loadWindows()
    #expect(written.count == 2)
    #expect(written.last?.finalPercent == 61)
    // The live window's observation must survive, or the next row loses its
    // percentage — the one figure a row may never estimate. The CONSUMED one
    // must now survive too: it is the series a re-grant is visible in.
    #expect(try store.loadTracking().entries == [consumed, live])
}

@Test func aNilObservationLeavesTheAnchorAlone() async throws {
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    try store.saveManifest(HistoryManifest(lastObservedReset: observedReset))
    let writer = HistoryWriter(store: store, schedule: writerSchedule)

    // A launch fill commits before any capture has landed. Unconditional
    // assignment would destroy the anchor on an ordinary launch.
    await writer.commit(payload: windowAfterTheReset(), filledBy: "fill", observation: nil)

    #expect(try store.loadManifest().lastObservedReset == observedReset)
    // And in memory too: the row it just wrote is on the anchor's grid.
    let written = try store.loadWindows()
    #expect(written.count == 1)
    #expect(written.first?.start == observedReset)
    #expect(written.first?.boundsSource == .extrapolated)
}

@Test func theAnchorIsRecoveredFromWindowsWhenTheManifestIsAbsent() async throws {
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    try store.appendWindows([rowThatObservedTheReset()])
    #expect(try store.loadManifest().lastObservedReset == nil)

    let writer = HistoryWriter(store: store, schedule: writerSchedule)
    await writer.commit(payload: windowAfterTheReset(), filledBy: "fill", observation: nil)

    // Manifest loss must not reinstate placeholder bounds: Thursday 09:00 and
    // `.schedule`, which are wrong forever because rows are written once.
    let written = try store.loadWindows()
    #expect(written.count == 2)
    #expect(written.last?.start == observedReset)
    #expect(written.last?.end == plusDays(7, observedReset))
    #expect(written.last?.boundsSource == .extrapolated)
    #expect(written.last?.counts.output == 9)
}

@Test func aTruncatedFillStillClaimsItsFullRequestedRange() async throws {
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    let writer = HistoryWriter(store: store, schedule: writerSchedule)

    // The fill could not reach the start of its range — those transcripts are
    // already deleted. It claims the whole range anyway, marked truncated:
    // that is what makes the shortfall a KNOWN gap rather than a silent absence.
    let base = fillingBucketStart() - 20 * writerStep
    let through = base + 5 * writerStep
    await writer.commit(
        payload: HistoryArchive.Payload(rows: [writerCell(through)],
                                        span: base...through, truncated: true),
        filledBy: "fill", observation: nil)

    let records = try store.loadCoverage().records
    #expect(records.count == 1)
    #expect(records.first?.from == base)
    #expect(records.first?.through == through)
    #expect(records.first?.truncated == true)
    #expect(records.first?.filledBy == "fill")
}

@Test func aWrittenWindowIsNotWrittenAgainOnEveryFlush() async throws {
    // 🔴 Found by running the app, not by the suite: `windows.jsonl` held FIVE
    // identical `extrapolated` rows, one per 60s flush.
    //
    // `HistoryStore` pins `.iso8601`, which encodes WHOLE seconds. The grid is
    // built from the in-memory anchor, which keeps its fraction, so the row goes
    // out with `start` = `…14:15:00.181` and comes back `…14:15:00`. Match a
    // written row exactly and `.181` never equals `.000`, so the same window is
    // appended again, forever — which is why the ledger matches by overlap, and
    // by an overlap that has to EXCEED a minute.
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    let writer = HistoryWriter(store: store, schedule: writerSchedule)

    // Only `advanceAnchor` carries the fraction into memory — the manifest
    // cannot, which IS the defect — so the anchor has to arrive the way the
    // app's does, from an observation.
    let observation = TrackingEntry(percent: 41, at: plusDays(9, observedReset),
                                    resetsAt: plusDays(7, fractionalReset))
    await writer.commit(payload: windowAfterAFractionalReset(), filledBy: "fill",
                        observation: observation)
    #expect(try store.loadWindows().count == 1)

    // Four more flushes with nothing left to archive: no new cells, no new
    // coverage, no new window. Nothing may be appended.
    for _ in 0..<4 {
        await writer.commit(payload: nothingNew(), filledBy: "scan", observation: observation)
    }

    let written = try store.loadWindows()
    #expect(written.count == 1)
    // ⚠️ The stored start is the TRUNCATED form and stays that way — `.iso8601`
    // is what makes the archive human- and spreadsheet-readable, which is half
    // the point of it. The fix is not to preserve the fraction; it is that the
    // ledger must not read a sub-second difference as a different window.
    let start = try #require(written.first?.start)
    #expect(start != fractionalReset)
    #expect(abs(start.timeIntervalSince(fractionalReset)) < 1)
}

@Test func republishingAnIdenticalObservationDoesNotGrowTheFile() async throws {
    // A session republishes an unchanged `rate_limits` blob every 30 seconds,
    // and tracking.json is loaded and rewritten on every commit — so an
    // append-always `observe` grows without bound between window prunes.
    //
    // Added because the guard was implemented beyond spec and shipped
    // uncovered. It is exact-equality on the whole entry, which is right: a
    // republished cached reading carries the same percent, the same capture
    // instant, and the same reset.
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    let writer = HistoryWriter(store: store, schedule: writerSchedule)

    let entry = TrackingEntry(percent: 61, at: plusDays(-1, observedReset),
                              resetsAt: observedReset)
    for _ in 0..<5 { await writer.observe(entry) }
    #expect(try store.loadTracking().entries.count == 1)

    // A genuinely new reading still lands — the guard must not swallow those.
    let newer = TrackingEntry(percent: 74, at: observedReset.addingTimeInterval(-3_600),
                              resetsAt: observedReset)
    await writer.observe(newer)
    #expect(try store.loadTracking().entries.count == 2)
}

@Test func scheduleRowsDoNotSurviveTheArrivalOfAnAnchor() async throws {
    // 🔴 Also found by running the app: `Aug 6 → Aug 13  schedule` sitting
    // directly above `Aug 7 → Aug 14  extrapolated`. Two grids, one archive.
    // The user reads them as separate weeks and the overlapping days are
    // counted in both.
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    let writer = HistoryWriter(store: store, schedule: writerSchedule)

    // A machine that has never seen a capture. The placeholder Thursday 09:00
    // is the only grid there is, and a row goes out on it.
    let from = epoch(plusDays(-14, observedReset))
    let through = epoch(observedReset)
    await writer.commit(
        payload: HistoryArchive.Payload(rows: [writerCell(from, output: 3)],
                                        span: from...through),
        filledBy: "fill", observation: nil)
    #expect(try store.loadWindows().contains { $0.boundsSource == .schedule })

    // Then a capture lands, and the app learns where the resets really are.
    let observation = TrackingEntry(percent: 41, at: plusDays(-2, observedReset),
                                    resetsAt: observedReset)
    await writer.commit(payload: nothingNew(), filledBy: "scan", observation: observation)

    let written = try store.loadWindows().sorted { $0.start < $1.start }
    // Nothing may still describe a grid the app has stopped believing in.
    #expect(!written.contains { $0.boundsSource == .schedule })
    // And whatever remains must partition time, not overlap it.
    for (earlier, later) in zip(written, written.dropFirst()) {
        #expect(earlier.end <= later.start)
    }
    // The weeks are not lost — they are restated on the grid the app now
    // believes, from cells the archive still holds.
    #expect(written.count == 2)
    #expect(written.map(\.boundsSource) == [.extrapolated, .extrapolated])
    #expect(written.first?.start == plusDays(-14, observedReset))
    #expect(written.last?.end == observedReset)
}

/// The two-grid archive the bug actually produced: schedule rows, and an
/// anchored row written *after* them once a capture landed. `finalPercent` is
/// the caller's, because whether a row carries one is what decides its fate.
private func mixedGridArchive(finalPercent: Double?) -> [WindowRow] {
    let scheduleRow = WindowRow(
        start: writerCalendar.date(from: DateComponents(year: 2026, month: 5, day: 28, hour: 9))!,
        end: writerCalendar.date(from: DateComponents(year: 2026, month: 6, day: 4, hour: 9))!,
        counts: .zero, finalPercent: nil, finalPercentAt: nil, finalPercentSource: nil,
        boundsSource: .schedule, observedResetsAt: nil)
    let anchoredRow = WindowRow(
        start: plusDays(-7, observedReset), end: observedReset, counts: .zero,
        finalPercent: finalPercent, finalPercentAt: finalPercent == nil ? nil : observedReset,
        finalPercentSource: finalPercent == nil ? nil : "live",
        boundsSource: .extrapolated, observedResetsAt: nil)
    return [scheduleRow, anchoredRow]
}

/// Two weeks of coverage ending at the reset, with one cell in the older week.
private func twoWeeksBeforeTheReset() -> HistoryArchive.Payload {
    let from = epoch(plusDays(-14, observedReset))
    return HistoryArchive.Payload(rows: [writerCell(from, output: 3)],
                                  span: from...epoch(observedReset))
}

@Test func aMixedArchiveIsRestatedOnTheOneGridItNowBelieves() async throws {
    // The archive found on disk: three `schedule` weeks with one `extrapolated`
    // row written after them, starting a day INTO the last of them.
    //
    // That row shares days with an anchored week without aligning to it, so
    // dropping only the schedule rows would leave it blocking the week it
    // overlaps and the archive would keep a hole where three weeks were. It
    // goes too, because a row with no percentage is a pure function of the grid
    // and the cells, and the archive still holds both.
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    try store.appendWindows(mixedGridArchive(finalPercent: nil))

    let writer = HistoryWriter(store: store, schedule: writerSchedule)
    let observation = TrackingEntry(percent: 41, at: plusDays(-2, observedReset),
                                    resetsAt: observedReset)
    await writer.commit(payload: twoWeeksBeforeTheReset(), filledBy: "fill",
                        observation: observation)

    let written = try store.loadWindows().sorted { $0.start < $1.start }
    #expect(written.count == 2)
    #expect(written.map(\.boundsSource) == [.extrapolated, .extrapolated])
    #expect(written.map(\.start) == [plusDays(-14, observedReset),
                                     plusDays(-7, observedReset)])
    #expect(written.last?.end == observedReset)
    // Nothing was lost on the way: the cell is still counted, once.
    #expect(written.first?.counts.output == 3)
    #expect(written.last?.counts.output == 0)
}

@Test func supersedingNeverDropsARowCarryingAnthropicsOwnFigure() async throws {
    // 🔴 The stop on the rule above. A percentage is Anthropic's own figure and
    // its tracking entry has long since been pruned — nothing can reconstruct
    // it, so an overlapping row that carries one survives even though its days
    // are then told on the grid the app has stopped believing. Absent is
    // recoverable; invented is not, and this archive may never estimate a final
    // percentage.
    //
    // The cost of keeping it is one week, not everything behind it: the ledger
    // skips a candidate window that OVERLAPS a written row, so only the week
    // this row shares days with goes unstated. The one before it is restated
    // normally.
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    try store.appendWindows(mixedGridArchive(finalPercent: 77))

    let writer = HistoryWriter(store: store, schedule: writerSchedule)
    let observation = TrackingEntry(percent: 41, at: plusDays(-2, observedReset),
                                    resetsAt: observedReset)
    await writer.commit(payload: twoWeeksBeforeTheReset(), filledBy: "fill",
                        observation: observation)

    let written = try store.loadWindows().sorted { $0.start < $1.start }
    #expect(written.count == 2)
    // Anthropic's own figure is still here, on the row that carried it.
    #expect(written.last?.finalPercent == 77)
    #expect(written.last?.start == plusDays(-7, observedReset))
    // The week before it is restated from cells the archive still holds.
    #expect(written.first?.start == plusDays(-14, observedReset))
    #expect(written.first?.counts.output == 3)
    #expect(written.first?.finalPercent == nil)
    // The placeholder grid still goes, whatever else survives.
    #expect(!written.contains { $0.boundsSource == .schedule })
    // Whatever remains must partition time, not overlap it.
    for (earlier, later) in zip(written, written.dropFirst()) {
        #expect(earlier.end <= later.start)
    }
}

// MARK: - Day one

@Test func aBackfillWritesTheWeeksOlderThanTheRowAlreadyOnDisk() async throws {
    // 🔴 Found by running the app on a fresh archive: 31 days of gapless
    // coverage, ONE window row. Three qualified.
    //
    // Coverage grows BACKWARDS on the first launch. `UsageStore.start()` kicks
    // the 60s flush immediately and it commits within a second, claiming only
    // what `ScanCache` retains — one closed week — and a row goes out for it.
    // The launch fill lands ~20 seconds later with the four weeks behind it.
    // By then the archive's newest row is younger than everything the fill just
    // covered, so a high-water `lastWritten` rules all of it out and the two
    // whole weeks inside the backfill are dropped in silence. That is the
    // day-one view: one week where there should be three.
    let dir = writerDirectory()
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = HistoryStore(directory: dir)
    let writer = HistoryWriter(store: store, schedule: writerSchedule)

    // The flush, with the capture that anchors the grid.
    let observation = TrackingEntry(percent: 41, at: plusDays(-2, observedReset),
                                    resetsAt: observedReset)
    await writer.commit(
        payload: HistoryArchive.Payload(
            rows: [writerCell(epoch(plusDays(-5, observedReset)), output: 17)],
            span: epoch(plusDays(-7, observedReset))...epoch(observedReset)),
        filledBy: "scan", observation: observation)
    #expect(try store.loadWindows().count == 1)

    // The fill, reaching back 31 days. It starts two hours INTO the oldest
    // window on the grid, so that one is genuinely short of coverage.
    let start = epoch(plusDays(-28, observedReset)) + 2 * 3_600
    await writer.commit(
        payload: HistoryArchive.Payload(
            rows: [writerCell(epoch(plusDays(-25, observedReset)), output: 7),
                   writerCell(epoch(plusDays(-18, observedReset)), output: 11),
                   writerCell(epoch(plusDays(-11, observedReset)), output: 13)],
            span: start...(epoch(plusDays(-7, observedReset)) - writerStep)),
        filledBy: "fill", observation: nil)

    // One merged range, no gaps — the coverage the app actually reported.
    #expect(try store.loadCoverage().ranges.count == 1)

    let written = try store.loadWindows().sorted { $0.start < $1.start }
    #expect(written.count == 3)
    #expect(written.map(\.start) == [plusDays(-21, observedReset),
                                     plusDays(-14, observedReset),
                                     plusDays(-7, observedReset)])
    // ⚠️ The stop on a fix that just writes everything: the oldest window is
    // only covered from two hours in, and a window total is written once.
    #expect(!written.contains { $0.start == plusDays(-28, observedReset) })
    // And the restated weeks carry their cells, not zeros — the ledger is only
    // handed the cells the writer reads back, and that read is bounded too.
    #expect(written.map(\.counts.output) == [11, 13, 17])
}

// MARK: - Where the flush starts reading

private func bucketStart(_ date: Date) -> Int { Bucket.key(for: date) * writerStep }
private func covered(_ from: Date, _ through: Date) -> CoverageRecord {
    CoverageRecord(from: bucketStart(from), through: bucketStart(through),
                   filledBy: "test", truncated: false)
}
/// Bucket-aligned, like every real row: `readStart` steps a row only when
/// `row.start <= from`, and `from` begins at a bucket start.
private func aligned(_ date: Date) -> Date { Date(timeIntervalSince1970: Double(bucketStart(date))) }
private func writtenRow(_ start: Date, _ end: Date) -> WindowRow {
    WindowRow(start: aligned(start), end: aligned(end), counts: .zero,
              finalPercent: nil, finalPercentAt: nil, finalPercentSource: nil,
              boundsSource: .observed, observedResetsAt: end)
}
private let hour: TimeInterval = 3_600
private let day: TimeInterval = 86_400

/// The app was off for longer than the fill horizon. The launch fill claims
/// back only to `now − fillHorizon`, so the hole before that is permanent, the
/// window straddling it can never be fully covered, and the ledger never
/// writes it. The read used to stick at that window's start forever — every
/// 60s flush decoded the whole archive from there.
@Test func theFlushSkipsAWindowStrandedOnAPermanentCoverageHole() {
    let now = Date()
    let coverage = Coverage(records: [
        covered(now.addingTimeInterval(-60 * day), now.addingTimeInterval(-45 * day)),
        covered(now.addingTimeInterval(-31 * day), now.addingTimeInterval(-hour)),
    ])
    // Everything before the hole that could be written has been: the last row
    // ends a day short of it, and no complete window fits in that day.
    let written = [writtenRow(now.addingTimeInterval(-60 * day), now.addingTimeInterval(-46 * day))]

    let start = HistoryWriter.readStart(coverage: coverage, written: written, now: now)

    #expect(start == Date(timeIntervalSince1970: Double(bucketStart(now.addingTimeInterval(-31 * day)))))
}

/// The jump may not discard a window that is still writable. A covered,
/// unwritten window before the hole is handed no cells if the read starts
/// after it, and the ledger — which checks coverage, not cells — then totals
/// it from nothing and writes a zero row, permanently. Reading from `from`
/// costs one extra pass; once that window is written the next flush jumps.
@Test func aCoveredUnwrittenWindowBeforeAPermanentHoleIsStillRead() {
    let now = Date()
    let coverage = Coverage(records: [
        covered(now.addingTimeInterval(-60 * day), now.addingTimeInterval(-45 * day)),
        covered(now.addingTimeInterval(-31 * day), now.addingTimeInterval(-hour)),
    ])
    // The 53d→46d window is fully covered and unwritten.
    let written = [writtenRow(now.addingTimeInterval(-60 * day), now.addingTimeInterval(-53 * day))]

    let start = HistoryWriter.readStart(coverage: coverage, written: written, now: now)

    #expect(start == aligned(now.addingTimeInterval(-53 * day)))
}

/// The backfill case this must not break: a first launch writes the newest
/// window first, and the windows still missing are OLDER than it. With one
/// contiguous range the read reaches back to its start.
@Test func theFlushStillReachesBackForWindowsOlderThanTheNewestRow() {
    let now = Date()
    let coverage = Coverage(records: [covered(now.addingTimeInterval(-20 * day), now.addingTimeInterval(-hour))])
    let written = [writtenRow(now.addingTimeInterval(-7 * day), now.addingTimeInterval(-hour))]

    let start = HistoryWriter.readStart(coverage: coverage, written: written, now: now)

    #expect(start == Date(timeIntervalSince1970: Double(bucketStart(now.addingTimeInterval(-20 * day)))))
}

/// A hole the next fill can still close is not permanent, and skipping past
/// it would leave a writable window unwritten.
@Test func aRecentCoverageHoleIsNotSkipped() {
    let now = Date()
    let coverage = Coverage(records: [
        covered(now.addingTimeInterval(-10 * day), now.addingTimeInterval(-5 * day)),
        covered(now.addingTimeInterval(-3 * day), now.addingTimeInterval(-hour)),
    ])

    let start = HistoryWriter.readStart(coverage: coverage, written: [], now: now)

    #expect(start == Date(timeIntervalSince1970: Double(bucketStart(now.addingTimeInterval(-10 * day)))))
}

// MARK: - Project names, once

private func folderCell(_ bucket: Int, _ folder: String, output: Int = 1) -> HistoryRow {
    HistoryRow(bucket: bucket, project: folder, model: "claude-opus-5", counts: TokenCounts(output: output))
}

/// The flush and the fill used to name folders themselves, each against its own
/// set; here a second folder ending in `iOS` arrives and the first must not be
/// renamed — on disk, and after a relaunch.
@Test func aFolderKeepsItsNameAcrossCommitsWhenANewFolderSharesItsBasename() async throws {
    let directory = writerDirectory()
    let store = HistoryStore(directory: directory)
    let writer = HistoryWriter(store: store, schedule: writerSchedule)
    let b1 = epoch(observedReset) / writerStep * writerStep, b2 = b1 + writerStep

    await writer.commit(payload: .init(rows: [folderCell(b1, "-p-foo-iOS")], span: b1...b1, truncated: false,
                                       workingDirectories: ["-p-foo-iOS": ["/p/foo/iOS"]]),
                        filledBy: "scan", observation: nil)
    await writer.commit(payload: .init(rows: [folderCell(b2, "-p-foo-iOS"), folderCell(b2, "-p-bar-iOS")],
                                       span: b2...b2, truncated: false,
                                       workingDirectories: ["-p-foo-iOS": ["/p/foo/iOS"],
                                                            "-p-bar-iOS": ["/p/bar/iOS"]]),
                        filledBy: "scan", observation: nil)

    let rows = try store.rows(in: Date(timeIntervalSince1970: Double(b1))...Date(timeIntervalSince1970: Double(b2))).rows
    #expect(Set(rows.map(\.project)) == ["iOS", "bar/iOS"])
    #expect(rows.filter { $0.project == "iOS" }.map(\.bucket).sorted() == [b1, b2])
    #expect(store.loadProjects().names == ["-p-foo-iOS": "iOS", "-p-bar-iOS": "bar/iOS"])
}

/// Two folders can resolve to one name (a guessed fallback, a plain name).
/// Rows on one key must be summed, or dedupe-on-read keeps only one.
@Test func rowsThatResolveToOneNameAreSummedNotDeduplicated() async throws {
    let directory = writerDirectory()
    let store = HistoryStore(directory: directory)
    let writer = HistoryWriter(store: store, schedule: writerSchedule)
    let b1 = epoch(observedReset) / writerStep * writerStep

    await writer.commit(payload: .init(rows: [folderCell(b1, "-x-Burnline", output: 10),
                                              folderCell(b1, "Burnline", output: 5)],
                                       span: b1...b1, truncated: false, workingDirectories: [:]),
                        filledBy: "scan", observation: nil)

    let rows = try store.rows(in: Date(timeIntervalSince1970: Double(b1))...Date(timeIntervalSince1970: Double(b1))).rows
    #expect(rows.map(\.project) == ["Burnline"])
    #expect(rows.map(\.output) == [15])
}

// MARK: - tracking.json is never overwritten unread

// `tracking.json` is the only record of a mid-window re-grant: it is not derived
// from anything and cannot be rebuilt. An unreadable or other-version file
// loaded as empty, and the next observation saved one entry over it.

private let trackedEntry = TrackingEntry(percent: 40, at: Date(timeIntervalSince1970: 1_787_000_000),
                                         resetsAt: Date(timeIntervalSince1970: 1_787_400_000))

private func setAside(in directory: URL) -> [URL] {
    ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
        .filter { $0.lastPathComponent.hasPrefix("tracking.json.unreadable-") }
}

@Test func anUnreadableTrackingFileIsSetAsideNotOverwritten() async throws {
    let directory = writerDirectory()
    let store = HistoryStore(directory: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let original = Data(#"{"version":1,"entries":[{"percent":51,"at":"#.utf8)   // torn
    try original.write(to: directory.appendingPathComponent("tracking.json"))

    await HistoryWriter(store: store, schedule: writerSchedule).observe(trackedEntry)

    #expect(try store.loadTracking().entries == [trackedEntry])
    let kept = setAside(in: directory)
    #expect(kept.count == 1)
    #expect(try kept.first.map { try Data(contentsOf: $0) } == original)
}

/// A file that exists but cannot be read at all used to fall through to the
/// overwrite: the set-aside ran only when the bytes could be loaded.
@Test func aTrackingFileThatCannotBeReadAtAllIsSetAsideToo() async throws {
    let directory = writerDirectory()
    let store = HistoryStore(directory: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let file = directory.appendingPathComponent("tracking.json")
    let original = Data(#"{"version":1,"entries":[]}"#.utf8)
    try original.write(to: file)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)

    await HistoryWriter(store: store, schedule: writerSchedule).observe(trackedEntry)

    #expect(try store.loadTracking().entries == [trackedEntry])
    let kept = setAside(in: directory)
    #expect(kept.count == 1)
    for url in kept {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }
    #expect(try kept.first.map { try Data(contentsOf: $0) } == original)
}

@Test func aTrackingFileFromAnotherVersionIsSetAsideToo() async throws {
    let directory = writerDirectory()
    let store = HistoryStore(directory: directory)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let original = Data(#"{"version":99,"entries":[]}"#.utf8)
    try original.write(to: directory.appendingPathComponent("tracking.json"))

    await HistoryWriter(store: store, schedule: writerSchedule).observe(trackedEntry)

    #expect(try store.loadTracking().entries == [trackedEntry])
    #expect(try setAside(in: directory).first.map { try Data(contentsOf: $0) } == original)
}

/// The control: a readable file is appended to and nothing is set aside.
@Test func aReadableTrackingFileIsAppendedToInPlace() async throws {
    let directory = writerDirectory()
    let store = HistoryStore(directory: directory)
    let earlier = TrackingEntry(percent: 30, at: Date(timeIntervalSince1970: 1_786_900_000),
                                resetsAt: Date(timeIntervalSince1970: 1_787_400_000))
    try store.saveTracking(TrackingFile(entries: [earlier]))

    await HistoryWriter(store: store, schedule: writerSchedule).observe(trackedEntry)

    #expect(try store.loadTracking().entries == [earlier, trackedEntry])
    #expect(setAside(in: directory).isEmpty)
}
