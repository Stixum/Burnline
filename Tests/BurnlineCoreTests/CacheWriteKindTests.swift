import Testing
import Foundation
@testable import BurnlineCore

// BL-12. Anthropic sells two kinds of cache write: one kept for 5 minutes, at
// 1.25 times the input price, and one kept for an hour, at 2 times. Transcripts
// say how many tokens are of each kind. Burnline read only the total and priced
// all of it at 1.25.

private let kindAt = Date(timeIntervalSince1970: 1_798_761_600)
private let kindSchedule = ResetSchedule(weekday: 5, hour: 9, minute: 0, timeZone: TimeZone(identifier: "UTC")!)

private func kindLine(id: String = "m1", total: Int, hour: Int?, output: Int = 0,
                      model: String = "claude-sonnet-5") -> String {
    let split = hour.map {
        #","cache_creation":{"ephemeral_5m_input_tokens":\#(total - $0),"ephemeral_1h_input_tokens":\#($0)}"#
    } ?? ""
    return #"{"type":"assistant","timestamp":"2027-01-01T00:00:10Z","message":{"id":"\#(id)","model":"\#(model)","usage":{"input_tokens":0,"cache_creation_input_tokens":\#(total),"cache_read_input_tokens":0,"output_tokens":\#(output)\#(split)}}}"# + "\n"
}

private func parseKinds(_ text: String, after: TranscriptParser.Continuation? = nil) -> TranscriptParser.Parsed {
    TranscriptParser().parse(Data(text.utf8), after: after)
}

private func kindUnits(_ counts: TokenCounts, _ weights: Weights = .default,
                       model: String = "claude-sonnet-5") -> Double {
    ConsumptionModel.units(for: counts, model: model, weights: weights)
}

private func kindStore() -> HistoryStore {
    HistoryStore(directory: Scratch.root.appendingPathComponent("burnline-kinds-\(UUID().uuidString)"))
}

// MARK: - Reading

@Test func theTwoKindsOfCacheWriteAreReadApart() {
    let record = parseKinds(kindLine(total: 1_000, hour: 700)).records[0]
    #expect(record.cacheWriteTokens == 1_000)
    #expect(record.cacheWrite1hTokens == 700)
    // An old line names no kind, and is priced as it always was.
    #expect(parseKinds(kindLine(total: 1_000, hour: nil)).records[0].cacheWrite1hTokens == 0)
}

/// The lines of one message restate one growing figure, and a read can stop
/// between two of them.
@Test func aMessagesKindsAreCountedOnceAcrossItsLinesAndAcrossReads() {
    let first = kindLine(total: 400, hour: 300), second = kindLine(total: 1_000, hour: 700)
    let whole = parseKinds(first + second).records
    #expect(whole.map(\.cacheWrite1hTokens) == [700])

    let before = parseKinds(first)
    let after = parseKinds(second, after: before.lastMessage)
    #expect(before.records.map(\.cacheWrite1hTokens) == [300])
    #expect(after.records.map(\.cacheWrite1hTokens) == [400])
}

