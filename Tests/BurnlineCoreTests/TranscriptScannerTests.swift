import Testing
import Foundation
@testable import BurnlineCore

/// Yesterday, not a literal date: records older than `ScanCache.retention`
/// have their buckets pruned, so a hardcoded timestamp turns every test here
/// into a time bomb that starts failing 14 days later — which is exactly what
/// happened to the original `2026-08-10T18:51:57.446Z` on 2026-08-24.
private let recentISO: String = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: Date().addingTimeInterval(-86_400))
}()

private func line(output: Int, at iso: String = recentISO,
                  model: String = "claude-sonnet-5") -> String {
    """
    {"type":"assistant","timestamp":"\(iso)","message":{"model":"\(model)","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":\(output)}}}\n
    """
}

private struct TempDir: ~Copyable {
    let url: URL
    init() {
        url = Scratch.root
            .appendingPathComponent("burnline-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func write(_ contents: String, to name: String) -> URL {
        let target = url.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: target.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? contents.write(to: target, atomically: true, encoding: .utf8)
        return target
    }
    func append(_ contents: String, to name: String) {
        let target = url.appendingPathComponent(name)
        guard let handle = try? FileHandle(forWritingTo: target) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(contents.utf8))
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}

private let never = Date(timeIntervalSince1970: 0)

/// Real "now": the temp files carry real mtimes, and the scanner evicts
/// anything older than `now - 14 days`. Passing `.distantFuture` here would
/// put the retention cutoff in the future and evict every file just scanned.
private let scanTime = Date()

@Test func scansASingleFile() throws {
    let dir = TempDir()
    _ = dir.write(line(output: 100), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    let cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    // 100 output x 5.0 x sonnet 1.0
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)
}

@Test func ignoresNonJSONLFiles() throws {
    let dir = TempDir()
    _ = dir.write(line(output: 100), to: "proj/a.jsonl")
    _ = dir.write(line(output: 100), to: "proj/notes.txt")
    let scanner = TranscriptScanner(rootURL: dir.url)
    let cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)
}

@Test func secondScanReadsOnlyAppendedBytes() throws {
    let dir = TempDir()
    _ = dir.write(line(output: 100), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    let firstOffset = cache.files.values.first!.offset

    dir.append(line(output: 100), to: "proj/a.jsonl")
    cache = try scanner.scan(cache: cache, now: scanTime)

    #expect(cache.files.values.first!.offset > firstOffset)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 1000) < 1e-9)
}

@Test func rescanningAnUnchangedFileDoesNotDoubleCount() throws {
    let dir = TempDir()
    _ = dir.write(line(output: 100), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    cache = try scanner.scan(cache: cache, now: scanTime)
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)
}

/// What a scan could not read is still there to be read later: the place must
/// not move past it. Both a known file that grew and one never read before.
@Test func aFileThatCannotBeReadKeepsItsPlaceAndIsCountedLater() throws {
    let dir = TempDir()
    let known = dir.write(line(output: 100), to: "proj/known.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    func place(_ name: String) -> Int? {
        cache.files.first { $0.key.hasSuffix("/\(name)") }?.value.offset
    }
    let before = try #require(place("known.jsonl"))
    #expect(before == line(output: 100).utf8.count)

    dir.append(line(output: 20), to: "proj/known.jsonl")
    let new = dir.write(line(output: 3), to: "proj/new.jsonl")
    for url in [known, new] {
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
    }
    #expect(throws: (any Error).self) { try Data(contentsOf: known) }
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(place("known.jsonl") == before)
    // Never read, so there is no place to keep.
    #expect(place("new.jsonl") == nil)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)

    for (url, name) in [(known, "known"), (new, "new")] {
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        dir.append(line(output: 1), to: "proj/\(name).jsonl")
    }
    cache = try scanner.scan(cache: cache, now: scanTime)
    // 100 + 20 + 1, and 3 + 1: every line once. x 5.0 output x 1.0 sonnet
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 625) < 1e-9)
}

/// Both tests below change only the permissions, which leaves a file's date and
/// size alone: the next scan has nothing but its own memory to go on.
private func setReadable(_ readable: Bool, _ url: URL) throws {
    try FileManager.default.setAttributes([.posixPermissions: readable ? 0o644 : 0o000],
                                          ofItemAtPath: url.path)
}

