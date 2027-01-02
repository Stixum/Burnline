import Foundation

/// Walks Claude Code's transcripts and folds new bytes into a `ScanCache`.
///
/// A cold scan of ~2,900 files takes about 6.4 seconds; steady state re-reads
/// only appended bytes, which is why every refresh can afford to run.
public struct TranscriptScanner: Sendable {
    public let rootURL: URL

    public init(rootURL: URL = TranscriptScanner.defaultRoot) {
        self.rootURL = rootURL
    }

    public static var defaultRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/projects")
    }

    public func scan(cache incoming: ScanCache, now: Date) throws -> ScanCache {
        // Cells hold raw tokens, so nothing here depends on the weights. A
        // weight change re-renders at read time and the cache survives it.
        //
        // Two things make one unusable: another version, and 🔴 a later clock
        // having trimmed it. A scan with the clock ahead drops cells this one
        // needs and keeps the offsets past them, and the archive was then
        // written from what was left. Either way, one cold scan.
        let retentionCutoff = now.addingTimeInterval(-ScanCache.retention)
        var cache = incoming.isCompatible && incoming.isWhole(from: retentionCutoff) ? incoming : ScanCache()
        cache.trimmedBefore = cache.trimmedBefore ?? 0
        let reader = TranscriptReader(parser: TranscriptParser())
        var seen = Set<String>()

        let keys: [URLResourceKey] = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )

        while let url = enumerator?.nextObject() as? URL {
            guard url.pathExtension == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true else { continue }

            let modifiedAt = values.contentModificationDate ?? .distantPast

            // Anything this old is evicted at the end of the scan, so reading it
            // is pure waste. Skipping before the open is the difference between
            // touching the whole 1.4 GB corpus and touching only recent sessions.
            // Deliberately not added to `seen`, so any stale cache entry for it
            // is dropped — the same outcome eviction would produce.
            guard modifiedAt >= retentionCutoff else { continue }

            let path = url.path
            seen.insert(path)
            let size = values.fileSize ?? 0

            var state = cache.files[path] ?? FileState()

            // A shrunken file was rewritten or truncated; its old cells are
            // no longer trustworthy, so start it over.
            if size < state.offset {
                state = FileState()
            }

            // Untouched since last time — nothing to do.
            if state.modifiedAt == modifiedAt, state.size == size, state.offset > 0 {
                cache.files[path] = state
                continue
            }

            // From `offset` to the last complete line. Never past a partial
            // trailing write: sessions are appended to live.
            guard let (parsed, newOffset) = reader.read(url, from: state.offset,
                                                        after: state.lastMessage, tail: .leave)
            else {
                // Not the new date and size: with those saved, the next scan
                // would take the file for one it has already read.
                cache.files[path] = state
                continue
            }
            for record in parsed.records {
                let key = String(Bucket.key(for: record.timestamp))
                let counts = TokenCounts(input: record.inputTokens,
                                         output: record.outputTokens,
                                         cacheWrite: record.cacheWriteTokens,
                                         cacheRead: record.cacheReadTokens)
                state.cells[key, default: [:]][record.model, default: .zero] += counts
            }
            state.offset = newOffset
            state.lastMessage = parsed.lastMessage
            if !parsed.workingDirectories.isEmpty {
                state.workingDirectories = (state.workingDirectories ?? []).union(parsed.workingDirectories)
            }
            state.size = size
            state.modifiedAt = modifiedAt
            cache.files[path] = state
        }

        // Forget files that no longer exist, then apply retention.
        cache.files = cache.files.filter { seen.contains($0.key) }
        cache.evict(before: retentionCutoff)
        return cache
    }
}
