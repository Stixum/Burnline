import Testing
import Foundation

// Source-text pins for the `get_usage` refresh's app wiring, in the style of
// `ModelLimitWiringTests`. The rule is Core's (`UsageRequest`,
// `RefreshMethod`); these check that `UsagePoller` follows it. Whitespace is
// collapsed before matching.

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
/// reused group.
@Test func theGetUsageChildIsEndedAsAGroupBeforeItIsReaped() throws {
    let poller = try appSource("UsagePoller.swift")
    #expect(poller.contains("WEXITED | WNOHANG | WNOWAIT"))
    let group = try #require(poller.range(of: "kill(-pid, SIGTERM) if !hasExited()"))
    let reap = try #require(poller.range(of: "if waitpid(pid, &status, WNOHANG) != 0 { break }"))
    #expect(group.lowerBound < reap.lowerBound)
}

@Test func theStoreHandsThePollerItsCacheStamp() throws {
    let store = try appSource("UsageStore.swift")
    #expect(store.contains("await poller.poll(cacheStamp: { utilizationStore.load()?.fetchedAt })"))
}

@Test func thePopoverDrawsTheSplitByAppFromTheSnapshot() throws {
    let popover = try appSource("PopoverView.swift")
    #expect(popover.contains("if let shares = snapshot.surfaceShares { row(Snapshot.SurfaceShares.label, shares.value) .help(shares.tooltip) }"))
}
