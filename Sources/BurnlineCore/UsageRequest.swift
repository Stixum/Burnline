import Foundation

/// Asking Claude Code for usage with its `get_usage` control request, the
/// refresh `UsagePoller` tries before driving `/usage` in a pty.
///
/// **What it is.** Claude Code's stream-json control protocol (the one the
/// Agent SDK speaks) answers a `get_usage` request with the same figures
/// `/usage` shows, and like `/usage` it rewrites `cachedUsageUtilization` in
/// `~/.claude.json` with a new `fetchedAtMs`. So everything downstream (the
/// store's "did `fetchedAtMs` move" test, `UtilizationStore`, the high-water
/// mark) is unchanged: this only replaces how the refresh is triggered.
///
/// **Why it goes first.** Measured on 2026-12-18 against the pty poll, four
/// reads each, Claude Code 2.1.287 and 2.1.335:
/// - it refreshed the cache in 2.2 to 3.9 s against 19 s;
/// - it used 1.4 to 2.7 CPU-seconds against 6.5 to 9.6;
/// - it made no model request, where the pty poll's debug log shows one
///   Haiku `/v1/messages` call tagged `quota_check` per run;
/// - it added no `projects` entry to `~/.claude.json`, and neither wrote a
///   transcript or a `history.jsonl` line;
/// - all seven readings agreed within 0.3 points.
///
/// ⚠️ **It is experimental.** The SDK exposes it as
/// `usage_EXPERIMENTAL_MAY_CHANGE_DO_NOT_RELY_ON_THIS_API_YET` (0.3.169,
/// 2026-06-08). A build that drops it answers `Unsupported control request
/// subtype`, which `RefreshMethod` turns into a fallback to the pty. A build
/// that answers but never refreshes is caught by the cache not moving.
///
/// 🔴 **`skip_behaviors` is not optional.** Without it Claude Code scans the
/// last seven days of transcripts to describe usage patterns before
/// answering: 30 s, slower than the pty it replaces.
public enum UsageRequest {

    /// Claude Code's arguments.
    ///
    /// - `-p` with stream-json in and out and no prompt: a session that waits
    ///   for control requests on stdin and exits cleanly when stdin closes.
    ///   `--verbose` is required by `--output-format stream-json` in print mode.
    /// - `--strict-mcp-config` with no `--mcp-config`: no MCP servers start
    ///   (R6, 2026-12-18: 1.35 CPU-seconds against 2.1 to 2.6 without it).
    /// - `--no-session-persistence`: nothing of this session is written to disk.
    /// - `--model haiku`, as the pty poll does: if a future build ever makes a
    ///   model call here, it is the cheapest one.
    ///
    /// No `initialize` request is sent: measured unnecessary on both builds.
    public static let arguments = [
        "-p",
        "--input-format", "stream-json",
        "--output-format", "stream-json",
        "--verbose",
        "--strict-mcp-config",
        "--no-session-persistence",
        "--model", "haiku",
    ]

    /// Matches our request to its answer. Other lines (hook output from the
    /// user's plugins, system messages) come first and are skipped.
    static let requestId = "burnline-usage"

    /// How long to wait for the answer before giving up on this attempt. The
    /// slowest measured answer was 4.5 s; a cold start with many plugins is
    /// slower, and a miss costs only a pty poll.
    public static let deadline: TimeInterval = 20

