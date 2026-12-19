import Testing
import Foundation

// Source-text pins for the `get_usage` refresh's app wiring, in the style of
// `ModelLimitWiringTests`. The rule is Core's (`UsageRequest`,
// `RefreshMethod`); these check that `UsagePoller` follows it. Whitespace is
// collapsed before matching.
//
// ⚠️ Tripwires, not proof. They pin spelling and order, so an edit that
// moves a line trips them, but a change of behaviour that keeps the text
// passes (seven did in the 2026-12-18 review). Process safety rests on the
// live check and on reading `UsagePoller`, not on these.

private func appSource(_ name: String) throws -> String {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()   // BurnlineCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // package root
    let text = try String(contentsOf: root.appendingPathComponent("Sources/Burnline/\(name)"),
                          encoding: .utf8)
    return text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

/// `get_usage` goes first unless this build lost it, and only a `.ptyThisTime`
/// verdict reaches the pty; the pty's own verdict is folded back in.
@Test func thePollerAsksGetUsageFirstAndFallsBackOnlyWhenTold() throws {
    let poller = try appSource("UsagePoller.swift")
    let choose = try #require(poller.range(of: "guard method.method(for: build) == .getUsage else {"))
    let ask = try #require(poller.range(of: "let attempt = await requestUsage(executable: executable)"))
    let fallBack = try #require(poller.range(of: "guard next == .ptyThisTime else { return .completed }"))
    let verdict = try #require(poller.range(of: "method.recordFallback(cacheMoved:"))
    #expect(choose.lowerBound < ask.lowerBound)
    #expect(ask.lowerBound < fallBack.lowerBound)
    #expect(fallBack.lowerBound < verdict.lowerBound)
}

/// 🔴 The auth gate runs before either method spawns anything.
@Test func theAuthGateRunsBeforeGetUsage() throws {
    let poller = try appSource("UsagePoller.swift")
    let gate = try #require(poller.range(of: "return .skippedSignedOut(finding)"))
    let ask = try #require(poller.range(of: "let attempt = await requestUsage(executable: executable)"))
    #expect(gate.lowerBound < ask.lowerBound)
}

/// Spawned like the pty poll: Core's arguments, disclaimed, the empty
/// app-owned working directory, a scratch data directory.
@Test func getUsageIsSpawnedDisclaimedInTheEmptyWorkingDirectory() throws {
    let poller = try appSource("UsagePoller.swift")
    #expect(poller.contains("arguments: UsageRequest.arguments,"))
    #expect(poller.contains("workingDirectory: ApplicationSupport.pollWorkingDirectory().path,"))
    #expect(poller.contains("environment[ApplicationSupport.overrideKey] = scratch.path"))
    #expect(poller.contains("standardIO: (input[0], output[1],"))
}

/// A write to a dead child's stdin must not raise SIGPIPE in Burnline.
@Test func writingTheRequestCannotKillBurnline() throws {
    let poller = try appSource("UsagePoller.swift")
    #expect(poller.contains("_ = fcntl(input[1], F_SETNOSIGPIPE, 1)"))
}

/// The group is killed while the leader is unreaped, so `-pid` cannot name a
/// reused group, and SIGKILL goes to it every time, clean exit or not. The
/// second between SIGTERM and SIGKILL ends once nobody is left to act on it.
@Test func theGetUsageChildIsEndedAsAGroupBeforeItIsReaped() throws {
    let poller = try appSource("UsagePoller.swift")
    #expect(poller.contains("WEXITED | WNOHANG | WNOWAIT"))
    let term: String = "kill(-pid, SIGTERM) let termGrace = Date().addingTimeInterval(1) while Date() < termGrace {"
    let wait: String = [
        "let leaderHasExited = hasExited()",
        "guard ProcessGroup.hasSurvivors(ProcessGroup.members(pid), leader: pid,",
        "leaderHasExited: leaderHasExited) else { break }",
        "await Self.pause(.milliseconds(50)) } kill(-pid, SIGKILL) var status: Int32 = 0",
    ].joined(separator: " ")
    let started = try #require(poller.range(of: term))
    let group = try #require(poller.range(of: wait))
    let reap = try #require(poller.range(of: "if waitpid(pid, &status, WNOHANG) != 0 { break }"))
    #expect(started.lowerBound < group.lowerBound)
    #expect(group.lowerBound < reap.lowerBound)
}

/// A pipe has no hangup, so the drain waits in `poll(2)` and is told to stop
/// once the child is reaped, and Core frames the lines.
@Test func theGetUsageDrainCanBeStoppedAndUsesCoresScanner() throws {
    let poller = try appSource("UsagePoller.swift")
    #expect(poller.contains("while !found.isStopped {"))
    #expect(poller.contains("let n = Darwin.poll(&ready, 1, 100) if n == 0 || (n < 0 && errno == EINTR) { continue }"))
    #expect(poller.contains("let count = ProcessGroup.retryingInterrupts { read(fd, &buffer, buffer.count) }"))
    #expect(poller.contains("if let reply = scanner.feed(Data(buffer[0..<count])) { found.set(reply) }"))
    let reaped = try #require(poller.range(of: "await endChild(pid, graceSeconds: 5) found.stop()"))
    _ = reaped
}

@Test func theStoreHandsThePollerItsCacheStamp() throws {
    let store = try appSource("UsageStore.swift")
    #expect(store.contains("await poller.poll(cacheStamp: { utilizationStore.load()?.fetchedAt })"))
}

@Test func thePopoverDrawsTheSplitByAppFromTheSnapshot() throws {
    let popover = try appSource("PopoverView.swift")
    #expect(popover.contains("if let shares = snapshot.surfaceShares { row(Snapshot.SurfaceShares.label, shares.value) .help(shares.tooltip)"))
    // One element for VoiceOver, with every name whole.
    let spoken: String = [
        ".help(shares.tooltip) // One element, read with every name whole.",
        ".accessibilityElement(children: .ignore) .accessibilityLabel(Snapshot.SurfaceShares.label)",
        ".accessibilityValue(shares.spokenValue) }",
    ].joined(separator: " ")
    #expect(popover.contains(spoken))
}

/// The pty drain retries `EINTR` too: a signal is not the end of the output.
@Test func thePtyDrainRetriesAnInterruptedRead() throws {
    let poller = try appSource("UsagePoller.swift")
    #expect(poller.contains("let n = ProcessGroup.retryingInterrupts { read(fd, &buffer, buffer.count) } guard n > 0 else { break }"))
}
