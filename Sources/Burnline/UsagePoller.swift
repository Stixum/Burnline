import Foundation
import BurnlineCore

/// Refreshes the usage anchor with a short-lived Claude Code process: first
/// its `get_usage` control request over pipes, else `/usage` in a pty.
///
/// **Two ways, one verdict.** Both make Claude Code rewrite
/// `cachedUsageUtilization` in `~/.claude.json`, and the store judges either by
/// whether `fetchedAtMs` moved. `get_usage` (see `UsageRequest`) takes ~3 s,
/// makes no model request and leaves no trace; it is experimental, so
/// `RefreshMethod` (Core, tested) falls back to the pty when it is gone,
/// unreadable, or stops refreshing. With the fallback the worst case is the
/// pty poll alone, which is how every release before this one refreshed.
///
/// **Why this is necessary at all.** A session's `rate_limits` refreshes only
/// when *that session* calls the API, and only sessions rendering a status line
/// publish. So an idle terminal republishes a two-hour-old reading every 30s
/// while a desktop session burns quota and never publishes. Measured
/// 2026-08-12: the menu bar sat on a stale 75% for 2h18m against a true 76%,
/// and nothing on the machine would have moved it.
///
/// **What the pty poll costs.** `/usage` refreshes `~/.claude.json`'s
/// `cachedUsageUtilization` — confirmed twice by watching `fetchedAtMs` move to
/// the second the command was sent — and produces **no assistant turn**: pty
/// sessions running only `/usage` left no transcript and no usage records.
/// ⚠️ It is not free, though: on 2026-12-18 its debug log showed one Haiku
/// `/v1/messages` request tagged `quota_check` per run, and it adds a
/// `projects` entry for its working directory to `~/.claude.json`.
///
/// ⚠️ **A pipe will not do for `/usage`.** Claude Code renders a status line
/// only when it believes it has a terminal, and it is the act of being a real
/// session that makes `/usage` available at all. Hence `openpty`. `get_usage`
/// is the opposite: a print-mode session with no terminal.
@MainActor
final class UsagePoller {
    /// The whole poll, both methods.
    private var busy = false

    /// Which way to refresh, kept across launches so a Claude Code build that
    /// lost `get_usage` is not asked again every time. See `RefreshMethod`.
    private let methodStore = RefreshMethodStore()
    private lazy var method = methodStore.load()

    /// 🔴 The gate. Asked BEFORE a pty is opened — see `poll()`.
    private let authProbe = ClaudeAuthProbe()

    /// What a poll did, for a caller that needs to tell "refreshed nothing"
    /// apart from "deliberately refused to run".
    enum Outcome: Equatable {
        /// Ran to completion. Says nothing about whether the cache moved.
        case completed
        /// 🔴 Refused: Claude Code has no usable credential, so spawning a
        /// session would have opened its login picker. Carries the finding so
        /// the caller can fold it into the standing `AuthBlock` rather than
        /// probing a second time.
        case skippedSignedOut(AuthBlock.Kind)
        /// A poll was already in flight.
        case skippedBusy
        /// Could not run: no `claude`, no pty, or the spawn failed.
        case failed
    }

