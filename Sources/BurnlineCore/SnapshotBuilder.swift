import Foundation

/// Pure: cache + settings + an optional live capture + now → one `Snapshot`.
public enum SnapshotBuilder {

    /// Below this the derived units-per-percent is dominated by noise, so the
    /// exact figure is reported without extrapolating past it.
    ///
    /// Measured against the **allowance epoch's own progress**
    /// (`observed - regrant.startPercent`), not the raw percentage — the two
    /// differ only after a mid-window re-grant, and that is exactly when the
    /// raw figure can clear this bar on progress that belongs to the previous
    /// allowance. Equal to `observed` while no epoch is open, so an ordinary
    /// window sees the rule it always had.
    private static let minimumExtrapolationPercent: Double = 1

    public static func build(cache: ScanCache,
                             settings: BurnlineSettings,
                             rateLimit: RateLimitCapture? = nil,
                             now: Date,
                             isScanning: Bool,
                             rejected: RateLimitHighWater.RejectedReading? = nil,
                             scopedLimits: [UsageUtilization.ScopedLimit] = [],
                             regrant: RateLimitHighWater.Regrant? = nil,
                             authBlock: AuthBlock? = nil,
                             extraUsage: UsageUtilization.ExtraUsage? = nil,
                             planCredit: PlanCredit? = nil,
                             reportedWindowStart: UsageUtilization.ReportedWindowStart? = nil,
                             trustedProvenAt: TimeInterval? = nil,
                             fiveHourReadAt: TimeInterval? = nil,
                             surfaceBreakdown: UsageUtilization.SurfaceBreakdown? = nil) -> Snapshot {

        // A capture pins the window exactly: its resets_at IS the boundary, so
        // no user-configured schedule is involved.
        let window: Window
        let scheduleIsAutomatic: Bool
        let windowStartCheck: Snapshot.WindowStartCheck
        if let capture = rateLimit {
            (window, windowStartCheck) = checked(windowFromReset(capture.sevenDay.resetsDate, now: now),
                                                 against: reportedWindowStart)
            scheduleIsAutomatic = true
        } else {
            window = WindowMath.window(for: settings.resetSchedule, now: now)
            windowStartCheck = .notReported
            scheduleIsAutomatic = false
        }

        let units = cache.units(from: window.start, to: window.end, weights: settings.weights)

        let estimated: Double?
        // Anthropic's own figure, without the extrapolation `estimated` carries.
        // It rides the *same* guard deliberately: `windowFromReset` rolls a
        // window forward from a capture whose reset has already passed, so
        // `rateLimit` is non-nil precisely when the capture is dead. A second,
        // looser condition would hand a dead window's percentage to the archive
        // keyed to the current window — permanently wrong, and silently.
        let capturedPercent: Double?
        let source: UsageSource
        // 🔴 Scoped to the live branch on purpose, the same as `capturedPercent`
        // — so "a re-grant implies a live capture" is a fact about the code
        // rather than a rule a test has to remember.
        //
        // An epoch re-bases a figure that was measured from it. Under `.live`
        // that is exactly what `estimated` is. Under `.calibrated` it is not:
        // that estimate comes from `unitsInWindow` and the user's anchors,
        // counted from `window.start`, and offering an epoch alongside it hands
        // every later reader — the projection, the notification identity, the
        // popover row — an epoch that nothing in the figure it decorates was
        // measured from. Under `.paceOnly` there is no usage figure at all.
        let epoch: Snapshot.Regrant?

        // The capture's percentage is only meaningful inside the window it was
        // taken in. Once that window resets, the number is about a period that
        // no longer exists.
        // The reset instant is checked directly as well as the age: a replay
        // stamped with the wall clock sits inside the rolled window by
        // construction, but its reading describes the window that ended at
        // `resets_at`. If that instant has passed, the number is dead whatever
        // the timestamp says — the load paths correct the date, but this is
        // the one place every candidate passes through.
        if let capture = rateLimit,
           capture.sevenDay.resetsDate > now,
           capture.capturedDate >= window.start,
           capture.capturedDate < window.end {
            epoch = openEpoch(regrant, in: window)
            estimated = extrapolate(capture: capture, cache: cache, window: window,
                                    epoch: epoch, weights: settings.weights)
            capturedPercent = capture.sevenDay.usedPercent
            // The age counts from the last PROOF of this figure when there
            // is one (`Resolution.trustedProvenAt`), never later than the
            // capture. Only the label's date moves: the window check above and
            // the extrapolation below keep `capturedAt`.
            source = .live(capturedAt: Date(timeIntervalSince1970:
                min(capture.capturedAt, trustedProvenAt ?? capture.capturedAt)))
        } else if let calibrated = Calibration.estimatedPercent(
            tokensInWindow: cache.tokens(from: window.start, to: window.end),
            anchors: settings.calibrationAnchors,
            weights: settings.weights, now: now) {
            estimated = calibrated
            capturedPercent = nil
            epoch = nil
            source = .calibrated
        } else {
            estimated = nil
            capturedPercent = nil
            epoch = nil
            source = .paceOnly
        }

        // The 5-hour reading stands on its own reset instant, so it survives or
        // dies independently of the weekly window. Its age is its own too
        // (`Resolution.fiveHourReadAt`). A capture that was never reconciled
        // has one date for both of its readings.
        let fiveHourReadAt = (fiveHourReadAt ?? rateLimit?.capturedAt)
            .map(Date.init(timeIntervalSince1970:))
        let fiveHour = rateLimit?.fiveHour.flatMap { reading -> FiveHourStatus? in
            let remaining = reading.resetsDate.timeIntervalSince(now)
            guard remaining > 0 else { return nil }
            return FiveHourStatus(usedPercent: reading.usedPercent,
                                  resetsAt: reading.resetsDate,
                                  timeRemaining: remaining, readAt: fiveHourReadAt)
        }

        return Snapshot(
            window: window,
            targetPercent: window.targetPercent,
            estimatedPercent: estimated,
            capturedPercent: capturedPercent,
            // 🔴 The epoch's fraction, never the window's — and note this sits
            // one line below `targetPercent`, which stays the window's. Two
            // denominators on one screen, deliberately: see `Projection`.
            projectedPercent: Projection.projectedPercent(
                estimatedPercent: estimated,
                elapsedFraction: epochElapsedFraction(epoch, in: window),
                epochStartPercent: epoch?.startPercent ?? 0),
            unitsInWindow: units,
            calibrationAge: Calibration.age(of: settings.calibrationAnchors, now: now),
            source: source,
            isScheduleAutomatic: scheduleIsAutomatic,
            isScanning: isScanning,
            dayBoundary: settings.dayBoundary,
            // The machine's zone now, never the schedule's: that was stamped at
            // first launch, and a user who travels reads the reset and their
            // midnight on the clock they are on.
            clockTimeZoneIdentifier: TimeZone.current.identifier,
            fiveHour: fiveHour,
            rejectedReading: rejected,
            scopedLimits: live(scopedLimits, now: now),
            regrant: epoch,
            authBlock: authBlock,
            // The user's own clock, like the re-grant row: an instant they lived through.
            extraUsage: extraUsage.flatMap { Snapshot.ExtraUsageRow($0, now: now, timeZone: .current) },
            planCredit: planCredit,
            windowStartCheck: windowStartCheck,
            surfaceShares: surfaceShares(surfaceBreakdown, in: window)
        )
    }