/// A session can write its last line, fail to be read once, and never write
/// again. That line was skipped for good, because the failed scan had already
/// saved the file's new date and size.
@Test func aFileThatCouldNotBeReadOnceIsReadAgainEvenIfNothingNewWasWritten() throws {
    let dir = TempDir()
    let file = dir.write(line(output: 100), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    let before = try scanner.scan(cache: ScanCache(), now: scanTime)

    dir.append(line(output: 20), to: "proj/a.jsonl")
    try setReadable(false, file)
    #expect(throws: (any Error).self) { try Data(contentsOf: file) }
    let missed = try scanner.scan(cache: before, now: scanTime)
    // Equal, so a file that stays unreadable does not rewrite the saved cache
    // every minute either.
    #expect(missed == before)

    try setReadable(true, file)
    let after = try scanner.scan(cache: missed, now: scanTime)
    #expect(abs(after.units(from: never, to: .distantFuture, weights: .default) - 600) < 1e-9)
}

/// A file that was rewritten shorter loses its old place even when it cannot be
/// read. Kept, that place would point into the middle of the new text.
@Test func aRewrittenFileThatCannotBeReadStartsOverLater() throws {
    let dir = TempDir()
    let file = dir.write(line(output: 100) + line(output: 100), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)

    _ = dir.write(line(output: 7), to: "proj/a.jsonl")
    try setReadable(false, file)
    cache = try scanner.scan(cache: cache, now: scanTime)

    // Longer than the old place by the time it can be read.
    try setReadable(true, file)
    dir.append(line(output: 8) + line(output: 9), to: "proj/a.jsonl")
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 24 * 5) < 1e-9)
}

@Test func aTrailingPartialLineIsRereadIntact() throws {
    let dir = TempDir()
    let complete = line(output: 100)
    let full = line(output: 200)
    let partial = String(full.dropLast(30))   // no trailing newline
    _ = dir.write(complete + partial, to: "proj/a.jsonl")

    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)

    // Complete the partial line; its full value must now be counted exactly once.
    dir.append(String(full.suffix(30)), to: "proj/a.jsonl")
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 1500) < 1e-9)
}

@Test func aTruncatedFileIsRereadWholeRatherThanDoubleCounted() throws {
    let dir = TempDir()
    _ = dir.write(line(output: 100) + line(output: 100), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 1000) < 1e-9)

    // Rewrite shorter — offset now exceeds size.
    _ = dir.write(line(output: 100), to: "proj/a.jsonl")
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)
}

/// The scan records the model id per cell; the multiplier is chosen at read
/// time. Both halves have to line up or the id is dead weight.
@Test func theScannedModelIdSelectsTheMultiplier() throws {
    let dir = TempDir()
    _ = dir.write(line(output: 100, model: "claude-opus-5"), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    let cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    // 100 x 5.0 output x 2.5 opus
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 1250) < 1e-9)
}

@Test func missingRootDirectoryYieldsAnEmptyCache() throws {
    let missing = URL(fileURLWithPath: "/tmp/burnline-does-not-exist-\(UUID().uuidString)")
    let scanner = TranscriptScanner(rootURL: missing)
    let cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    #expect(cache.files.isEmpty)
}

@Test func entriesForDeletedFilesAreDropped() throws {
    let dir = TempDir()
    let file = dir.write(line(output: 100), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    #expect(cache.files.count == 1)

    try FileManager.default.removeItem(at: file)
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(cache.files.isEmpty)
}

@Test func filesOlderThanRetentionAreSkippedWithoutReading() throws {
    let dir = TempDir()
    let old = dir.write(line(output: 100), to: "proj/old.jsonl")
    _ = dir.write(line(output: 100), to: "proj/new.jsonl")

    // Backdate past the 14-day retention cutoff.
    try FileManager.default.setAttributes(
        [.modificationDate: scanTime.addingTimeInterval(-20 * 86_400)], ofItemAtPath: old.path)

    let scanner = TranscriptScanner(rootURL: dir.url)
    let cache = try scanner.scan(cache: ScanCache(), now: scanTime)

    #expect(cache.files.count == 1)
    #expect(cache.files.keys.first?.hasSuffix("new.jsonl") == true)
    // Only the fresh file's usage counted.
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)
}