/// The kinds only refine a price. A shape Burnline does not know must not cost
/// the line its tokens.
@Test func anUnknownShapeOfTheKindsKeepsTheLine() {
    for odd in [#"[]"#, #""none""#, #"{"ephemeral_1h_input_tokens":"many"}"#, #"{}"#, "null"] {
        let line = kindLine(total: 1_000, hour: nil, output: 5)
            .replacingOccurrences(of: #""output_tokens":5"#, with: #""output_tokens":5,"cache_creation":"# + odd)
        #expect(parseKinds(line).records.map(\.counts) == [TokenCounts(output: 5, cacheWrite: 1_000)], "\(odd)")
    }
}

// MARK: - Pricing

@Test func eachKindOfCacheWriteHasItsOwnPrice() {
    #expect(kindUnits(TokenCounts(cacheWrite: 1_000)) == 1_250)
    #expect(kindUnits(TokenCounts(cacheWrite: 1_000, cacheWrite1h: 1_000)) == 2_000)
    #expect(kindUnits(TokenCounts(cacheWrite: 1_000, cacheWrite1h: 400)) == 600 * 1.25 + 400 * 2)
    // With the model's own price on top, like every other kind of token.
    #expect(kindUnits(TokenCounts(cacheWrite: 1_000, cacheWrite1h: 1_000), model: "claude-opus-5-6") == 4_000)
}

/// The same rule as an edited "Cache read".
@Test func anEditedCacheWriteWeightAppliesToBothKindsAsTyped() {
    var weights = Weights.default
    weights.cacheWrite = 3
    #expect(kindUnits(TokenCounts(cacheWrite: 1_000, cacheWrite1h: 400), weights) == 3_000)
}

/// A line that cannot be right must not make units run backwards.
@Test func moreOneHourWritesThanWritesCountAsAllOfThem() {
    #expect(kindUnits(TokenCounts(cacheWrite: 100, cacheWrite1h: 900)) == 200)
    #expect(kindUnits(TokenCounts(cacheWrite: 100, cacheWrite1h: -50)) == 125)
}

// MARK: - Keeping

@Test func countsSavedBeforeTheKindsWereReadStillLoad() throws {
    let old = #"{"input":1,"output":2,"cacheWrite":3,"cacheRead":4}"#
    #expect(try JSONDecoder().decode(TokenCounts.self, from: Data(old.utf8))
            == TokenCounts(input: 1, output: 2, cacheWrite: 3, cacheRead: 4))

    let row = #"{"bucket":1798761600,"project":"bus-times","model":"m","input":1,"output":2,"cacheWrite":3,"cacheRead":4}"#
    let decoded = try JSONDecoder().decode(HistoryRow.self, from: Data(row.utf8))
    #expect(decoded.cacheWrite1h == nil)
    #expect(decoded.counts == TokenCounts(input: 1, output: 2, cacheWrite: 3, cacheRead: 4))
    // And is not given a figure it never had when it is written again.
    #expect(!String(decoding: try JSONEncoder().encode(decoded), as: UTF8.self).contains("cacheWrite1h"))
}

@Test func theKindsSurviveEveryFileTheyAreSavedIn() throws {
    let counts = TokenCounts(input: 1, output: 2, cacheWrite: 30, cacheRead: 4, cacheWrite1h: 20)
    let cache = ScanCache(files: ["a": FileState(cells: ["1": ["m": counts]],
                                                 lastMessage: .init(id: "x", counts: counts))])
    #expect(try JSONDecoder().decode(ScanCache.self, from: JSONEncoder().encode(cache)) == cache)

    let store = kindStore()
    let row = HistoryRow(bucket: Int(kindAt.timeIntervalSince1970), project: "p", model: "m", counts: counts)
    try store.append(rows: [row])
    #expect(try store.rows(in: kindAt...kindAt).rows.map(\.counts) == [counts])

    let window = WindowRow(start: kindAt, end: kindAt.addingTimeInterval(7 * 86_400), counts: counts,
                           finalPercent: nil, finalPercentAt: nil, finalPercentSource: nil,
                           boundsSource: .extrapolated, observedResetsAt: nil)
    try store.appendWindows([window])
    #expect(try store.loadWindows().map(\.counts) == [counts])
}

@Test func addingCountsAddsTheKinds() {
    let sum = TokenCounts(cacheWrite: 10, cacheWrite1h: 4) + TokenCounts(cacheWrite: 5, cacheWrite1h: 3)
    #expect(sum == TokenCounts(cacheWrite: 15, cacheWrite1h: 7))
}

/// A cache of counts without the kinds would keep this week at the old price
/// until the files aged out.
@Test func aScanCacheWithoutTheKindsIsReadAgain() {
    #expect(!ScanCache(version: 3).isCompatible)
    #expect(TranscriptParser.version == 4)
}

// MARK: - From the transcript to History

@Test func bothWaysIntoHistoryKeepTheKinds() async throws {
    let root = Scratch.root.appendingPathComponent("burnline-kinds-\(UUID().uuidString)/projects")
    let folder = root.appendingPathComponent("-x-bus-times")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let file = folder.appendingPathComponent("a.jsonl")
    try Data(kindLine(total: 1_000, hour: 700).utf8).write(to: file)
    let later = kindAt.addingTimeInterval(3_600)
    try FileManager.default.setAttributes([.modificationDate: kindAt.addingTimeInterval(10)], ofItemAtPath: file.path)

    let filled = try HistoryFill(rootURL: root).cells(from: kindAt, to: later)
    #expect(filled.rows.map(\.cacheWrite1h) == [700])

    let cache = try TranscriptScanner(rootURL: root).scan(cache: ScanCache(), now: later)
    let flushed = HistoryArchive.payload(from: cache, coverage: Coverage(records: []),
                                         through: Int(later.timeIntervalSince1970))
    #expect(flushed.rows.map(\.cacheWrite1h) == [700])
}