    /// The per-model limits still running, each with its age, the one closest
    /// to stopping work first.
    ///
    /// 🔴 With the refresh off nothing rewrites the cached block, so without
    /// this a red "94% · critical" outlived its week by days, and held the
    /// poll at the critical rate. No reset instant means nothing could ever
    /// take the row down, so it is not shown.
    ///
    /// ⚠️ Its own reset, never `window.end`: a limit that resets on another
    /// day is live, and hiding it would hide the one about to stop work.
    ///
    /// ⚠️ Expired ones go BEFORE the ordering. Picked first, a critical limit
    /// whose week had ended hid a live warning behind it.
    private static func live(_ limits: [UsageUtilization.ScopedLimit],
                             now: Date) -> [UsageUtilization.ScopedLimit] {
        limits.compactMap { limit in
            guard let resetsAt = limit.resetsAt, resetsAt > now else { return nil }
            var limit = limit
            limit.age = limit.fetchedAt.map { now.timeIntervalSince($0) }
            return limit
        }
        .sorted { $0.urgency > $1.urgency }
    }

    /// The split, only for the window it was reported beside: a fetch from
    /// the week that just ended describes that week, not this one.
    static func surfaceShares(_ breakdown: UsageUtilization.SurfaceBreakdown?,
                              in window: Window) -> Snapshot.SurfaceShares? {
        guard let breakdown,
              abs(breakdown.resetsAt.timeIntervalSince(window.end)) <= RateLimitHighWater.sameWindowTolerance
        else { return nil }
        // The user's own clock, like the extra-usage row.
        return Snapshot.SurfaceShares(breakdown, timeZone: .current)
    }