/// Not a behaviour this file introduces — a precondition `UsageStore` now leans
/// on. It skips persisting when the scan returns a cache equal to the one it
/// went in with, so if a no-op rescan ever produced an unequal cache the app
/// would silently go back to rewriting hundreds of KB every 60s forever.
@Test func aNoOpRescanProducesAnIdenticalCache() throws {
    let dir = TempDir()
    _ = dir.write(line(output: 100), to: "proj/a.jsonl")
    _ = dir.write(line(output: 250), to: "proj/nested/b.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)

    let first = try scanner.scan(cache: ScanCache(), now: scanTime)
    let second = try scanner.scan(cache: first, now: scanTime)

    #expect(second == first)
}

// MARK: - Weights are no longer baked into the cache

private func weights(output: Double) -> Weights {
    var weights = Weights.default
    weights.output = output
    return weights
}

/// The deliberate inversion of `changingWeightsRescoresEveryBucket`, which this
/// replaces. Cells hold raw tokens, so a weight change is a read-time
/// re-render: the scanner never sees the weights, a warm scan reuses the cache
/// untouched, and the same cells render to a different total. Deleted with it:
/// `aCacheWithNoRecordedWeightsIsRescored`, which policed the same vanished rule.
@Test func aWeightChangeNoLongerTriggersARescan() throws {
    let dir = TempDir()
    _ = dir.write(line(output: 100), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)

    let first = try scanner.scan(cache: ScanCache(), now: scanTime)
    #expect(abs(first.units(from: never, to: .distantFuture,
                            weights: weights(output: 5)) - 500) < 1e-9)

    // Warm: the same untouched file. A re-read from zero would reset and
    // re-advance the offset to the same place, so assert the whole of `files` is
    // unmoved — a full rescan would double the cells too.
    let second = try scanner.scan(cache: first, now: scanTime)
    #expect(second.files == first.files)

    // Tenfold output weight, with no rescan in between.
    #expect(abs(second.units(from: never, to: .distantFuture,
                             weights: weights(output: 50)) - 5_000) < 1e-9)
}

// MARK: - One message, several content blocks

private func blockLine(id: String, output: Int) -> String {
    """
    {"type":"assistant","timestamp":"\(recentISO)","message":{"id":"\(id)","model":"claude-sonnet-5","usage":{"input_tokens":0,"cache_creation_input_tokens":0,"cache_read_input_tokens":0,"output_tokens":\(output)}}}\n
    """
}

@Test func aMultiBlockMessageIsCountedOnceAcrossIncrementalScans() throws {
    let dir = TempDir()
    _ = dir.write(blockLine(id: "msg_a", output: 100) + blockLine(id: "msg_a", output: 100),
                  to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)

    // The third block of the same message lands after the first scan.
    dir.append(blockLine(id: "msg_a", output: 100), to: "proj/a.jsonl")
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 500) < 1e-9)

    dir.append(blockLine(id: "msg_b", output: 100), to: "proj/a.jsonl")
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 1000) < 1e-9)
}

/// The provisional-then-final shape across the scan boundary: the first scan
/// sees 8 output tokens, the next sees the same message's final 5,527. The
/// total must be 5,527 — not 8 (first wins) and not 5,535 (counted twice).
@Test func aFinalFigureLandingAfterTheScanBoundaryReplacesTheProvisionalOne() throws {
    let dir = TempDir()
    _ = dir.write(blockLine(id: "msg_a", output: 8), to: "proj/a.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 40) < 1e-9)

    dir.append(blockLine(id: "msg_a", output: 5_527), to: "proj/a.jsonl")
    cache = try scanner.scan(cache: cache, now: scanTime)
    #expect(abs(cache.units(from: never, to: .distantFuture, weights: .default) - 5_527 * 5) < 1e-9)
}

/// Kept across incremental reads: an append that names no new directory must
/// not forget the ones already seen.
@Test func theScannerKeepsEveryWorkingDirectoryAFileHasNamed() throws {
    let dir = TempDir()
    func cwdLine(_ cwd: String, id: String) -> String {
        """
        {"type":"assistant","cwd":"\(cwd)","timestamp":"\(recentISO)","message":{"id":"\(id)","model":"claude-sonnet-5","usage":{"output_tokens":5}}}\n
        """
    }
    _ = dir.write(cwdLine("/Users/me/Projects/bus-times", id: "a"),
                  to: "projects/-Users-me-Projects-bus-times/s.jsonl")
    let scanner = TranscriptScanner(rootURL: dir.url)
    var cache = try scanner.scan(cache: ScanCache(), now: Date())
    dir.append(line(output: 3), to: "projects/-Users-me-Projects-bus-times/s.jsonl")
    cache = try scanner.scan(cache: cache, now: Date().addingTimeInterval(1))

    let state = try #require(cache.files.values.first)
    #expect(state.workingDirectories == ["/Users/me/Projects/bus-times"])
}