/// An unclaimed block can already hold a row from the version before.
@Test func aRowWithoutTheKindsGainsThemWhenItIsReadAgain() async throws {
    let store = kindStore()
    let writer = HistoryWriter(store: store, schedule: kindSchedule)
    let bucket = Int(kindAt.timeIntervalSince1970)
    var old = HistoryRow(bucket: bucket, project: "p", model: "m", counts: TokenCounts(cacheWrite: 1_000))
    old.cacheWrite1h = nil
    try store.append(rows: [old])

    func commit(_ hour: Int) async throws -> Int? {
        let row = HistoryRow(bucket: bucket, project: "p", model: "m",
                             counts: TokenCounts(cacheWrite: 1_000, cacheWrite1h: hour))
        await writer.commit(payload: .init(rows: [row], span: nil), filledBy: "scan", observation: nil)
        return try store.rows(in: kindAt...kindAt).rows[0].cacheWrite1h
    }
    #expect(try await commit(700) == 700)
    // Never smaller, like the other figures.
    #expect(try await commit(200) == 700)
}

/// A later read can find less: a transcript was deleted, or has moved.
@Test func aBlockReadAgainKeepsTheLargerOfEachFigure() async throws {
    let store = kindStore()
    let writer = HistoryWriter(store: store, schedule: kindSchedule)
    func commit(_ counts: TokenCounts) async throws -> TokenCounts {
        let row = HistoryRow(bucket: Int(kindAt.timeIntervalSince1970), project: "p", model: "m", counts: counts)
        await writer.commit(payload: .init(rows: [row], span: nil), filledBy: "scan", observation: nil)
        return try store.rows(in: kindAt...kindAt).rows[0].counts
    }
    let full = TokenCounts(input: 5, output: 4, cacheWrite: 30, cacheRead: 20, cacheWrite1h: 10)
    #expect(try await commit(full) == full)
    #expect(try await commit(TokenCounts(input: 6)) == TokenCounts(input: 6, output: 4, cacheWrite: 30,
                                                                   cacheRead: 20, cacheWrite1h: 10))
    #expect(try await commit(TokenCounts(output: 9)) == TokenCounts(input: 6, output: 9, cacheWrite: 30,
                                                                    cacheRead: 20, cacheWrite1h: 10))
}

/// Cells and week totals the last version counted get their kinds.
@Test func anArchiveOfTheLastVersionIsRecountedWithTheKinds() async throws {
    let store = kindStore()
    let step = Int(Bucket.seconds)
    let bucket = (Bucket.key(for: Date()) - 10 * 96) * step
    let start = Date(timeIntervalSince1970: Double(bucket - 96 * step))
    var cell = HistoryRow(bucket: bucket, project: "p", model: "m", counts: TokenCounts(cacheWrite: 1_000))
    cell.cacheWrite1h = nil
    try store.append(rows: [cell])
    try store.appendCoverage(CoverageRecord(from: bucket - 200 * step, through: bucket + 700 * step, filledBy: "scan"))
    try store.appendWindows([WindowRow(start: start, end: start.addingTimeInterval(7 * 86_400), counts: cell.counts,
                                       finalPercent: 40, finalPercentAt: start, finalPercentSource: "live",
                                       boundsSource: .extrapolated, observedResetsAt: nil)])
    try store.saveManifest(HistoryManifest(parserVersion: 3))

    let writer = HistoryWriter(store: store, schedule: kindSchedule)
    let range = try #require(await writer.rangeToHeal(since: Date().addingTimeInterval(-29 * 86_400)))
    let counts = TokenCounts(cacheWrite: 1_000, cacheWrite1h: 700)
    let outcome = await writer.heal(rows: [HistoryRow(bucket: bucket, project: "p", model: "m", counts: counts)],
                                    range: range)
    #expect(outcome)
    #expect(try store.rows(in: start...Date()).rows.map(\.counts) == [counts])
    let week = try #require(try store.loadWindows().first)
    #expect(week.counts == counts && week.finalPercent == 40)
}

