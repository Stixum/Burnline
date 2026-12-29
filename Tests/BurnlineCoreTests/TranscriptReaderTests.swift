import Testing
import Foundation
@testable import BurnlineCore

// Files are read in pieces so a first scan does not hold every transcript in
// memory. Where a piece is cut must change nothing.

private let base = Date(timeIntervalSince1970: 1_790_000_000)

private func usage(_ id: String?, at seconds: Double, output: Int, model: String = "claude-opus-5-6",
                   padding: Int = 0) -> String {
    let stamp = base.addingTimeInterval(seconds).ISO8601Format()
    let idText = id.map { "\"id\":\"\($0)\"," } ?? ""
    let content = String(repeating: "ü", count: padding)
    let tokens = #"{"input_tokens":3,"output_tokens":\#(output),"cache_creation_input_tokens":7,"cache_read_input_tokens":11}"#
    let message = #"{\#(idText)"model":"\#(model)","content":"\#(content)","usage":\#(tokens)}"#
    return #"{"type":"assistant","timestamp":"\#(stamp)","cwd":"/Users/me/é","message":\#(message)}"#
}

/// Messages that span lines and 15-minute blocks, one line with no id, an
/// empty line, a line that is not JSON, and one line far longer than a piece.
private let text = [
    usage("a", at: 0, output: 1), usage("a", at: 1_000, output: 40), usage("a", at: 2_000, output: 90),
    "", #"{"type":"user","message":{"content":"hello"}}"#, "not json \"usage\"",
    usage(nil, at: 2_100, output: 5), usage(nil, at: 2_100, output: 5),
    usage("long", at: 3_000, output: 8, padding: 3_000), usage("long", at: 4_000, output: 9),
    usage("b", at: 5_000, output: 12, model: "claude-sonnet-5-6"),
].joined(separator: "\n") + "\n"

private func file(_ contents: String) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("burnline-reader-\(UUID().uuidString)/-Users-me-app")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent("s.jsonl")
    try Data(contents.utf8).write(to: url)
    return url
}

private func remove(_ url: URL) {
    try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent())
}

/// Every size from one byte up cuts lines, and characters, everywhere.
private let sizes = Array(1...40) + [97, 256, 1_000, 6_000, 1 << 20]

@Test func whereAPieceIsCutChangesNothing() throws {
    let url = try file(text)
    defer { remove(url) }
    let parser = TranscriptParser()
    let whole = parser.parse(Data(text.utf8), after: nil)
    #expect(whole.records.count == 5)
    #expect(whole.records.map(\.outputTokens) == [90, 5, 5, 9, 12])
    // The first message's growth stays in the block of its first line.
    #expect(whole.records[0].timestamp == base)
    for size in sizes {
        for tail in [TranscriptReader.Tail.leave, .parse] {
            let read = try #require(TranscriptReader(parser: parser, pieceSize: size)
                .read(url, from: 0, after: nil, tail: tail))
            #expect(read.parsed == whole, "\(size)-byte pieces")
            #expect(read.end == text.utf8.count)
        }
    }
}

/// A live session is still writing the last line. The scan leaves it, and the
/// next scan picks it up from there. A one-time read takes it if it is whole.
@Test func aLastLineWithNoNewlineIsLeftByAScanAndTakenByAFill() throws {
    let last = usage("c", at: 6_000, output: 77)
    let url = try file(text + last)
    defer { remove(url) }
    let parser = TranscriptParser()
    let without = parser.parse(Data(text.utf8), after: nil)
    let with = parser.parse(Data((text + last).utf8), after: nil)
    #expect(with.records.count == without.records.count + 1)
    for size in sizes {
        let reader = TranscriptReader(parser: parser, pieceSize: size)
        let scan = try #require(reader.read(url, from: 0, after: nil, tail: .leave))
        #expect(scan.parsed == without)
        #expect(scan.end == text.utf8.count)
        let fill = try #require(reader.read(url, from: 0, after: nil, tail: .parse))
        #expect(fill.parsed == with)
    }
}

/// The file grows between scans, cut mid-line and mid-message. The totals must
/// be those of one read of the finished file.
@Test func aFileStillBeingWrittenEndsAtTheSameTotals() throws {
    let bytes = Data(text.utf8)
    let parser = TranscriptParser()
    let whole = parser.parse(bytes, after: nil)
    func total(_ records: [UsageRecord]) -> [Int] {
        var sum = [0, 0, 0, 0]
        for record in records {
            sum[0] += record.inputTokens
            sum[1] += record.outputTokens
            sum[2] += record.cacheWriteTokens
            sum[3] += record.cacheReadTokens
        }
        return sum
    }
    let url = try file("")
    defer { remove(url) }
    for size in [1, 7, 64, 1_000, 1 << 20] {
        let reader = TranscriptReader(parser: parser, pieceSize: size)
        var offset = 0, last: TranscriptParser.Continuation?, records: [UsageRecord] = []
        let lengths = Array(stride(from: 0, to: bytes.count, by: 211)) + [bytes.count]
        for length in lengths {
            try bytes.prefix(length).write(to: url)
            let read = try #require(reader.read(url, from: offset, after: last, tail: .leave))
            (offset, last) = (read.end, read.parsed.lastMessage)
            records += read.parsed.records
        }
        #expect(offset == bytes.count)
        #expect(last == whole.lastMessage)
        #expect(total(records) == total(whole.records))
    }
}

