import Testing
import Foundation
import Darwin
@testable import BurnlineCore

// Ending the get_usage child's group without a wasted second, and reading its
// pipe without losing a signal (`UsagePoller`).

@Test func aCleanlyExitedGroupHasNoSurvivors() {
    #expect(!ProcessGroup.hasSurvivors([500], leader: 500, leaderHasExited: true))
    #expect(!ProcessGroup.hasSurvivors([], leader: 500, leaderHasExited: true))
}

@Test func aChildLeftInTheGroupIsASurvivor() {
    #expect(ProcessGroup.hasSurvivors([500, 501], leader: 500, leaderHasExited: true))
}

/// The control: a leader still running is the one the SIGTERM is for.
@Test func aLeaderThatHasNotExitedIsASurvivor() {
    #expect(ProcessGroup.hasSurvivors([500], leader: 500, leaderHasExited: false))
}

/// An unreadable list comes back empty; a live leader still gets its grace.
@Test func aLiveLeaderIsASurvivorEvenWhenTheListCannotBeRead() {
    #expect(ProcessGroup.hasSurvivors([], leader: 500, leaderHasExited: false))
}

/// The list the rule reads: an exited, unreaped leader is still listed, and
/// so is a child it left behind, until the group kill.
@Test func aProcessGroupIsListedWithItsExitedLeaderAndItsChild() throws {
    var attributes: posix_spawnattr_t?
    posix_spawnattr_init(&attributes)
    defer { posix_spawnattr_destroy(&attributes) }
    posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID))
    var pid: pid_t = 0
    let arguments = ["/bin/sh", "-c", "sleep 5 & exit 0"]
    var argv = arguments.map { strdup($0) } + [nil]
    defer { argv.forEach { free($0) } }
    try #require(posix_spawn(&pid, "/bin/sh", nil, &attributes, &argv, environ) == 0)
    defer {
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
    }

    // The leader exits at once; the sleep stays in its group.
    var info = siginfo_t()
    try #require(waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == 0)
    var members: [pid_t] = []
    for _ in 0..<40 {
        members = ProcessGroup.members(pid)
        if members.count >= 2 { break }
        usleep(25_000)
    }
    #expect(members.contains(pid))
    #expect(members.count == 2)
    #expect(ProcessGroup.hasSurvivors(members, leader: pid, leaderHasExited: true))

    kill(-pid, SIGKILL)
    for _ in 0..<40 {
        members = ProcessGroup.members(pid)
        if members == [pid] { break }
        usleep(25_000)
    }
    #expect(members == [pid])
    #expect(!ProcessGroup.hasSurvivors(members, leader: pid, leaderHasExited: true))
}

@Test func anInterruptedCallIsRetried() {
    var results = [-1, -1, 7]
    var calls = 0
    let result = ProcessGroup.retryingInterrupts({ calls += 1; return results.removeFirst() },
                                                 error: { EINTR })
    #expect(result == 7)
    #expect(calls == 3)
}

/// The control: any other failure is returned at once, not retried.
@Test func aFailureOtherThanAnInterruptIsReturnedAtOnce() {
    var calls = 0
    let result = ProcessGroup.retryingInterrupts({ calls += 1; return -1 }, error: { EBADF })
    #expect(result == -1)
    #expect(calls == 1)
}

/// Zero is an end of file, not a failure: returned after one call, even with
/// a stale `EINTR` left in `errno`.
@Test func anEndOfFileIsReturnedAtOnce() {
    var calls = 0
    let result = ProcessGroup.retryingInterrupts({ calls += 1; return 0 }, error: { EINTR })
    #expect(result == 0)
    #expect(calls == 1)
}