/// A transcript with one message in the block, half of it the 1-hour kind.
private func writeChat(_ root: URL, _ project: String, at bucket: Int, total: Int, file: String = "s",
                       model: String = "claude-sonnet-5") throws {
    let folder = root.appendingPathComponent("-Users-me-\(project)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let at = Date(timeIntervalSince1970: Double(bucket + 60)).ISO8601Format()
    try Data(kindLine(id: project + file, total: total, hour: total / 2, model: model)
        .replacingOccurrences(of: "2027-01-01T00:00:10Z", with: at).utf8)
        .write(to: folder.appendingPathComponent("\(file).jsonl"))
}

/// Two sessions in one block ten days ago, archived by the last version. The
/// recount is only after the kinds. What is saved stays as it is: the
/// transcripts behind some of it can be gone by now.
///
/// `reachingBack` adds a session from before the range, which an archive that is
/// replaced needs.
private func recountFixture(reachingBack: Bool = true) throws -> (store: HistoryStore, root: URL, bucket: Int) {
    let store = kindStore()
    let root = Scratch.root.appendingPathComponent("burnline-recount-\(UUID().uuidString)")
    let step = Int(Bucket.seconds)
    let bucket = (Bucket.key(for: Date()) - 10 * 96) * step
    try writeChat(root, "a", at: bucket, total: 1_000)
    try writeChat(root, "b", at: bucket, total: 300)
    if reachingBack {
        let at = Date().addingTimeInterval(-40 * 86_400).ISO8601Format()
        try Data(kindLine(total: 1, hour: nil).replacingOccurrences(of: "2027-01-01T00:00:10Z", with: at).utf8)
            .write(to: root.appendingPathComponent("-Users-me-a/old.jsonl"))
    }
    let week = Date(timeIntervalSince1970: Double(bucket - 96 * step))
    var held = [HistoryRow(bucket: bucket, project: "a", model: "claude-sonnet-5", counts: TokenCounts(cacheWrite: 1_000)),
                HistoryRow(bucket: bucket, project: "b", model: "claude-sonnet-5", counts: TokenCounts(cacheWrite: 300))]
    for i in held.indices { held[i].cacheWrite1h = nil }
    try store.append(rows: held)
    try store.appendCoverage(CoverageRecord(from: bucket - 200 * step, through: bucket + 700 * step, filledBy: "scan"))
    try store.appendWindows([WindowRow(start: week, end: week.addingTimeInterval(7 * 86_400),
                                       counts: TokenCounts(cacheWrite: 1_300), finalPercent: nil, finalPercentAt: nil,
                                       finalPercentSource: nil, boundsSource: .extrapolated, observedResetsAt: nil)])
    return (store, root, bucket)
}

private func recount(_ f: (store: HistoryStore, root: URL, bucket: Int)) async throws -> HistoryWriter.HealOutcome {
    let writer = HistoryWriter(store: f.store, schedule: kindSchedule)
    let range = try #require(await writer.rangeToHeal(since: Date().addingTimeInterval(-29 * 86_400)))
    return await writer.heal(try HistoryFill(rootURL: f.root).cells(inBuckets: range), range: range)
}

private func saved(_ store: HistoryStore) throws -> [String: TokenCounts] {
    Dictionary(uniqueKeysWithValues: try store.rows(in: Date().addingTimeInterval(-20 * 86_400)...Date()).rows
        .map { ($0.project, $0.counts) })
}

/// No session was running 29 days ago to the minute, which is the usual case.
/// The recount was refused for that, at every launch.
@Test func theRecountDoesNotWaitForASessionOlderThanItsRange() async throws {
    let f = try recountFixture(reachingBack: false)
    try f.store.saveManifest(HistoryManifest(parserVersion: 3))
    #expect(try await recount(f) == .healed)
    #expect(try saved(f.store) == ["a": TokenCounts(cacheWrite: 1_000, cacheWrite1h: 500),
                                   "b": TokenCounts(cacheWrite: 300, cacheWrite1h: 150)])
    #expect(try f.store.loadWindows().map(\.counts) == [TokenCounts(cacheWrite: 1_300, cacheWrite1h: 650)])
    #expect(try f.store.loadManifest().parserVersion == TranscriptParser.version)
}