    /// How far Anthropic's reported start may sit from the 168-hour rule and
    /// still agree with it: the minute the two capture sources already
    /// tolerate on a reset (`RateLimitHighWater.sameWindowTolerance`).
    ///
    /// 🔴 Must not exceed `WindowLedger.sameResetTolerance`. The notification
    /// marks key on `window.start` and compare with that tolerance, so a start
    /// that moved further between two rebuilds (the field present on one and
    /// absent on the next) would re-fire an alert the user already had.
    /// `theAgreementToleranceSitsInsideTheNotificationEpochTolerance`.
    static let windowStartTolerance: TimeInterval = RateLimitHighWater.sameWindowTolerance

    /// The 168-hour window, checked against the start Anthropic reported for
    /// it. See `Snapshot.WindowStartCheck` for what each answer does.
    ///
    /// A start reported beside a different reset is about a different window
    /// (typically a dead capture rolled forward while the block still describes
    /// the week that ended) and is not read at all.
    static func checked(_ window: Window,
                        against reported: UsageUtilization.ReportedWindowStart?)
        -> (Window, Snapshot.WindowStartCheck) {
        guard let reported,
              abs(reported.resetsAt.timeIntervalSince(window.end)) <= RateLimitHighWater.sameWindowTolerance
        else { return (window, .notReported) }
        guard abs(reported.startedAt.timeIntervalSince(window.start)) <= windowStartTolerance else {
            return (window, .disagrees(reportedStart: reported.startedAt, ruleStart: window.start))
        }
        return (Window(start: reported.startedAt, end: window.end, now: window.now),
                .agrees(reportedStart: reported.startedAt))
    }

    /// The open allowance epoch, in `Date` terms, when one belongs to `window`.
    ///
    /// An epoch belongs to the window it opened in. A mark outlives its own
    /// window — `reconcile` clears it only once a capture for a *different*
    /// window arrives, and in the gap `CaptureSelection` hands back that dead
    /// mark as a stand-in — so a `Regrant` from the previous window is a
    /// reachable state, not a hypothetical.
    ///
    /// Same shape as the `capturedPercent` guard, and for the same reason:
    /// `windowFromReset` rolls a window forward from a dead capture, and
    /// anything keyed to the old one is then silently wrong about the new one.
    /// Here that would measure the extrapolation's denominator from an instant
    /// that is not in the window being measured.
    private static func openEpoch(_ regrant: RateLimitHighWater.Regrant?,
                                  in window: Window) -> Snapshot.Regrant? {
        guard let regrant else { return nil }
        let startedAt = Date(timeIntervalSince1970: regrant.startedAt)
        guard startedAt >= window.start, startedAt < window.end else { return nil }
        return Snapshot.Regrant(startedAt: startedAt, startPercent: regrant.startPercent)
    }

