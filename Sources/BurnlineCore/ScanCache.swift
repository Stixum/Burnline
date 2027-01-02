import Foundation

/// What we know about one transcript file.
public struct FileState: Equatable, Sendable, Codable {
    public var modifiedAt: Date
    public var size: Int
    /// Byte offset of the end of the last *complete* line consumed.
    public var offset: Int
    /// Bucket key (as a string, so it survives JSON) → model → raw counts.
    ///
    /// Nested rather than a `"\(bucket)|\(model)"` composite: a delimiter
    /// appearing in a model id would silently corrupt the key.
    public var cells: [String: [String: TokenCounts]]
    /// The last message consumed and the counts already credited to it, so a
    /// message whose lines straddle `offset` is neither counted again nor
    /// left at its provisional figure. Optional with no version bump: a v2
    /// cache predating it decodes with `nil`, which at worst miscounts one
    /// straddling message, once.
    public var lastMessage: TranscriptParser.Continuation?
    /// Every `cwd` this file's usage lines have named, which is where the
    /// project's display name comes from. Optional with no version bump, like
    /// `lastMessage`: a file cached before it falls back to the folder name
    /// until it is next appended to.
    public var workingDirectories: Set<String>?

    public init(modifiedAt: Date = .distantPast, size: Int = 0, offset: Int = 0,
                cells: [String: [String: TokenCounts]] = [:],
                lastMessage: TranscriptParser.Continuation? = nil,
                workingDirectories: Set<String>? = nil) {
        self.modifiedAt = modifiedAt
        self.size = size
        self.offset = offset
        self.cells = cells
        self.lastMessage = lastMessage
        self.workingDirectories = workingDirectories
    }
}

/// Persistent incremental scan state. Lives at
/// `~/Library/Application Support/Burnline/scan-cache.json`.
public struct ScanCache: Equatable, Sendable, Codable {
    /// v4 (2027-01-01): cells know how much of the cache writes are the 1-hour
    /// kind. v3 (2026-10-01): cells are one record per MESSAGE, the per-field maximum
    /// across its lines. v2 summed every line, two to three times per
    /// tool-using turn, and an unchanged file is never re-read until it ages
    /// out — so an older cache has to be discarded, not kept. One cold scan.
    public static let currentVersion = 4
    /// Files untouched for longer than this are dropped.
    public static let retention: TimeInterval = 14 * 86_400

    public var version: Int
    public var files: [String: FileState]
    /// The bucket key below which cells were taken out of files that are still
    /// here, 0 for none. 🔴 Such a file keeps its offset, so what it lost is
    /// never read again: harmless while the clock moves forward, a silent hole
    /// once it is set back. `isWhole(from:)` is the test.
    ///
    /// Nil is a cache from a build before this: nobody knows what it lost.
    /// Optional with no version bump, so an older build still loads the file,
    /// and drops the key when it saves.
    public var trimmedBefore: Int?

    public init(version: Int = ScanCache.currentVersion, files: [String: FileState] = [:],
                trimmedBefore: Int? = nil) {
        self.trimmedBefore = trimmedBefore
        self.version = version
        self.files = files
    }

    public var isCompatible: Bool { version == Self.currentVersion }

    /// Whether every file here still holds all its cells since `cutoff`.
    public func isWhole(from cutoff: Date) -> Bool {
        files.isEmpty || (trimmedBefore ?? .max) <= Bucket.key(for: cutoff)
    }

    /// Total weighted units in `[start, end)`, weighted at READ time.
    ///
    /// Deliberately an explicit overload rather than a defaulted `weights:`
    /// parameter: a default argument generator is emitted into each *caller's*
    /// object file, so adding a default renames the symbol every caller
    /// references. This project has been bitten by exactly that before.
    public func units(from start: Date, to end: Date, weights: Weights) -> Double {
        let lower = Bucket.key(for: start)
        let upper = Bucket.key(for: end)
        let resolved = ConsumptionModel.ResolvedRates(models: modelsPresent, weights: weights)
        var total = 0.0
        for state in files.values {
            for (rawKey, byModel) in state.cells {
                guard let key = Int(rawKey), key >= lower, key < upper else { continue }
                for (model, counts) in byModel {
                    total += ConsumptionModel.units(for: counts, rate: resolved[model],
                                                    weights: weights)
                }
            }
        }
        return total
    }

    /// Raw tokens in `[start, end)` by model: what a calibration anchor keeps,
    /// so it can be re-weighted later. Same bucket rule as `units`.
    public func tokens(from start: Date, to end: Date) -> [String: TokenCounts] {
        let lower = Bucket.key(for: start)
        let upper = Bucket.key(for: end)
        var totals: [String: TokenCounts] = [:]
        for state in files.values {
            for (rawKey, byModel) in state.cells {
                guard let key = Int(rawKey), key >= lower, key < upper else { continue }
                for (model, counts) in byModel { totals[model, default: .zero] += counts }
            }
        }
        return totals
    }

    /// Every model id in the cache, for one-shot rate resolution.
    var modelsPresent: Set<String> {
        var models = Set<String>()
        for state in files.values {
            for byModel in state.cells.values { models.formUnion(byModel.keys) }
        }
        return models
    }

    /// Drops files not modified since `cutoff`, and stale buckets inside the
    /// files that survive.
    ///
    /// If an evicted file is touched again it re-reads from zero; the buckets it
    /// recomputes fall outside any live window, so the double-read is harmless.
    ///
    /// The per-bucket half matters for the opposite case: a file appended to
    /// continuously never ages out, so without it that file's buckets would
    /// accumulate forever. Retention is longer than any window, so a bucket
    /// below the cutoff can never be counted again.
    public mutating func evict(before cutoff: Date) {
        let oldestKey = Bucket.key(for: cutoff)
        var trimmed = false
        files = files.compactMapValues { state in
            guard state.modifiedAt >= cutoff else { return nil }
            var state = state
            let held = state.cells.count
            state.cells = state.cells.filter { key, _ in
                guard let key = Int(key) else { return false }
                return key >= oldestKey
            }
            if state.cells.count < held { trimmed = true }
            return state
        }
        // Only when something went: moving it every quarter hour would rewrite
        // the cache file all night on an idle Mac.
        if trimmed { trimmedBefore = max(trimmedBefore ?? 0, oldestKey) }
    }
}
