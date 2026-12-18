import Testing
import Foundation
@testable import BurnlineCore

// `get_usage` first, the pty `/usage` poll as the fallback. The rule is in
// `RefreshMethod`'s header; these pin each clause.

private let build = "/opt/homebrew/Caskroom/claude-code/2.1.335/claude@1765000000"
private let updated = "/opt/homebrew/Caskroom/claude-code/2.1.340/claude@1766000000"
/// An old cache: a poll only runs once the anchor is stale.
private let stale: TimeInterval = 30 * 60

@Test func aFreshMethodAsksGetUsageFirst() {
    #expect(RefreshMethod.initial.method(for: build) == .getUsage)
}

@Test func anAnswerThatRefreshedTheCacheIsDone() {
    var method = RefreshMethod.initial
    let next = method.record(.reply(.limits), build: build, cacheMoved: true, cacheAge: stale, now: 0)
    #expect(next == .done)
    #expect(method.method(for: build) == .getUsage)
}

@Test func aBuildWithoutGetUsageFallsBackAtOnceAndStaysFallenBack() {
    var method = RefreshMethod.initial
    #expect(method.record(.reply(.unsupported), build: build, cacheMoved: false,
                          cacheAge: stale, now: 10) == .ptyThisTime)
    #expect(method.method(for: build) == .pty)
    #expect(method.fallback?.reason == .unsupported)
    #expect(method.fallback?.since == 10)
}

@Test func anUnreadableAnswerFallsBackAtOnce() {
    var method = RefreshMethod.initial
    #expect(method.record(.reply(.malformed), build: build, cacheMoved: false,
                          cacheAge: stale, now: 0) == .ptyThisTime)
    #expect(method.method(for: build) == .pty)
    #expect(method.fallback?.reason == .malformed)
}

@Test func anUpdatedClaudeCodeIsAskedForGetUsageAgain() {
    var method = RefreshMethod.initial
    _ = method.record(.reply(.unsupported), build: build, cacheMoved: false, cacheAge: stale, now: 0)
    #expect(method.method(for: build) == .pty)
    #expect(method.method(for: updated) == .getUsage)
}

/// The break that matters: `get_usage` answers, so nothing structural is
/// wrong, but the cache never moves while `/usage` moves it.
@Test func answeringWithoutRefreshingTwiceWhileThePtyRefreshesGivesGetUsageUp() {
    var method = RefreshMethod.initial
    for round in 1...2 {
        #expect(method.record(.reply(.limits), build: build, cacheMoved: false,
                              cacheAge: stale, now: 0) == .ptyThisTime)
        method.recordFallback(cacheMoved: true, build: build, now: TimeInterval(round))
        #expect(method.method(for: build) == (round < 2 ? .getUsage : .pty))
    }
    #expect(method.fallback?.reason == .answeredWithoutRefreshing)
}

@Test func noAnswerTwiceWhileThePtyRefreshesGivesGetUsageUp() {
    var method = RefreshMethod.initial
    for _ in 1...2 {
        #expect(method.record(.noAnswer, build: build, cacheMoved: false,
                              cacheAge: stale, now: 0) == .ptyThisTime)
        method.recordFallback(cacheMoved: true, build: build, now: 0)
    }
    #expect(method.fallback?.reason == .noAnswer)
}

/// Offline, a 429, an outage: both methods fail, which says nothing about
/// `get_usage`. Giving it up here would lose it for good after one bad hour.
@Test func bothMethodsFailingIsNotAStrike() {
    var method = RefreshMethod.initial
    for _ in 1...5 {
        #expect(method.record(.reply(.failed), build: build, cacheMoved: false,
                              cacheAge: stale, now: 0) == .ptyThisTime)
        method.recordFallback(cacheMoved: false, build: build, now: 0)
    }
    #expect(method.method(for: build) == .getUsage)
    #expect(method.strikes == 0)
}

@Test func aRefreshBetweenStrikesClearsThem() {
    var method = RefreshMethod.initial
    _ = method.record(.noAnswer, build: build, cacheMoved: false, cacheAge: stale, now: 0)
    method.recordFallback(cacheMoved: true, build: build, now: 0)
    #expect(method.strikes == 1)
    _ = method.record(.reply(.limits), build: build, cacheMoved: true, cacheAge: stale, now: 0)
    #expect(method.strikes == 0)
    _ = method.record(.noAnswer, build: build, cacheMoved: false, cacheAge: stale, now: 0)
    method.recordFallback(cacheMoved: true, build: build, now: 0)
    #expect(method.method(for: build) == .getUsage)
}

@Test func strikesAgainstOneBuildDoNotCountAgainstTheNext() {
    var method = RefreshMethod.initial
    _ = method.record(.noAnswer, build: build, cacheMoved: false, cacheAge: stale, now: 0)
    method.recordFallback(cacheMoved: true, build: build, now: 0)
    _ = method.record(.noAnswer, build: updated, cacheMoved: false, cacheAge: stale, now: 0)
    method.recordFallback(cacheMoved: true, build: updated, now: 0)
    #expect(method.method(for: updated) == .getUsage)
}