    /// How far through the **allowance epoch** `now` is: the epoch's own start
    /// to the window's end.
    ///
    /// A re-grant re-issues the allowance without moving `resets_at`, so an
    /// epoch is a shorter run to the same finish line and its fraction is
    /// measured against that shorter span — not against the seven days, of
    /// which most may already be gone. With no epoch open this is
    /// `window.elapsedFraction`, unchanged.
    ///
    /// 🔴 `Projection.minimumElapsedFraction` then lands on *this* fraction,
    /// which is the whole point of computing it here rather than in the view:
    /// mid-week the window is thirty times past the noise floor while a
    /// minutes-old epoch sits right on it, and the epoch is what the rate is
    /// being measured over. Read from `epoch` on every call, like
    /// `extrapolate` — a second re-grant re-bases the epoch wholesale.
    ///
    /// ⚠️ **A relative floor on a variable-length epoch is a variable absolute
    /// floor, and the spread is large.** Suppression lasts the first 2% of the
    /// epoch's run to the reset, which is fixed when the re-grant lands: ~2.9h
    /// if it opens six days out, ~72 min at two and a half days, and **~72
    /// seconds if it opens an hour before the reset**. That is the intended
    /// behaviour — a short epoch has proportionally less to be noisy about —
    /// but a re-grant near the reset is projected on almost immediately, so
    /// don't read the floor as a fixed few hours the way the window's is.
    ///
    /// Expressed as a `Window` rather than open-coded: the epoch's own start to
    /// the same finish line *is* a window in every respect this needs, so the
    /// zero-duration guard and the 0...1 clamp are `Window`'s — already covered
    /// by `fractionClampsBelowZeroAndAboveOne` and
    /// `zeroDurationWindowDoesNotDivideByZero` — instead of a second copy that
    /// has to be kept in step with them by hand.
    private static func epochElapsedFraction(_ epoch: Snapshot.Regrant?,
                                             in window: Window) -> Double {
        guard let epoch else { return window.elapsedFraction }
        return Window(start: epoch.startedAt, end: window.end, now: window.now)
            .elapsedFraction
    }

    /// The length of Anthropic's weekly window: exactly 168 hours.
    ///
    /// 🔴 Seconds, not calendar days. The reset is fixed in UTC: every observed
    /// `resets_at` from August to November 2026 fell on 07:00Z, on both sides
    /// of the 1 November clock change, so on a clock with DST the reset moves
    /// an hour (Fri 2:00 AM CDT became Fri 1:00 AM CST) and the week stays 168
    /// hours. Stepping by calendar days in the local zone kept the wall-clock
    /// time instead, which put the start of the transition week an hour early
    /// and rolled a dead capture an hour off. Observed on one account, across
    /// one autumn transition.
    public static let weekSeconds: TimeInterval = 604_800

    /// The window ending at `reset`, rolled forward in 168-hour steps if that
    /// instant has already passed — a capture can outlive its own window.
    static func windowFromReset(_ reset: Date, now: Date) -> Window {
        var end = reset
        if end <= now {
            // Closed form rather than a loop: a reset years dead is one step.
            let weeks = (now.timeIntervalSince(end) / weekSeconds).rounded(.down) + 1
            end = end.addingTimeInterval(weeks * weekSeconds)
        }
        return Window(start: end.addingTimeInterval(-weekSeconds), end: end, now: now)
    }

