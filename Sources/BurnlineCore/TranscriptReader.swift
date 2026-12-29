import Foundation

/// Reads one transcript a piece at a time.
///
/// Reading files whole kept a first scan's transcripts in memory until it
/// ended: 1.3 GB for 1.2 GB of files. Each piece is freed before the next.
struct TranscriptReader {
    static let defaultPieceSize = 4 << 20

    /// What to do with text after the last newline.
    enum Tail {
        /// Leave it for the next scan: a live session is still writing it.
        case leave
        /// Parse it. A range is read once, so there is no next time.
        case parse
    }

    let parser: TranscriptParser
    var pieceSize = Self.defaultPieceSize

    /// `nil` when the file cannot be opened or read, so a caller never keeps
    /// half of one. `end` is just past the last byte that was parsed.
    func read(_ url: URL, from offset: Int, after continuation: TranscriptParser.Continuation?,
              tail: Tail) -> (parsed: TranscriptParser.Parsed, end: Int)? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        if offset > 0 {
            guard (try? handle.seek(toOffset: UInt64(offset))) != nil else { return nil }
        }
        return read(from: offset, after: continuation, tail: tail) {
            try handle.read(upToCount: pieceSize)
        }
    }

    /// The loop itself, given its pieces, so a test can fail a read partway.
    /// `nextPiece` returns nil or an empty piece at the end of the file.
    func read(from offset: Int, after continuation: TranscriptParser.Continuation?, tail: Tail,
              nextPiece: () throws -> Data?) -> (parsed: TranscriptParser.Parsed, end: Int)? {
        // One pass over the whole file, so a message whose lines fall in two
        // pieces is still one message, dated by its first line.
        var pass = parser.pass(after: continuation)
        var end = offset
        // The start of a line whose newline has not been read yet.
        var unfinished = Data()

        var isAtEnd = false
        while !isAtEnd {
            let couldRead = autoreleasepool { () -> Bool in
                let piece: Data?
                do { piece = try nextPiece() } catch { return false }
                guard let piece, !piece.isEmpty else {
                    isAtEnd = true
                    return true
                }
                // Only the new piece is searched, so one very long line costs
                // no more than the same bytes in short ones.
                guard let newline = piece.lastIndex(of: UInt8(ascii: "\n")) else {
                    unfinished.append(piece)
                    return true
                }
                unfinished.append(piece[piece.startIndex...newline])
                pass.consume(unfinished)
                end += unfinished.count
                unfinished = Data(piece[piece.index(after: newline)...])
                return true
            }
            guard couldRead else { return nil }
        }

        if tail == .parse, !unfinished.isEmpty {
            autoreleasepool { pass.consume(unfinished) }
            end += unfinished.count
        }
        return (pass.parsed, end)
    }
}