@Test func theRecountKeepsUsageWhoseTranscriptIsGoneOrCannotBeRead() async throws {
    for deleted in [true, false] {
        let f = try recountFixture()
        try f.store.saveManifest(HistoryManifest(parserVersion: 3))
        let file = f.root.appendingPathComponent("-Users-me-b/s.jsonl")
        if deleted { try FileManager.default.removeItem(at: file) }
        else { try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path) }
        #expect(try await recount(f) == .healed)
        #expect(try saved(f.store) == ["a": TokenCounts(cacheWrite: 1_000, cacheWrite1h: 500),
                                       "b": TokenCounts(cacheWrite: 300)], "deleted: \(deleted)")
        #expect(try f.store.loadWindows().map(\.counts) == [TokenCounts(cacheWrite: 1_300, cacheWrite1h: 500)])
    }
}

/// A transcript that cannot be read now may be readable at the next launch. So
/// the recount runs once more then, and never a third time. What it can read now
/// it fills in now: that transcript may be gone by then.
@Test func theRecountRunsOnceMoreForATranscriptItCouldNotRead() async throws {
    for readableLater in [true, false] {
        let f = try recountFixture()
        let reset = Date(timeIntervalSince1970: 1_790_000_000)
        try f.store.saveManifest(HistoryManifest(lastObservedReset: reset, parserVersion: 3))
        let file = f.root.appendingPathComponent("-Users-me-b/s.jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(try await recount(f) == .healed)
        #expect(try saved(f.store) == ["a": TokenCounts(cacheWrite: 1_000, cacheWrite1h: 500),
                                       "b": TokenCounts(cacheWrite: 300)])
        #expect(try f.store.loadWindows().map(\.counts) == [TokenCounts(cacheWrite: 1_300, cacheWrite1h: 500)])
        #expect(try f.store.loadManifest().parserVersion == 3)

        try FileManager.default.removeItem(at: f.root.appendingPathComponent("-Users-me-a/s.jsonl"))
        if readableLater {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        }
        let b = readableLater ? 150 : 0
        #expect(try await recount(f) == .healed)
        #expect(try saved(f.store) == ["a": TokenCounts(cacheWrite: 1_000, cacheWrite1h: 500),
                                       "b": TokenCounts(cacheWrite: 300, cacheWrite1h: b)])
        #expect(try f.store.loadWindows().map(\.counts) == [TokenCounts(cacheWrite: 1_300, cacheWrite1h: 500 + b)])
        // Nothing of the second run is left for a later recount to trip over.
        #expect(try f.store.loadManifest() == HistoryManifest(lastObservedReset: reset,
                                                              parserVersion: TranscriptParser.version))
    }
}

/// Part of one block's usage is gone: the saved total stays.
@Test func theRecountNeverLowersABlock() async throws {
    let f = try recountFixture()
    try f.store.saveManifest(HistoryManifest(parserVersion: 3))
    try f.store.append(rows: [HistoryRow(bucket: f.bucket, project: "a", model: "claude-sonnet-5",
                                         counts: TokenCounts(input: 9, output: 40, cacheWrite: 1_400))])
    #expect(try await recount(f) == .healed)
    #expect(try saved(f.store)["a"] == TokenCounts(input: 9, output: 40, cacheWrite: 1_400, cacheWrite1h: 500))
    // Nor is the week's own total drawn up again from the blocks.
    #expect(try f.store.loadWindows().map(\.counts) == [TokenCounts(cacheWrite: 1_300, cacheWrite1h: 650)])
}