    /// The exact percentage at capture time, carried forward by whatever has
    /// been burned since.
    ///
    /// The capture supplies both halves of the calibration by itself: the true
    /// percentage, and — paired with the local token count at that instant —
    /// the units-per-percent needed to project past it. No stored anchors, no
    /// user input.
    ///
    /// 🔴 **Everything is measured from the allowance epoch, which is the window
    /// only while no re-grant is open.** `observed` counts from whenever the
    /// current allowance began, so the units it was bought with have to be
    /// counted from the same instant. Post-re-grant that instant is
    /// `regrant.startedAt`: `observed` is the new small percentage while
    /// `window.start` still drags in every token burned under the *previous*
    /// allowance, which inflated units-per-percent ~17x on the observed
    /// 2026-09-01 data and left the figure barely moving between captures.
    ///
    /// **Both cumulative measurements move together, and that is not
    /// cosmetic.** `since` is their difference, so the pre-epoch units cancel
    /// and the answer is the same either way — *provided* both move. Re-base
    /// only `unitsAtCapture` and `since` becomes "everything since the window
    /// started minus the epoch's own units", which on this data reads 71%
    /// instead of 7%. Re-base only `unitsNow` and `since` clamps to zero and
    /// the figure freezes at the capture. `Snapshot.unitsInWindow` is a
    /// different quantity and deliberately does not move: it is a true fact
    /// about the week, not a denominator.
    private static func extrapolate(capture: RateLimitCapture,
                                    cache: ScanCache,
                                    window: Window,
                                    epoch: Snapshot.Regrant?,
                                    weights: Weights) -> Double {
        let observed = capture.sevenDay.usedPercent

        // 🔴 Read from the epoch on EVERY call, never latched on "an epoch
        // exists". A second material drop inside an open epoch re-bases the
        // `Regrant` wholesale (`RateLimitHighWater.best`), which is the real
        // 51 -> 0 -> 20 -> 0 shape; anything that remembered the first epoch is
        // stale by the whole of it — this same error, one level down.
        let epochStart = epoch?.startedAt ?? window.start
        let epochStartPercent = epoch?.startPercent ?? 0

        // The capture's own 15-minute bucket straddles the capture instant, and
        // the sub-bucket detail was never stored — its units can't be split into
        // before and after. Attribute the whole bucket to *before*.
        //
        // Measuring to `capturedDate` instead looks right but isn't: `units` sums
        // whole buckets and excludes the one containing its upper bound, so every
        // token in the capture's own bucket got counted as "burned since the
        // capture" — including the ones already inside the captured percentage.
        // That phantom drift grew across each bucket and collapsed at every
        // boundary, so the figure visibly fell as time passed. Erring the other
        // way costs at most one bucket of genuine drift, and captures land every
        // 30s, so it is corrected almost immediately.
        let captureBucketEnd = Bucket.start(ofKey: Bucket.key(for: capture.capturedDate) + 1)
        let unitsAtCapture = cache.units(from: epochStart, to: captureBucketEnd,
                                         weights: weights)
        let unitsNow = cache.units(from: epochStart, to: window.end, weights: weights)

        // The progress the epoch's units actually bought. Without a re-grant
        // this is `observed` unchanged, so every ordinary window is untouched.
        // The noise guard belongs on this difference, not on `observed`: 1.5%
        // against an epoch that opened at 1% is half a point of signal, and
        // dividing by it is the near-zero denominator the guard exists to
        // refuse — however comfortably 1.5 clears the threshold on its own.
        let observedInEpoch = observed - epochStartPercent

        guard observedInEpoch >= minimumExtrapolationPercent, unitsAtCapture > 0 else {
            // Nothing trustworthy to scale by — report what Claude Code said.
            // Right after a re-grant `unitsAtCapture` is legitimately zero; the
            // window's units are not a stand-in for it, because they bought the
            // percentage of an allowance that no longer applies.
            return observed
        }

        let unitsPerPercent = unitsAtCapture / observedInEpoch
        let since = max(0, unitsNow - unitsAtCapture)
        return observed + since / unitsPerPercent
    }
}
