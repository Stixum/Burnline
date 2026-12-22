import Foundation

/// The one rule for a date the Mac's clock has not reached yet: it was written
/// under a clock that was ahead, so it proves nothing.
///
/// Nearly every date here is this Mac's own clock, read twice (`sourceLead` is
/// for the source that has another): a fetch, a transcript
/// turn or a poll stamps it, and the app compares it with now. Put a clock that
/// was a day ahead right, and for that day each one was "newer than now": the
/// figure read "just now", the refresh waited, and a real re-grant lost to a
/// mark dated tomorrow (review 2026-12-21, BL-3).
///
/// ⚠️ Not caught: a clock put right only after Burnline was next opened past
/// the wrong date. By then the date looks like any other.
enum ClockSkew {
    /// Time sync nudges a clock by a second or so. Anything more is a clock
    /// that was wrong.
    static let tolerance: TimeInterval = 60

    /// A source with a clock of its own, such as Claude Code in a container,
    /// can run this far ahead for as long as it runs. It is believed, less its
    /// lead: refusing every reading would leave it, and a real re-grant it
    /// reports, unheard for good.
    static let sourceLead: TimeInterval = 300

    /// How many refused dates are remembered besides those still on disk, so a
    /// source further ahead than `sourceLead` cannot grow the mark file.
    static let rememberedDates = 100

    static func isAhead(_ date: TimeInterval, of now: TimeInterval) -> Bool {
        date > now + tolerance
    }

    /// 🔴 A clock that is BEHIND makes every true date look ahead, so it is
    /// checked first. A reset Anthropic reported is server time and never more
    /// than a week off: a clock earlier than a week before it is the wrong one.
    ///
    /// ⚠️ One a few days behind can still fall inside that week and is believed.
    static func isBehind(_ now: TimeInterval, reset: TimeInterval) -> Bool {
        now < reset - SnapshotBuilder.weekSeconds - tolerance
    }

    /// Whether `floor` seconds have passed since `last`. A `last` ahead of the
    /// clock counts as passed: waiting for the clock to reach it held a poll,
    /// and the check that clears a sign-in warning, back for a day.
    static func hasPassed(_ floor: TimeInterval, since last: Date, now: Date) -> Bool {
        now.timeIntervalSince(last) >= floor
            || isAhead(last.timeIntervalSince1970, of: now.timeIntervalSince1970)
    }

    struct Settled {
        var candidates: [RateLimitCapture]
        /// Index-parallel to `candidates`: whose date is not believed.
        var refused: [Bool]
        var mark: RateLimitHighWater
    }

    /// The candidates and the mark with every date ahead of the clock taken
    /// off. The figures stay: they are real readings, only undated ones.
    ///
    /// A refused date is remembered on the mark. Files keep the stamp, the clock
    /// reaches it a day later, and an old, lower figure would then return as a
    /// proven, newer one: a re-grant that never happened. A date within
    /// `sourceLead` is not refused, so not remembered: see `withoutLead`.
    static func settle(_ candidates: [RateLimitCapture], against mark: RateLimitHighWater,
                       now: TimeInterval) -> Settled {
        let resets = candidates.map(\.sevenDay.resetsAt) + [mark.sevenDay?.resetsAt].compactMap { $0 }
        if let latest = resets.max(), isBehind(now, reset: latest) {
            return Settled(candidates: candidates, refused: candidates.map { _ in false }, mark: mark)
        }

        var mark = mark
        mark.sevenDay = mark.sevenDay.map { settle($0, now: now) }
        mark.fiveHour = mark.fiveHour.map { settle($0, now: now) }

        // A week after the clock passes a date, the window it was read in has ended.
        var dates = Set(mark.refusedDates ?? []).filter { $0 > now - SnapshotBuilder.weekSeconds }
        let onDisk = Set(candidates.flatMap { [$0.capturedAt, $0.provenAt].compactMap { $0 } })
        dates.formUnion(onDisk.filter { $0 > now + sourceLead })
        // One still on disk is always kept. Of the rest, the clock reaches the
        // earliest first, and by then their files are long rewritten.
        let kept = dates.intersection(onDisk).union(dates.subtracting(onDisk).sorted().suffix(rememberedDates))
        mark.refusedDates = kept.isEmpty ? nil : kept.sorted()

        let refused = candidates.map { capture in
            dates.contains(capture.capturedAt) || capture.provenAt.map(dates.contains) == true
        }
        let believed = zip(candidates, refused).filter { !$0.1 }.map(\.0)
        let lead = believed.flatMap { [$0.capturedAt, $0.provenAt].compactMap { $0 } }.max().map { $0 - now } ?? 0
        let settled = zip(candidates, refused).map { capture, isRefused in
            isRefused ? undated(capture, against: mark.sevenDay, now: now)
                : lead > tolerance ? withoutLead(lead, capture, now: now) : capture
        }
        return Settled(candidates: settled, refused: refused, mark: mark)
    }

    /// A mark's reading was in hand by now at the latest, so an upper bound on
    /// its age starts now and grows from here. Its proof is gone.
    private static func settle(_ mark: RateLimitHighWater.Mark, now: TimeInterval) -> RateLimitHighWater.Mark {
        var mark = mark
        if let proof = mark.provenAt, isAhead(proof, of: now) { mark.provenAt = nil }
        if isAhead(mark.capturedAt, of: now) { mark.capturedAt = max(now, mark.provenAt ?? now) }
        // An epoch that starts later than now refuses every true reading, and
        // its rate is measured over nothing. Both halves move together: this
        // much was used by now, and the rate is measured from here.
        if let regrant = mark.regrant, isAhead(regrant.startedAt, of: now) {
            mark.regrant = .init(startedAt: now, startPercent: mark.usedPercent)
        }
        return mark
    }

    /// Every date past now moved back by the same lead, never each to now: two
    /// sessions of one fast source would tie, and the older could win. A date
    /// the clock has reached is left alone, so a file nobody rewrites ages.
    private static func withoutLead(_ lead: TimeInterval, _ capture: RateLimitCapture,
                                    now: TimeInterval) -> RateLimitCapture {
        func settled(_ stamp: TimeInterval) -> TimeInterval { stamp > now ? stamp - lead : stamp }
        var capture = capture
        capture.capturedAt = settled(capture.capturedAt)
        capture.provenAt = capture.provenAt.map(settled)
        return capture
    }

    /// 🔴 A candidate that says nothing the mark does not already hold takes the
    /// MARK's date, never now. The file stays on disk, so dated now it would
    /// re-confirm the figure on every rebuild and read "just now" for ever.
    private static func undated(_ capture: RateLimitCapture, against mark: RateLimitHighWater.Mark?,
                                now: TimeInterval) -> RateLimitCapture {
        var capture = capture
        capture.provenAt = nil
        capture.capturedAt = min(capture.capturedAt, now)
        if let mark, !isNews(capture.sevenDay, to: mark) { capture.capturedAt = mark.capturedAt }
        return capture
    }

    /// A later week, or a higher figure in the same one.
    static func isNews(_ reading: RateLimitCapture.Reading, to mark: RateLimitHighWater.Mark) -> Bool {
        let later = reading.resetsAt - mark.resetsAt
        if abs(later) <= RateLimitHighWater.sameWindowTolerance { return reading.usedPercent > mark.usedPercent }
        return later > 0
    }
}