/// Claude Code moves a chat's transcript to another project folder when the chat
/// enters or leaves a worktree, so the recount finds saved usage under another
/// name. Only the kinds are taken from it: what is saved is neither moved,
/// counted again, nor added to.
@Test func theRecountTakesOnlyTheKindsFromAMovedTranscript() async throws {
    func check(_ name: String, a: Int, b: Int, _ change: (URL, Int) throws -> Void) async throws {
        let f = try recountFixture()
        try f.store.saveManifest(HistoryManifest(parserVersion: 3))
        try change(f.root, f.bucket)
        #expect(try await recount(f) == .healed, "\(name)")
        #expect(try saved(f.store) == ["a": TokenCounts(cacheWrite: 1_000, cacheWrite1h: a),
                                       "b": TokenCounts(cacheWrite: 300, cacheWrite1h: b)], "\(name)")
        #expect(try f.store.loadWindows().map(\.counts)
                == [TokenCounts(cacheWrite: 1_300, cacheWrite1h: a + b)], "\(name)")
    }
    func remove(_ root: URL, _ project: String) throws {
        try FileManager.default.removeItem(at: root.appendingPathComponent("-Users-me-\(project)/s.jsonl"))
    }
    try await check("the whole project moved", a: 500, b: 150) { root, bucket in
        try remove(root, "b"); try writeChat(root, "c", at: bucket, total: 300)
    }
    try await check("one of two chats moved", a: 500, b: 150) { root, bucket in
        try remove(root, "a")
        try writeChat(root, "a", at: bucket, total: 600)
        try writeChat(root, "c", at: bucket, total: 400)
    }
    try await check("split over two projects", a: 500, b: 150) { root, bucket in
        try remove(root, "b")
        try writeChat(root, "c", at: bucket, total: 200)
        try writeChat(root, "d", at: bucket, total: 100)
    }
    try await check("moved in beside another chat", a: 650, b: 0) { root, bucket in
        try remove(root, "b"); try writeChat(root, "a", at: bucket, total: 300, file: "moved")
    }
    try await check("usage that was never saved", a: 500, b: 150) { root, bucket in
        try writeChat(root, "c", at: bucket, total: 8_000)
    }
    try await check("more under its own name than was saved", a: 1_000, b: 150) { root, bucket in
        try writeChat(root, "a", at: bucket, total: 8_000, file: "more")
    }
}

/// One moved transcript has kinds for one missing project, not for two.
@Test func theRecountGivesTheKindsOfAMovedTranscriptOnce() async throws {
    let f = try recountFixture()
    try f.store.saveManifest(HistoryManifest(parserVersion: 3))
    try f.store.append(rows: [HistoryRow(bucket: f.bucket, project: "gone", model: "claude-sonnet-5",
                                         counts: TokenCounts(cacheWrite: 300))])
    try FileManager.default.moveItem(at: f.root.appendingPathComponent("-Users-me-b"),
                                     to: f.root.appendingPathComponent("-Users-me-c"))
    #expect(try await recount(f) == .healed)
    #expect(try saved(f.store).values.reduce(TokenCounts.zero, +)
            == TokenCounts(cacheWrite: 1_600, cacheWrite1h: 650))
}

/// Another model has another price, so its kinds are no stand-in.
@Test func theRecountNeverTakesKindsFromAnotherModel() async throws {
    let f = try recountFixture()
    try f.store.saveManifest(HistoryManifest(parserVersion: 3))
    try FileManager.default.removeItem(at: f.root.appendingPathComponent("-Users-me-b"))
    try writeChat(f.root, "c", at: f.bucket, total: 300, model: "claude-opus-5")
    #expect(try await recount(f) == .healed)
    #expect(try saved(f.store)["b"] == TokenCounts(cacheWrite: 300))
}

/// Burnline can quit after the kinds are saved and before the archive is marked,
/// and the next launch then counts again.
@Test func theRecountRunTwiceGivesTheSameKinds() async throws {
    let f = try recountFixture()
    let a = f.root.appendingPathComponent("-Users-me-a/s.jsonl"), c = f.root.appendingPathComponent("-Users-me-c")
    try FileManager.default.removeItem(at: a)
    try writeChat(f.root, "a", at: f.bucket, total: 700)
    try writeChat(f.root, "c", at: f.bucket, total: 2_000)
    for _ in 1...3 {
        try f.store.saveManifest(HistoryManifest(parserVersion: 3))
        #expect(try await recount(f) == .healed)
        // 350 under its own name, and 300 for the writes missing there.
        #expect(try saved(f.store)["a"] == TokenCounts(cacheWrite: 1_000, cacheWrite1h: 650))
    }
    // Nor does a later one take back what an earlier one found.
    try FileManager.default.removeItem(at: a)
    try FileManager.default.removeItem(at: c)
    try f.store.saveManifest(HistoryManifest(parserVersion: 3))
    #expect(try await recount(f) == .healed)
    #expect(try saved(f.store)["a"] == TokenCounts(cacheWrite: 1_000, cacheWrite1h: 650))
}