    /// Diagnostics for a path that is deliberately silent in normal operation:
    /// it runs behind the user's back and must never print. Without this the
    /// only symptom of a broken poll is a figure that quietly never refreshes,
    /// which is indistinguishable from the bug it exists to fix.
    ///
    /// `BURNLINE_POLL_LOG=/tmp/poll.log swift run Burnline`
    private static func log(_ message: String) {
        guard let path = ProcessInfo.processInfo.environment["BURNLINE_POLL_LOG"] else { return }
        let line = "\(Date()) \(message)\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? Data(line.utf8).write(to: URL(fileURLWithPath: path))
        }
    }

    /// Delegates to `ClaudeExecutable`, which lives in BurnlineCore so the
    /// not-found branch is covered by tests — the branch that will rot, and
    /// whose failure is otherwise invisible.
    private static func resolveClaude() -> String? { ClaudeExecutable.resolve() }

    /// How long to wait for the TUI to come up before sending the command, and
    /// how long to let it settle afterwards. Generous on purpose — a poll that
    /// fires too early does nothing, and the whole operation is invisible.
    /// Measured, not guessed: at 6s the command lands before Claude Code has
    /// finished booting (MCP servers, plugins, settings) and is simply lost —
    /// the poll ran, cleaned up, and refreshed nothing. The working manual
    /// harness waited ~25s. 18s clears it with margin; the whole operation is
    /// invisible and runs at most once every 15 minutes, so there is nothing to
    /// gain by being tight.
    private static let startupDelay: TimeInterval = 18
    /// `/usage` updates the cache within a second of registering, so this only
    /// has to cover the round trip.
    private static let settleDelay: TimeInterval = 8

    /// Asks Claude Code about its credentials without polling.
    ///
    /// The store's own triggers — launch, the anchor going stale, the popover
    /// opening while blocked — need the answer without the ~27s session. Shares
    /// this poller's probe instance so the two cannot overlap.
    func probeAuthorization() async -> AuthProbeResult {
        guard let executable = Self.resolveClaude() else { return .noAnswer }
        return await authProbe.probe(executable: executable)
    }

    /// Refreshes the cache, or returns having done nothing. Never throws: this
    /// runs on a timer behind the user's back and a failure must cost nothing
    /// more than a stale figure, which is the state it was already in.
    ///
    /// `cacheStamp` reads `fetchedAtMs`, for `RefreshMethod`'s verdict on each
    /// method. The store still judges the poll as a whole the same way.
    @discardableResult
    func poll(cacheStamp: () -> TimeInterval?) async -> Outcome {
        Self.log("poll requested")
        guard !busy else { Self.log("skipped: already running"); return .skippedBusy }
        busy = true
        defer { busy = false }

        guard let executable = Self.resolveClaude() else {
            Self.log("FAILED: claude not found on PATH or in any known location")
            return .failed
        }

        // The gate, before `openpty`. A signed-out poll is a ~27s session that
        // cannot refresh anything, so refusing to spawn it is worth doing on
        // its own. (The design's alarming justification — that a signed-out
        // CLI boots to a login picker and the `/usage\r` below opens a browser
        // — was measured false on 2026-09-10: it boots to a prompt with a
        // `Not logged in` badge. A fresh install or a managed `forceLoginMethod`
        // may still differ; nobody has seen it.)
        //
        // Every `AuthBlock.Kind` gates, `.signInExpired` included — by the time
        // that block exists the CLI has written its dead-credential marker.
        // Recovery is the probe's job (`AuthProbeDecision`, 60s floor while
        // blocked), not the poll's. `ClaudeAuthStatus.blocksPolling` owns the
        // rule and is tested (`everyKindOfBlockGatesPolling`).
        let probed = await authProbe.probe(executable: executable)
        let finding: AuthBlock.Kind? = if case let .blocked(kind) = probed { kind } else { nil }
        if let finding, ClaudeAuthStatus.blocksPolling(finding) {
            Self.log("REFUSED: \(finding) — not spawning a session")
            return .skippedSignedOut(finding)
        }

        let build = ClaudeExecutable.build(at: executable)
        guard method.method(for: build) == .getUsage else {
            Self.log("using /usage: \(method.fallback?.reason.description ?? "fallback")")
            return await pollWithPty(executable: executable)
        }

        let before = cacheStamp()
        let startedAt = Date().timeIntervalSince1970
        let attempt = await requestUsage(executable: executable)
        let after = cacheStamp()
        let next = method.record(attempt, build: build,
                                 cacheMoved: after != nil && after != before,
                                 cacheAge: before.map { startedAt - $0 },
                                 now: Date().timeIntervalSince1970)
        Self.log("get_usage: \(attempt), cache moved: \(after != nil && after != before), next: \(next)")
        saveMethod()
        guard next == .ptyThisTime else { return .completed }

        let ptyBefore = cacheStamp()
        let outcome = await pollWithPty(executable: executable)
        let ptyAfter = cacheStamp()
        method.recordFallback(cacheMoved: ptyAfter != nil && ptyAfter != ptyBefore, build: build,
                              now: Date().timeIntervalSince1970)
        if method.method(for: build) == .pty, let fallback = method.fallback {
            Self.log("get_usage given up for this build: \(fallback.reason.description)")
        }
        saveMethod()
        return outcome
    }

    private func saveMethod() {
        do { try methodStore.save(method) } catch { Self.log("could not save refresh method: \(error)") }
    }

    /// Claude Code's `get_usage` control request, over pipes. See
    /// `UsageRequest` for the protocol and the measurements.
    ///
    /// Spawned the way the pty poll is (disclaimed, its own session, an empty
    /// app-owned working directory, a scratch data directory), so the TCC and
    /// cleanup reasoning there holds here too.
    private func requestUsage(executable: String) async -> RefreshMethod.Attempt {
        var input: [Int32] = [0, 0]
        var output: [Int32] = [0, 0]
        guard pipe(&input) == 0 else { return .noAnswer }
        guard pipe(&output) == 0 else { close(input[0]); close(input[1]); return .noAnswer }
        let devNull = open("/dev/null", O_WRONLY)
        // Our ends must not leak into any other child this app starts.
        _ = fcntl(input[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(output[0], F_SETFD, FD_CLOEXEC)
        // 🔴 A write to a pipe whose reader died raises SIGPIPE, and SIGPIPE's
        // default action ends the process: Burnline, not Claude Code.
        _ = fcntl(input[1], F_SETNOSIGPIPE, 1)

        var environment = ProcessInfo.processInfo.environment
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("burnline-poll-\(UUID().uuidString)")
        environment[ApplicationSupport.overrideKey] = scratch.path
        let pid = DisclaimedSpawn.spawn(executable: executable,
                                        arguments: UsageRequest.arguments,
                                        environment: environment,
                                        workingDirectory: ApplicationSupport.pollWorkingDirectory().path,
                                        standardIO: (input[0], output[1], devNull >= 0 ? devNull : output[1]))
        close(input[0])
        close(output[1])
        if devNull >= 0 { close(devNull) }
        guard pid > 0 else {
            Self.log("FAILED to spawn \(executable) for get_usage")
            close(input[1])
            close(output[0])
            return .noAnswer
        }
        Self.log("launched pid \(pid) for get_usage (disclaimed: \(DisclaimedSpawn.isAvailable))")
        defer { try? FileManager.default.removeItem(at: scratch) }

        // ⚠️ Read to EOF, not to the answer. Closing our end as soon as the
        // answer arrives would kill Claude Code with SIGPIPE on its next write,
        // possibly mid-write to `~/.claude.json`. The answer is handed over
        // through `found`; Core's `UsageRequest.Scanner` frames the lines.
        //
        // 🔴 **And the drain can be stopped.** A pipe has no hangup: a
        // descendant that outlives the group kill (one that left the group)
        // holds the write end open, and a blocking `read` would wait for its
        // whole life. So the drain waits in `poll(2)` and checks `found` for a
        // stop between waits; `endChild` has reaped by the time it is told.
        let found = ReplyBox()
        let fd = output[0]
        Task.detached {
            var scanner = UsageRequest.Scanner()
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            defer { close(fd); found.finish() }
            while !found.isStopped {
                // An interrupted `poll` goes round the loop, past the stop
                // check; an interrupted `read` is retried. A signal is not an
                // end of file.
                let n = Darwin.poll(&ready, 1, 100)
                if n == 0 || (n < 0 && errno == EINTR) { continue }
                guard n > 0 else { return }
                let count = ProcessGroup.retryingInterrupts { read(fd, &buffer, buffer.count) }
                guard count > 0 else { return }
                if let reply = scanner.feed(Data(buffer[0..<count])) { found.set(reply) }
            }
        }

        let request = UsageRequest.requestLine
        let written = request.withUnsafeBytes { write(input[1], $0.baseAddress, request.count) }
        if written != request.count { Self.log("get_usage: short write (\(written))") }

        // Leaves early on cancellation: the cleanup below still runs.
        let deadline = Date().addingTimeInterval(UsageRequest.deadline)
        while found.reply == nil, !found.isFinished, Date() < deadline {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { break }
        }
        let reply = found.reply

        // Closing stdin ends a stream-json session cleanly (exit 0, measured).
        close(input[1])
        await endChild(pid, graceSeconds: 5)
        found.stop()
        return reply.map { .reply($0) } ?? .noAnswer
    }

    /// Waits for `pid` to exit on its own, then ends its whole process group
    /// and reaps it.
    ///
    /// 🔴 The group is killed while the leader is still unreaped. A zombie
    /// keeps its pid, and with it the group id, from being reused, so the
    /// group kill cannot reach an unrelated process; once reaped, `-pid` could
    /// name someone else's group. `WNOWAIT` sees the exit without reaping.
    ///
    /// 🔴 SIGKILL goes to the group every time, a clean exit included. A
    /// descendant (a hook, a helper) can ignore SIGTERM, and a leader that
    /// exited cleanly says nothing about its descendants.
    ///
    /// The second between them is a ceiling, not a wait: it ends once nobody
    /// is left to act on the SIGTERM (`ProcessGroup.hasSurvivors`), so a clean
    /// exit no longer adds a second to every poll.
    private func endChild(_ pid: pid_t, graceSeconds: Double) async {
        func hasExited() -> Bool {
            var info = siginfo_t()
            return waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT) == 0 && info.si_pid == pid
        }
        // Leaves early on cancellation; the kill and the reap still follow.
        let grace = Date().addingTimeInterval(graceSeconds)
        while !hasExited(), Date() < grace {
            guard (try? await Task.sleep(for: .milliseconds(50))) != nil else { break }
        }
        kill(-pid, SIGTERM)
        let termGrace = Date().addingTimeInterval(1)
        while Date() < termGrace {
            // The leader first: read the other way round, a leader exiting
            // between the two reads would be judged on a list taken before.
            let leaderHasExited = hasExited()
            guard ProcessGroup.hasSurvivors(ProcessGroup.members(pid), leader: pid,
                                            leaderHasExited: leaderHasExited) else { break }
            await Self.pause(.milliseconds(50))
        }
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        for _ in 0..<40 {
            if waitpid(pid, &status, WNOHANG) != 0 { break }
            await Self.pause(.milliseconds(50))
        }
    }

    /// A sleep that cancellation cannot cut short, for cleanup that must run
    /// in full: a cancelled `Task.sleep` returns at once, and the reap loop
    /// would spin through its tries before the SIGKILL landed.
    private static func pause(_ duration: Duration) async {
        await Task.detached { try? await Task.sleep(for: duration) }.value
    }

    /// Today's `/usage` poll: a TUI session in a pty, the fallback.
    private func pollWithPty(executable: String) async -> Outcome {
        var primary: Int32 = 0
        var replica: Int32 = 0
        // ⚠️ The window size is not optional in practice. With a 0x0 terminal
        // the TUI never lays out, so the command written to the pty is simply
        // dropped — the poll runs, exits cleanly, and refreshes nothing, which
        // looks identical to the staleness bug it exists to fix.
        var size = winsize(ws_row: 40, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
        guard openpty(&primary, &replica, nil, nil, &size) == 0 else {
            Self.log("FAILED: openpty")
            return .failed
        }


        // ⚠️ Its own statusline captures go to a throwaway directory, never the
        // real one. A session start publishes a capture seeded from the cache
        // with NO transcript, so it gets dated by wall clock and looks fresh
        // whether or not it is — which would launder a stale reading as a new
        // one, the exact bug class this app spent 2026-08-12 removing. The poll
        // exists only to refresh ~/.claude.json, which carries its own honest
        // timestamp.
        var environment = ProcessInfo.processInfo.environment
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("burnline-poll-\(UUID().uuidString)")
        environment[ApplicationSupport.overrideKey] = scratch.path
        environment["TERM"] = "xterm-256color"
        // An empty app-owned directory. Not $HOME: Claude Code enumerates its
        // working directory at startup, and there is no reason to point it at
        // one full of protected folders. See pollWorkingDirectory.
        let cwd = ApplicationSupport.pollWorkingDirectory().path

        // ⚠️ Spawned DISCLAIMED, so macOS holds the child responsible for its
        // own file access instead of billing it to Burnline. Without this,
        // Claude Code validating its recorded project paths produced five
        // permission prompts naming Burnline on a clean machine — Documents,
        // Desktop, Downloads, OneDrive, Google Drive, Music. See
        // DisclaimedSpawn for the full reasoning.
        //
        // Haiku so that if a future Claude Code version ever does make a model
        // call at startup, it is the cheapest one.
        let pid = DisclaimedSpawn.spawn(executable: executable,
                                        arguments: ["--model", "haiku"],
                                        environment: environment,
                                        workingDirectory: cwd,
                                        replica: replica)
        guard pid > 0 else {
            Self.log("FAILED to spawn \(executable)")
            close(primary)
            close(replica)
            return .failed
        }
        Self.log("launched pid \(pid): \(executable) --model haiku"
                 + " (disclaimed: \(DisclaimedSpawn.isAvailable))")
        defer { try? FileManager.default.removeItem(at: scratch) }

        // The parent keeps only the primary side; holding the replica open would
        // stop the child ever seeing EOF.
        close(replica)
        // The drain reads from its own duplicate. Closing `primary` here while a
        // detached task still reads that number would let the number be reused
        // — this app opens files every 10s — and the drain would then read an
        // unrelated descriptor and advance its offset.
        let drainFD = dup(primary)
        defer { close(primary) }

        // ⚠️ **The pty MUST be drained, and not only for diagnostics.** A TUI
        // redraws constantly; the pty buffer is a few KB. Once it fills, the
        // child blocks on write and stops processing input — so the command
        // never registers and the poll refreshes nothing, silently. The manual
        // harness that proved this approach read continuously; this is the part
        // that was missing when the Swift version "ran" but did nothing.
        // `primary` is a mutable local; Swift 6 refuses to send that into a
        // detached task. Copy it first.
        let fd = drainFD
        let drain = Task.detached { () -> String in
            var output = Data()
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let n = ProcessGroup.retryingInterrupts { read(fd, &buffer, buffer.count) }
                guard n > 0 else { break }
                if output.count < 200_000 { output.append(contentsOf: buffer[0..<n]) }
            }
            close(fd)
            return String(decoding: output, as: UTF8.self)
        }

        try? await Task.sleep(for: .seconds(Self.startupDelay))
        _ = "/usage\r".withCString { write(primary, $0, strlen($0)) }
        Self.log("sent /usage")
        try? await Task.sleep(for: .seconds(Self.settleDelay))
        Self.log("child still running: \(kill(pid, 0) == 0)")

        // Terminate the whole process GROUP, not just the leader. SETSID made
        // the child a group leader (pgid == pid), and claude spawns descendants
        // — MCP servers, helpers — that a bare kill(pid) leaves running.
        // Sessions accumulated to eight unnoticed during the 2026-08-11
        // investigation; these must never join them. Killing the group also
        // guarantees the drain sees EOF.
        kill(-pid, SIGTERM)
        try? await Task.sleep(for: .seconds(1))
        if kill(pid, 0) == 0 { kill(-pid, SIGKILL) }

        // ⚠️ Reap, and do NOT assume one WNOHANG suffices. Measured: a WNOHANG
        // issued immediately after SIGKILL returns 0 — the child is not a
        // zombie *yet* — and nothing else in this app ever reaps, so it would
        // stay one for the life of the process. One per SIGKILL-path poll, up
        // to six an hour under pressure.
        //
        // Polled rather than blocking, because this runs on the MainActor and
        // SIGKILL delivery is fast but not instantaneous.
        var status: Int32 = 0
        for _ in 0..<40 {
            if waitpid(pid, &status, WNOHANG) != 0 { break }
            try? await Task.sleep(for: .milliseconds(50))
        }

        if ProcessInfo.processInfo.environment["BURNLINE_POLL_LOG"] != nil {
            // ⚠️ Bounded. `drain.cancel()` does not interrupt a blocking `read`,
            // so awaiting the value unconditionally could park here forever —
            // and the defer in `poll` that clears `busy` would never run, killing
            // automatic refresh until relaunch. A diagnostic must not be able
            // to disable the feature it diagnoses.
            drain.cancel()
            let text = await withTaskGroup(of: String?.self) { group in
                group.addTask { await drain.value }
                group.addTask {
                    try? await Task.sleep(for: .seconds(3))
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                return first ?? ""
            }
            let plain = text
                .replacingOccurrences(of: "\u{1B}\\[[0-9;?]*[a-zA-Z]", with: "",
                                      options: .regularExpression)
                .split(separator: "\n").map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            Self.log("tui tail: " + plain.suffix(6).joined(separator: " | ").suffix(600))
        }
        return .completed
    }
}

/// The `get_usage` answer, handed from the drain to the poller, and the
/// poller's word to the drain that it can stop.
private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _reply: UsageRequest.Reply?
    private var _finished = false
    private var _stopped = false

    var reply: UsageRequest.Reply? { lock.withLock { _reply } }
    /// The drain has ended: EOF, or told to stop.
    var isFinished: Bool { lock.withLock { _finished } }
    var isStopped: Bool { lock.withLock { _stopped } }
    func set(_ reply: UsageRequest.Reply) { lock.withLock { if _reply == nil { _reply = reply } } }
    func finish() { lock.withLock { _finished = true } }
    func stop() { lock.withLock { _stopped = true } }
}