    /// The one line written to Claude Code's stdin, newline included.
    public static var requestLine: Data {
        let request: [String: Any] = [
            "type": "control_request",
            "request_id": requestId,
            "request": ["subtype": "get_usage", "skip_behaviors": true],
        ]
        // Cannot fail: every value above is a JSON type.
        var data = (try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys])) ?? Data()
        data.append(0x0A)
        return data
    }

    /// What Claude Code said.
    public enum Reply: Equatable, Sendable {
        /// The account has plan limits and the figures are in the answer.
        case limits
        /// `rate_limits_available: false`: signed out, or an account with no
        /// plan limits (an API key). Measured signed out on 2026-12-18.
        case unavailable
        /// This build does not know `get_usage`: the request was dropped or
        /// renamed. Structural, so it holds until Claude Code changes.
        case unsupported
        /// An answer this build cannot read: the shape changed. Structural too.
        case malformed
        /// Any other error, e.g. the fetch failed. Its text is never kept: an
        /// error can quote anything, and this path never prints it.
        case failed
    }

    /// The reply, if `line` is the answer to our request; nil for every other
    /// line, including answers to requests that are not ours.
    ///
    /// Only the keys this needs are read. The stream can also carry the
    /// account's email and organization (in `initialize`'s answer and in
    /// system messages), and nothing here keeps or prints a line.
    public static func reply(fromLine line: Data) -> Reply? {
        guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
              object["type"] as? String == "control_response",
              let response = object["response"] as? [String: Any],
              response["request_id"] as? String == requestId
        else { return nil }

        if response["subtype"] as? String == "error" || response["error"] != nil {
            let message = response["error"] as? String ?? ""
            return message.localizedCaseInsensitiveContains("unsupported control request")
                ? .unsupported : .failed
        }
        guard let answer = response["response"] as? [String: Any],
              let available = answer["rate_limits_available"] as? Bool
        else { return .malformed }
        guard available else { return .unavailable }
        return answer["rate_limits"] is [String: Any] ? .limits : .malformed
    }

    /// Frames Claude Code's stdout into lines and picks out our answer, for
    /// `UsagePoller`'s drain, which hands it whatever each `read` returned.
    ///
    /// - A line can arrive split across reads; it is held until its newline.
    /// - Every other line (hook output, system messages) comes first and is
    ///   skipped, so the first answer to our request wins and later bytes are
    ///   not held.
    /// - A line longer than `lineLimit` is not the answer (ours is under a
    ///   kilobyte); it is dropped through its newline rather than held, and
    ///   its tail is never read as a line of its own.
    public struct Scanner: Sendable {
        public static let lineLimit = 4_000_000

        public private(set) var reply: Reply?
        /// Bytes after the last newline, at most `lineLimit` of them.
        public private(set) var pending = Data()
        private var discarding = false

        public init() {}

        /// The reply, the one time it completes; nil before and after.
        public mutating func feed(_ bytes: Data) -> Reply? {
            guard reply == nil else { return nil }
            var rest = bytes[...]
            while let newline = rest.firstIndex(of: 0x0A) {
                let piece = rest[rest.startIndex..<newline]
                rest = rest[rest.index(after: newline)...]
                if discarding { discarding = false; continue }
                var line = pending
                line.append(contentsOf: piece)
                pending = Data()
                if let found = UsageRequest.reply(fromLine: line) {
                    reply = found
                    return found
                }
            }
            guard !discarding else { return nil }
            pending.append(contentsOf: rest)
            if pending.count > Self.lineLimit {
                pending = Data()
                discarding = true
            }
            return nil
        }
    }
}

/// Which way `UsagePoller` refreshes: `get_usage` first, the pty `/usage`
/// poll as the fallback. Pure, so the rule is tested; the poller holds one and
/// `RefreshMethodStore` keeps it across launches.
///
/// **The rule.**
/// 1. Try `get_usage` unless this Claude Code build has already lost it.
/// 2. An attempt after which the cache moved is a success, whatever the
///    answer said: the cache is what the store reads, not the answer.
/// 3. An attempt that did not move it falls back to the pty for this poll.
///    Only an answer from a snapshot under a minute old is excused: there
///    was nothing to refresh.
/// 4. `unsupported` or `malformed` loses `get_usage` for this build at once.
/// 5. Otherwise it is lost after two strikes with no success between. A
///    strike is an attempt the pty then refreshed what `get_usage` did not:
///    evidence of a break. Both failing (offline, a 429, an outage) is
///    evidence of nothing and is not a strike.
/// 6. A different Claude Code build (another path, or the same path
///    rewritten by an update) tries `get_usage` again, with no strikes.
public struct RefreshMethod: Equatable, Sendable, Codable {
    public static let currentVersion = 1

    public enum Method: String, Equatable, Sendable, Codable {
        case getUsage = "get_usage"
        case pty
    }

    /// Why `get_usage` was given up for a build.
    public enum Reason: String, Equatable, Sendable, Codable {
        /// It answered `Unsupported control request subtype`.
        case unsupported
        /// It answered in a shape this build cannot read.
        case malformed
        /// It answered without refreshing the cache, twice, while the pty did.
        case answeredWithoutRefreshing = "answered_without_refreshing"
        /// It gave no answer in time, twice, while the pty refreshed.
        case noAnswer = "no_answer"

        /// For the probe and the poll log.
        public var description: String {
            switch self {
            case .unsupported: "Claude Code does not support get_usage"
            case .malformed: "Claude Code's get_usage answer could not be read"
            case .answeredWithoutRefreshing: "get_usage answered twice without refreshing while /usage did"
            case .noAnswer: "get_usage gave no answer twice while /usage refreshed"
            }
        }
    }

    /// `get_usage` lost for one build.
    public struct Fallback: Equatable, Sendable, Codable {
        public let build: String
        public let reason: Reason
        /// When it was given up, for the probe's "refresh method" line.
        public let since: TimeInterval
    }

