import Darwin

/// What `UsagePoller` needs to end a child's process group promptly and
/// read its pipes without losing a signal: listed here so the rules are tested
/// (`ProcessGroupTests`), since the `Burnline` target has none.
public enum ProcessGroup {

    /// Every process in group `pgid`, an exited but unreaped leader included.
    /// Empty when the list cannot be read.
    public static func members(_ pgid: pid_t) -> [pid_t] {
        var buffer = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpids(UInt32(PROC_PGRP_ONLY), UInt32(pgid), &buffer,
                                  Int32(buffer.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        return buffer.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }

    /// True while anyone in the group could still act on the SIGTERM: the
    /// leader while it has not exited, whatever the list says, or any other
    /// member. An unreadable list (empty) never cuts a live leader's grace.
    ///
    /// 🔴 The wait between the group's SIGTERM and its SIGKILL ends as soon as
    /// this is false. A session that exits cleanly leaves only its unreaped
    /// leader, so it no longer waits a whole second for nobody; a descendant
    /// that ignores SIGTERM still gets the full second, then the SIGKILL.
    /// `aCleanlyExitedGroupHasNoSurvivors`, `aChildLeftInTheGroupIsASurvivor`.
    public static func hasSurvivors(_ members: [pid_t], leader: pid_t, leaderHasExited: Bool) -> Bool {
        !leaderHasExited || members.contains { $0 != leader }
    }

    /// Repeats a system call while it fails with `EINTR`.
    ///
    /// 🔴 A signal landing during `read(2)` makes it return -1 with `EINTR`;
    /// taken as an end of file, it ended a drain early and lost the answer
    /// behind it. `anInterruptedCallIsRetried`. (`poll(2)` in the `get_usage`
    /// drain handles its own `EINTR`, so the drain's stop check runs between.)
    public static func retryingInterrupts(_ call: () -> Int) -> Int {
        retryingInterrupts(call, error: { errno })
    }

    /// The same, with the error read through `error`, so a test can stage an
    /// interrupt. An explicit overload, never a defaulted parameter.
    static func retryingInterrupts(_ call: () -> Int, error: () -> Int32) -> Int {
        while true {
            let result = call()
            if result < 0, error() == EINTR { continue }
            return result
        }
    }
}