/// `get_usage` answers from a snapshot under a minute old without fetching,
/// so a Refresh click just after a refresh moves nothing and is not a break.
@Test func anAnswerFromAFreshSnapshotIsDoneWithoutThePty() {
    var method = RefreshMethod.initial
    #expect(method.record(.reply(.limits), build: build, cacheMoved: false,
                          cacheAge: 20, now: 0) == .done)
    #expect(method.record(.reply(.limits), build: build, cacheMoved: false,
                          cacheAge: RefreshMethod.snapshotReuse + 1, now: 0) == .ptyThisTime)
}

/// A failure was not answered from any snapshot, however fresh the cache.
@Test func aFailureIsNeverExcusedByAFreshCache() {
    var method = RefreshMethod.initial
    #expect(method.record(.reply(.failed), build: build, cacheMoved: false,
                          cacheAge: 5, now: 0) == .ptyThisTime)
}

/// The pty's verdict counts only for the attempt that sent the poller to it.
@Test func aPtyRefreshWithNoFailedAttemptBeforeItIsNotAStrike() {
    var method = RefreshMethod.initial
    method.recordFallback(cacheMoved: true, build: build, now: 0)
    method.recordFallback(cacheMoved: true, build: build, now: 0)
    #expect(method.strikes == 0)
    #expect(method.method(for: build) == .getUsage)
}

@Test func theMethodSurvivesARelaunch() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("refresh-method-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = RefreshMethodStore(directory: directory)
    #expect(store.load() == .initial)

    var method = RefreshMethod.initial
    _ = method.record(.reply(.unsupported), build: build, cacheMoved: false, cacheAge: stale, now: 42)
    try store.save(method)
    #expect(store.load().method(for: build) == .pty)
    #expect(store.load().fallback?.reason == .unsupported)
}

/// Versioned; discard, never migrate. Positive control:
/// `aRefreshMethodFileAtTheCurrentVersionIsRead`.
@Test func aRefreshMethodFileFromAnotherVersionIsDiscarded() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("refresh-method-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let json = #"{"version":99,"strikes":0,"fallback":{"build":"\#(build)","reason":"unsupported","since":1}}"#
    try Data(json.utf8).write(to: directory.appendingPathComponent("refresh-method.json"))
    #expect(RefreshMethodStore(directory: directory).load() == .initial)
}

/// Rule 2 holds for every answer: the store reads the cache, not the answer.
@Test func aMovedCacheIsASuccessWhateverTheAnswerSaid() {
    for attempt: RefreshMethod.Attempt in [.noAnswer, .reply(.failed), .reply(.malformed),
                                           .reply(.unsupported), .reply(.unavailable)] {
        var method = RefreshMethod.initial
        #expect(method.record(attempt, build: build, cacheMoved: true, cacheAge: stale, now: 0) == .done,
                "\(attempt)")
        #expect(method.method(for: build) == .getUsage, "\(attempt)")
    }
}

/// The positive control for the discard below: the same literal at the
/// current version is read, so the discard is the version's doing.
@Test func aRefreshMethodFileAtTheCurrentVersionIsRead() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("refresh-method-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let json = #"{"version":1,"strikes":0,"fallback":{"build":"\#(build)","reason":"unsupported","since":1}}"#
    try Data(json.utf8).write(to: directory.appendingPathComponent("refresh-method.json"))
    #expect(RefreshMethodStore(directory: directory).load().method(for: build) == .pty)
}

/// An update that rewrites the file in place keeps the path; the later
/// modification time is what makes it another build.
@Test func anInPlaceUpdateWithALaterModificationTimeIsANewBuild() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("claude-build-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("claude")
    try Data("a".utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_765_000_000)],
                                          ofItemAtPath: file.path)
    let before = ClaudeExecutable.build(at: file.path)
    try Data("b".utf8).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_766_000_000)],
                                          ofItemAtPath: file.path)
    let after = ClaudeExecutable.build(at: file.path)
    #expect(after != before)

    var method = RefreshMethod.initial
    _ = method.record(.reply(.unsupported), build: before, cacheMoved: false, cacheAge: stale, now: 0)
    #expect(method.method(for: after) == .getUsage)
}

@Test func theBuildFollowsTheSymlinkToTheFileAnUpdateReplaces() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("claude-build-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let old = directory.appendingPathComponent("2.1.335")
    let new = directory.appendingPathComponent("2.1.340")
    try Data("a".utf8).write(to: old)
    try Data("b".utf8).write(to: new)
    let link = directory.appendingPathComponent("claude")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
    let before = ClaudeExecutable.build(at: link.path)
    #expect(before.contains("2.1.335"))

    try FileManager.default.removeItem(at: link)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: new)
    #expect(ClaudeExecutable.build(at: link.path) != before)
}