    /// How one `get_usage` attempt ended.
    public enum Attempt: Equatable, Sendable {
        case reply(UsageRequest.Reply)
        /// No answer before the deadline, or Claude Code exited first.
        case noAnswer
    }

    /// What the poller does next.
    public enum Next: Equatable, Sendable {
        case done
        case ptyThisTime
    }

    /// How fresh a snapshot `get_usage` answers from without fetching
    /// (Claude Code 2.1.287 and 2.1.335: 60 000 ms).
    public static let snapshotReuse: TimeInterval = 60

    /// Strikes that give `get_usage` up: see the rule above.
    public static let strikesToFallBack = 2

    public var version: Int
    public private(set) var fallback: Fallback?
    /// Strikes since the last success (rule 5).
    public private(set) var strikes: Int
    /// The build the strikes were counted against.
    public private(set) var strikesBuild: String?
    /// Why the last attempt fell back, held until the pty's verdict.
    private var pending: Reason?

    private enum CodingKeys: String, CodingKey { case version, fallback, strikes, strikesBuild }

    public static let initial = RefreshMethod(version: currentVersion, fallback: nil, strikes: 0,
                                              strikesBuild: nil, pending: nil)

    public var isCompatible: Bool { version == Self.currentVersion }

    /// Which way to refresh with this Claude Code build.
    public func method(for build: String) -> Method {
        fallback?.build == build ? .pty : .getUsage
    }

    /// Folds in one `get_usage` attempt.
    ///
    /// - Parameters:
    ///   - cacheMoved: whether `fetchedAtMs` moved across the attempt.
    ///   - cacheAge: the cache's age when the attempt began, nil when there
    ///     was none.
    public mutating func record(_ attempt: Attempt, build: String, cacheMoved: Bool,
                                cacheAge: TimeInterval?, now: TimeInterval) -> Next {
        if strikesBuild != build { strikes = 0; strikesBuild = build }
        pending = nil
        // Rule 2, before the answer is looked at.
        if cacheMoved { strikes = 0; return .done }

        switch attempt {
        case .reply(.unsupported):
            fallback = Fallback(build: build, reason: .unsupported, since: now)
        case .reply(.malformed):
            fallback = Fallback(build: build, reason: .malformed, since: now)
        case .reply(.limits), .reply(.unavailable):
            // Answered from a snapshot under a minute old: nothing to refresh.
            if let cacheAge, cacheAge < Self.snapshotReuse { return .done }
            pending = .answeredWithoutRefreshing
        case .reply(.failed):
            pending = .answeredWithoutRefreshing
        case .noAnswer:
            pending = .noAnswer
        }
        return .ptyThisTime
    }

    /// Folds in the pty poll that ran because `record` said `.ptyThisTime`.
    /// Only an attempt that left a reason pending can earn a strike, and
    /// `record` leaves none when it gives `get_usage` up outright.
    public mutating func recordFallback(cacheMoved: Bool, build: String, now: TimeInterval) {
        defer { pending = nil }
        guard let reason = pending, cacheMoved else { return }
        strikes += 1
        if strikes >= Self.strikesToFallBack {
            fallback = Fallback(build: build, reason: reason, since: now)
            strikes = 0
        }
    }
}

/// `refresh-method.json`: the poller's `RefreshMethod`, so a build that lost
/// `get_usage` is not asked again at every launch, and so `BurnlineProbe`
/// can print which way the app refreshes. Versioned; discard, never migrate.
public struct RefreshMethodStore: Sendable {
    private let url: URL

    public init(directory: URL = ApplicationSupport.directory()) {
        url = directory.appendingPathComponent("refresh-method.json")
    }

    public func load() -> RefreshMethod {
        guard let data = try? Data(contentsOf: url),
              let method = try? JSONDecoder().decode(RefreshMethod.self, from: data),
              method.isCompatible
        else { return .initial }
        return method
    }

    public func save(_ method: RefreshMethod) throws {
        try JSONEncoder().encode(method).write(to: url, options: .atomic)
    }
}

extension ClaudeExecutable {
    /// Which Claude Code build is at `path`: its resolved location and when
    /// that file was last written. An update either installs a new versioned
    /// file behind the same symlink or rewrites the file in place, and both
    /// change this. Never runs `claude --version`: that would be one more
    /// process per poll for a question a `stat` answers.
    public static func build(at path: String) -> String {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let modified = (try? FileManager.default.attributesOfItem(atPath: resolved))?[.modificationDate] as? Date
        return "\(resolved)@\(Int(modified?.timeIntervalSince1970 ?? 0))"
    }
}