@Test func aFileWithNoWholeLineKeepsItsPlace() throws {
    let url = try file(usage("a", at: 0, output: 1))
    defer { remove(url) }
    let earlier = TranscriptParser.Continuation(
        id: "z", counts: TokenCounts(input: 1, output: 2, cacheWrite: 3, cacheRead: 4))
    for size in [1, 50, 1 << 20] {
        let read = try #require(TranscriptReader(parser: TranscriptParser(), pieceSize: size)
            .read(url, from: 0, after: earlier, tail: .leave))
        #expect(read.end == 0)
        #expect(read.parsed.records.isEmpty)
        #expect(read.parsed.lastMessage == earlier)
    }
}

@Test func aFileThatCannotBeReadGivesNothing() throws {
    let url = try file(text)
    remove(url)
    let reader = TranscriptReader(parser: TranscriptParser())
    #expect(reader.read(url, from: 0, after: nil, tail: .parse) == nil)
    // Not a file at all: a folder.
    #expect(reader.read(FileManager.default.temporaryDirectory, from: 0, after: nil, tail: .parse) == nil)
}

/// A read that fails partway gives nothing, not the lines before the failure:
/// a scan would keep those, and count the file as read.
@Test func aReadThatFailsPartwayGivesNothing() {
    struct Failed: Error {}
    let reader = TranscriptReader(parser: TranscriptParser())
    for tail in [TranscriptReader.Tail.leave, .parse] {
        var pieces = [Data(text.utf8)]
        let whole = reader.read(from: 0, after: nil, tail: tail) { pieces.popLast() }
        #expect(whole?.parsed.records.count == 5)

        pieces = [Data(text.utf8)]
        let failed = reader.read(from: 0, after: nil, tail: tail) {
            guard let piece = pieces.popLast() else { throw Failed() }
            return piece
        }
        #expect(failed == nil)
    }
}

/// The history fill reads a file once, so it takes a last line that has no
/// newline yet. A scan leaves the same line for next time.
@Test func theFillCountsALastLineWithNoNewline() throws {
    let url = try file(text + usage("c", at: 6_000, output: 77))
    defer { remove(url) }
    let now = base.addingTimeInterval(86_400)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
    let root = url.deletingLastPathComponent().deletingLastPathComponent()

    let fill = try HistoryFill(rootURL: root).cells(from: base, to: now)
    let filled: Int = fill.rows.map(\.counts.output).reduce(0, +)
    #expect(filled == 90 + 5 + 5 + 9 + 12 + 77)

    let cache = try TranscriptScanner(rootURL: root).scan(cache: ScanCache(), now: now)
    #expect(cache.files.values.first?.offset == text.utf8.count)
}

/// The scan and the fill both go through the reader. Files longer than one
/// real piece, so the default size is cut too.
@Test func aScanAndAFillOfALongFileMatchOneWholeParse() throws {
    let lines = (0..<1_500).map { usage("m\($0 / 3)", at: Double($0 * 20), output: $0, padding: 2_000) }
    let long = lines.joined(separator: "\n") + "\n"
    #expect(long.utf8.count > TranscriptReader.defaultPieceSize)
    let url = try file(long)
    defer { remove(url) }
    let whole = TranscriptParser().parse(Data(long.utf8), after: nil)
    let now = base.addingTimeInterval(86_400)
    try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
    let root = url.deletingLastPathComponent().deletingLastPathComponent()

    let cache = try TranscriptScanner(rootURL: root).scan(cache: ScanCache(), now: now)
    let state = try #require(cache.files.values.first)
    #expect(state.offset == long.utf8.count)
    #expect(state.lastMessage == whole.lastMessage)
    var expected: [String: TokenCounts] = [:]
    for record in whole.records {
        expected[String(Bucket.key(for: record.timestamp)), default: .zero]
            += TokenCounts(input: record.inputTokens, output: record.outputTokens,
                           cacheWrite: record.cacheWriteTokens, cacheRead: record.cacheReadTokens)
    }
    var scanned: [String: TokenCounts] = [:]
    for (key, models) in state.cells {
        for counts in models.values { scanned[key, default: .zero] += counts }
    }
    #expect(scanned == expected)

    let fill = try HistoryFill(rootURL: root).cells(from: base, to: now)
    #expect(fill.filesOpened == 1)
    var filled: [String: TokenCounts] = [:]
    for row in fill.rows { filled[String(row.bucket / 900), default: .zero] += row.counts }
    #expect(filled == expected)
}