/// A history file that cannot be read now may be readable at the next launch.
@Test func theRecountIsAskedForAgainWhileAHistoryFileCannotBeRead() async throws {
    let f = try recountFixture()
    try f.store.saveManifest(HistoryManifest(parserVersion: 3))
    let file = f.store.directory.appendingPathComponent(HistoryFileName.forBucket(f.bucket))
    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
    #expect(try await recount(f) == .failed)
    #expect(try f.store.loadManifest().parserVersion == 3)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    #expect(try await recount(f) == .healed)
    #expect(try saved(f.store)["a"] == TokenCounts(cacheWrite: 1_000, cacheWrite1h: 500))
}

/// Without a readable manifest nothing says the totals are wrong, so they stay.
@Test func aLostManifestNeverMakesTheRecountReplaceWhatIsSaved() async throws {
    for text in [nil, "{not json"] as [String?] {
        let f = try recountFixture()
        let manifest = f.store.directory.appendingPathComponent("manifest.json")
        if let text { try Data(text.utf8).write(to: manifest) } else { try? FileManager.default.removeItem(at: manifest) }
        // The launch may save the last reset before the recount runs.
        try f.store.advanceAnchor(Date())
        try FileManager.default.removeItem(at: f.root.appendingPathComponent("-Users-me-b"))
        #expect(try await recount(f) == .healed)
        #expect(try saved(f.store) == ["a": TokenCounts(cacheWrite: 1_000, cacheWrite1h: 500),
                                       "b": TokenCounts(cacheWrite: 300)])
    }
}

/// An archive from before version 3 is replaced. That needs every transcript:
/// one that cannot be read would be counted as nothing.
@Test func anOlderArchiveIsNotReplacedWhileATranscriptCannotBeRead() async throws {
    for path in ["-Users-me-b/s.jsonl", "-Users-me-b"] {
        let f = try recountFixture()
        try f.store.saveManifest(HistoryManifest(parserVersion: 2))
        let before = try saved(f.store)
        let file = f.root.appendingPathComponent(path)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)
        #expect(try await recount(f) == .refused)
        #expect(try saved(f.store) == before)
        #expect(try f.store.loadManifest().parserVersion == 2)

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        #expect(try await recount(f) == .healed)
    }
}

// MARK: - Calibration

/// A reading typed in under "Calibrate" is compared with the usage counted that
/// day. One from before the kinds were read has the lower price for good, so
/// while one is in use this week is weighed the same way; otherwise the
/// estimate would jump by about a tenth on the day of the update.
@Test func anOldCalibrationIsComparedLikeForLike() throws {
    let weights = Weights.default
    let then = TokenCounts(cacheWrite: 1_000), now = TokenCounts(cacheWrite: 2_000, cacheWrite1h: 2_000)
    let json = #"{"id":"6F1C2C1E-0000-4000-8000-000000000001","timestamp":0,"observedPercent":40,"unitsInWindow":1250,"tokensInWindow":{"claude-sonnet-5":{"input":0,"output":0,"cacheWrite":1000,"cacheRead":0}}}"#
    let old = try JSONDecoder().decode(CalibrationAnchor.self, from: Data(json.utf8))
    #expect(old.tokensInWindow == ["claude-sonnet-5": then])
    func estimate(_ anchors: [CalibrationAnchor]) -> Double? {
        Calibration.estimatedPercent(tokensInWindow: ["claude-sonnet-5": now], anchors: anchors,
                                     weights: weights, now: old.timestamp)
    }
    #expect(estimate([old]) == 80)

    // A new reading knows both kinds, and is compared with both.
    let new = CalibrationAnchor(timestamp: old.timestamp, observedPercent: 40,
                                tokensInWindow: ["claude-sonnet-5": TokenCounts(cacheWrite: 1_000)], weights: weights)
    #expect(estimate([new]) == 128)
    // Beside an old one, every side goes back to the one price.
    #expect(estimate([old, new]) == 80)
}
