import Foundation

/// The 5-hour rate limit as the UI needs it. Entirely independent of the weekly
/// window: it carries its own reset instant, and — like the weekly percentage —
/// the number dies with the window it was measured in.
public struct FiveHourStatus: Equatable, Sendable {
    public let usedPercent: Double
    public let resetsAt: Date
    /// Seconds until `resetsAt`, resolved at build time so no view does clock
    /// arithmetic of its own.
    public let timeRemaining: TimeInterval
    /// When this figure was read, or last proven current. Its own date, because
    /// it outlives the weekly one: a weekly reset drops the live source while
    /// this window still has hours to run.
    public let readAt: Date?

    public init(usedPercent: Double, resetsAt: Date, timeRemaining: TimeInterval,
                readAt: Date? = nil) {
        self.readAt = readAt
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
        self.timeRemaining = timeRemaining
    }

    /// The window's own span. Fixed, and the reset is the only end of it this
    /// source reports — so `startedAt` is derived, not observed.
    public static let windowDuration: TimeInterval = 5 * 3_600

    /// When this window opened. Used as the five-hour signal's notification
    /// epoch, where it is a rigid function of `resetsAt` and so discriminates
    /// exactly as `resetsAt` does — the point is that it is *this* window's
    /// instant and never the weekly one's.
    public var startedAt: Date { resetsAt.addingTimeInterval(-Self.windowDuration) }

    public var remainingDescription: String {
        let total = max(0, DisplayValue.seconds(timeRemaining))
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        return hours > 0 ? "\(hours)h \(minutes)m" : "\(minutes)m"
    }

    /// The popover row value, assembled here so the view body stays declarative.
    public var rowValue: String {
        let value = "\(DisplayValue.whole(usedPercent))% · \(remainingDescription) left"
        return staleAge.map { "\(value) · \($0)" } ?? value
    }

    /// "3h ago" once the reading is an hour old, or `nil` while it is fresh.
    public var staleAge: String? {
        let age = readAt.map { Date().timeIntervalSince($0) }
        return CaptureAge.isStale(age) ? CaptureAge.description(age) : nil
    }
}

/// Everything the UI renders, computed in one pass. Views read this and do no
/// arithmetic of their own.
public struct Snapshot: Equatable, Sendable {

    /// The instant the weekly allowance was re-issued inside the current
    /// window, and the percentage it re-opened at.
    ///
    /// The `Date` twin of `RateLimitHighWater.Regrant`, which persists epoch
    /// seconds. `SnapshotBuilder` is the one place that conversion happens —
    /// everything downstream of the snapshot works in `Date`, and a view that
    /// had to convert would be doing arithmetic.
    public struct Regrant: Equatable, Sendable {
        /// When the new allowance began: the `provenAt` of the reading that
        /// reported it, never a detection wall-clock.
        public let startedAt: Date
        public let startPercent: Double

        public init(startedAt: Date, startPercent: Double) {
            self.startedAt = startedAt
            self.startPercent = startPercent
        }

        /// The popover row's label.
        ///
        /// One word, because the row is 272pt wide and the VALUE is the part
        /// that carries information. As `Limits re-granted` the row rendered
        /// `Fri 3:06 PM, opened at…` on the real 2026-09-04 re-grant — the
        /// truncated half being exactly the one `rowValue`'s note below says
        /// makes the drop legible. The row directly above it reads "Rate since
        /// re-grant", so the word is not standing alone. Measured against the
        /// widest value the format can produce in `RegrantRowTests`.
        public static let rowLabel = "Re-granted"

        /// The popover row's value: `"Mon 2:14 PM, opened at 0%"`.
        ///
        /// Assembled here, like `FiveHourStatus.rowValue` and
        /// `RejectedReading.rowValue`, because no view body in this codebase
        /// formats — and because `Sources/Burnline` has no test target, so a
        /// string built there is a string nothing can check.
        ///
        /// 🔴 `opened at N%` is `startPercent`: where the figure stood when the
        /// NEW limit was granted, not the figure it replaced. That is the only
        /// percentage this type carries, and it is the one that makes the drop
        /// legible — the headline is measured up from it. It is routinely 0,
        /// which is correct and is why nothing keys off its value.
        ///
        /// ⚠️ **`opened at`, never a bare `was`.** The scoreboard's own re-grant
        /// note reached this wording first and for a stronger reason — it sits
        /// inches from a percent column reading 30% on the same row, where `at
        /// 3%` parses as a restatement of it. The popover row is labelled
        /// "Rate since re-grant" and so was getting away with `was 0%`, but two
        /// notes about one event should not be worded two ways.
        public var rowValue: String { rowValue(in: .current) }

        /// The zone split out so the wording is testable without depending on
        /// wherever the suite happens to run.
        ///
        /// `.current` rather than the reset schedule's zone: a re-grant is an
        /// instant the user lived through, so it is reported on their own clock.
        /// The weekday is part of it — an epoch can have opened days ago inside
        /// a seven-day window, and a bare `2:14 PM` would be ambiguous across
        /// seven of them.
        ///
        /// `en_US_POSIX` because a custom `dateFormat` otherwise picks up the
        /// user's locale symbols and prints things like `14:14 PM`. The whole UI
        /// is hardcoded English.
        func rowValue(in timeZone: TimeZone) -> String {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "EEE h:mm a"
            // Through `DisplayValue`, which saturates: `Int(Double)` traps on a
            // value outside `Int`'s range, and every percentage here descends
            // from JSON on disk.
            return "\(formatter.string(from: startedAt)), opened at \(DisplayValue.whole(startPercent))%"
        }
    }

    public let window: Window
    /// Exact. Where the clock says you should be.
    public let targetPercent: Double
    /// `nil` until the user has supplied at least one calibration anchor.
    public let estimatedPercent: Double?
    /// Anthropic's own figure, unmodified — no extrapolation carried on top.
    ///
    /// Present only under `.live`, and only while the capture's own window is
    /// still the current one. `estimatedPercent` is this number carried forward
    /// by local token counts, which is the right thing to *display* and the
    /// wrong thing to *archive*: a week's final percentage can never be
    /// recomputed once Claude Code deletes the transcripts, so an estimate
    /// written there is permanently wrong.
    public let capturedPercent: Double?
    public let projectedPercent: Double?
    public let unitsInWindow: Double
    public let calibrationAge: TimeInterval?
    /// Where `estimatedPercent` came from — exact, calibrated, or absent.
    public let source: UsageSource
    /// True when the window came from Claude Code's `resets_at` rather than the
    /// user's configured schedule.
    public let isScheduleAutomatic: Bool
    public let isScanning: Bool
    public let dayBoundary: DayBoundary
    /// The user's clock: the zone the calendar-day boundary is evaluated in
    /// and the reset is read on. The machine's zone when the snapshot was
    /// built, never the reset schedule's, which was saved at first launch.
    public let clockTimeZoneIdentifier: String
    /// The 5-hour limit, when a live capture carries one that is still inside
    /// its own window. `nil` on plans that don't report it.
    public let fiveHour: FiveHourStatus?
    /// Set only when the reading on disk was overridden by the high-water mark,
    /// so the popover can explain a disagreement with the user's own terminal
    /// status line instead of looking broken.
    public let rejectedReading: RateLimitHighWater.RejectedReading?
    /// The per-model weekly limit, when the utilization source reports one.
    /// Absent on plans that don't, and absent entirely when only the statusline
    /// source is available — it omits this figure.
    public var scopedWeekly: UsageUtilization.ScopedLimit? { scopedLimits.first }
    /// Every per-model limit still running, the one closest to stopping work
    /// first. The row shows that one; the notifications go to every one that
    /// resets with the window on screen.
    public let scopedLimits: [UsageUtilization.ScopedLimit]
    /// The fullest per-model limit, whatever its grade, for the refresh rate.
    /// Not the row's: that is ordered by grade, so a limit at 97% that
    /// Anthropic still grades normal sits behind a warning at 90%.
    public var highestScopedPercent: Double? { scopedLimits.map(\.percent).max() }
    /// The allowance epoch currently open, when one is — the weekly allowance
    /// re-issued *inside* this window rather than at its reset.
    ///
    /// `nil` in the ordinary case, which is nearly always. Non-nil is the
    /// discriminator, never `startPercent`: the observed 2026-09-01 event
    /// re-granted to 0%, identical to the ordinary window-start value.
    ///
    /// Present only under `.live`, like `capturedPercent` and for the same
    /// reason — an epoch re-bases a figure that was measured from it, and only
    /// the extrapolated live figure is. A calibrated estimate counts from
    /// `window.start`, so an epoch beside it would describe nothing.
    public let regrant: Regrant?

    /// Why the anchor has stopped moving, when the cause is Claude Code's own
    /// ability to reach Anthropic rather than an idle machine.
    ///
    /// `nil` is both "healthy" and "never probed", and the two render
    /// identically on purpose — see `AuthBlock`.
    public let authBlock: AuthBlock?

    /// The extra-usage row, when extra usage is on or paused by Anthropic and
    /// its figure is under a month old. Resolved by `SnapshotBuilder`.
    public let extraUsage: ExtraUsageRow?
    /// The plan's monthly API-credit eligibility, for the Settings line.
    public let planCredit: PlanCredit?

    /// What Anthropic's own window start said about this window, when it said
    /// anything. See `WindowStartCheck`.
    public let windowStartCheck: WindowStartCheck

    /// The "By app" row, when Anthropic split this window's use across two
    /// or more apps. See `SurfaceShares`.
    public let surfaceShares: SurfaceShares?

    /// `seven_day_breakdown.window_started_at` against the 168-hour rule.
    ///
    /// Read for one window only: the one whose reset it was reported beside.
    /// Within `SnapshotBuilder.windowStartTolerance` it **agrees** and is the
    /// window's start. Further off it **disagrees** and the 168-hour rule
    /// stands, because the archive grid, the high-water mark and the
    /// notification marks are all keyed to it and one field nobody documents
    /// does not outweigh three months of 168-hour windows. A disagreement is
    /// shown by `BurnlineProbe`, not in the popover.
    public enum WindowStartCheck: Equatable, Sendable {
        /// Absent, malformed, about another window, or the typed schedule.
        case notReported
        case agrees(reportedStart: Date)
        case disagrees(reportedStart: Date, ruleStart: Date)
    }

    public init(window: Window, targetPercent: Double, estimatedPercent: Double?,
                capturedPercent: Double? = nil,
                projectedPercent: Double?, unitsInWindow: Double,
                calibrationAge: TimeInterval?, source: UsageSource = .paceOnly,
                isScheduleAutomatic: Bool = false, isScanning: Bool,
                dayBoundary: DayBoundary = .windowDay,
                clockTimeZoneIdentifier: String = TimeZone.current.identifier,
                fiveHour: FiveHourStatus? = nil,
                rejectedReading: RateLimitHighWater.RejectedReading? = nil,
                scopedLimits: [UsageUtilization.ScopedLimit] = [],
                regrant: Regrant? = nil,
                authBlock: AuthBlock? = nil,
                extraUsage: ExtraUsageRow? = nil,
                planCredit: PlanCredit? = nil,
                windowStartCheck: WindowStartCheck = .notReported,
                surfaceShares: SurfaceShares? = nil) {
        self.window = window
        self.targetPercent = targetPercent
        self.estimatedPercent = estimatedPercent
        self.capturedPercent = capturedPercent
        self.projectedPercent = projectedPercent
        self.unitsInWindow = unitsInWindow
        self.calibrationAge = calibrationAge
        self.source = source
        self.isScheduleAutomatic = isScheduleAutomatic
        self.isScanning = isScanning
        self.dayBoundary = dayBoundary
        self.clockTimeZoneIdentifier = clockTimeZoneIdentifier
        self.fiveHour = fiveHour
        self.rejectedReading = rejectedReading
        self.scopedLimits = scopedLimits
        self.regrant = regrant
        self.authBlock = authBlock
        self.extraUsage = extraUsage
        self.planCredit = planCredit
        self.windowStartCheck = windowStartCheck
        self.surfaceShares = surfaceShares
    }

    /// Age of the live figure, when there is one: since it was last PROVEN
    /// current when anything proves it, else since it was last seen. An undated
    /// re-confirmation of the same figure does not make it younger
    /// (`CaptureSelection.Resolution.trustedProvenAt`).
    public var liveAge: TimeInterval? {
        guard case let .live(capturedAt) = source else { return nil }
        return Date().timeIntervalSince(capturedAt)
    }

    /// Where you may be by the end of the current day.
    public var endOfDayPercent: Double {
        window.endOfDayPercent(boundary: dayBoundary,
                               timeZone: clock)
    }

    /// The reset, on the user's clock, to the minute.
    public func resetDescription(_ format: ResetSchedule.Format) -> String {
        ResetSchedule.description(of: window.end, format, on: clock)
    }

    /// True when the reset falls at midnight on the user's clock — the one case
    /// where the window day and the calendar day are the same thing.
    ///
    /// A date check, not a string one: comparing the formatted clock to
    /// `"12:00 AM"` read a midnight reset reported half a second early as
    /// `11:59 PM`.
    public var resetFallsAtMidnight: Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = clock
        let parts = calendar.dateComponents([.hour, .minute],
                                            from: ResetSchedule.toTheMinute(window.end))
        return parts.hour == 0 && parts.minute == 0
    }

    private var clock: TimeZone { TimeZone(identifier: clockTimeZoneIdentifier) ?? .current }

    /// The target the headline numbers compare against, per the user's mode.
    public func activeTarget(_ mode: TargetMode) -> Double {
        switch mode {
        case .realTime: return targetPercent
        case .endOfDay: return endOfDayPercent
        }
    }

    /// Positive means under budget. `nil` without a usage figure.
    public func delta(_ mode: TargetMode) -> Double? {
        guard let estimate = estimatedPercent else { return nil }
        return activeTarget(mode) - estimate
    }

    /// The caption under the popover's bar: the weekly figure, named as the
    /// all-models limit (History check fix 3, 2026-11-26).
    ///
    /// The per-model row's tooltip says it is "separate from the all-models
    /// figure above"; this is the line that makes that true. With no usage
    /// figure there is nothing to name. Width is pinned against the target
    /// beside it in `theWidestLegendStillFitsBesideTheTarget`.
    public var usedLegend: String {
        guard let estimated = estimatedPercent else { return "usage unknown" }
        return "\(DisplayValue.whole(estimated))% used · \(UsageUtilization.allModelsName)"
    }

    /// The projection row's label, which has to name its denominator once a
    /// second one is on screen.
    ///
    /// `targetPercent` is measured over the window and `projectedPercent` over
    /// the allowance epoch — deliberately, see `Projection` — so with an epoch
    /// open the popover shows two rates against two spans and said so nowhere.
    /// "At this rate" then silently means "at this rate since the re-grant",
    /// which is not the rate the pace figure beside it is about.
    ///
    /// A label and not a tooltip because the ambiguity is on the face of the
    /// row; a rule and not a view branch because every other rule in this app
    /// lives where the tests are. Kept to the width class of the string it
    /// replaces: the row's worst-case value is `over limit · 999% by reset`,
    /// and a longer label truncates one of the two.
    public var projectionLabel: String {
        regrant == nil ? "At this rate" : "Rate since re-grant"
    }

    /// How long the rate behind `projectedPercent` has been measured: since the
    /// open re-grant, or since the window began when none is.
    public var projectionBasis: TimeInterval {
        window.now.timeIntervalSince(regrant?.startedAt ?? window.start)
    }

    /// The popover's projection row turns red and says "over limit" only on
    /// this: over the limit, on at least a day of rate.
    ///
    /// 🔴 A rate measured over less than a day has not seen a night, so it
    /// overstates the week. The real case was a re-grant at 3:06 PM on a
    /// Friday and "over limit · 116% by reset" in red 21 hours later, on a
    /// six-day epoch. `Projection.minimumElapsedFraction` could not catch it:
    /// 21 hours is 15% of that epoch. The number is still shown; only the
    /// alarm waits. `PollDecision` still polls on the raw figure, which is the
    /// right reaction to an early reading: get a better one.
    public var projectionIsWarning: Bool {
        Projection.isOverLimit(projectedPercent)
            && projectionBasis >= Projection.minimumWarningBasis
    }

    /// The projection row's value: `over limit · 116% by reset` once it is an
    /// alarm, `early · 116% by reset` while it is over on less than a day.
    /// Leads with the word either way, so the state never rests on colour.
    public var projectionDescription: String {
        guard Projection.isOverLimit(projectedPercent), !projectionIsWarning,
              let projectedPercent else {
            return Projection.description(projectedPercent)
        }
        return "early · \(DisplayValue.whole(projectedPercent))% by reset"
    }

    /// No calibration yet — show the pace target alone.
    public var isPaceOnly: Bool { estimatedPercent == nil }

    /// The block, but only when it has something to explain.
    ///
    /// ⚠️ **A block never surfaces while the anchor is still fresh.** The
    /// utilization cache is throttled to five minutes, so a poll can legitimately
    /// refresh nothing and set a block seconds after a capture landed — and a red
    /// banner beside a green `Live · 30s ago` is the self-contradicting picture
    /// this whole feature exists to remove, not to create. A stale or absent
    /// anchor is the precondition for saying anything at all.
    public var visibleAuthBlock: AuthBlock? {
        guard let authBlock else { return nil }
        if let liveAge, !CaptureAge.isStale(liveAge) { return nil }
        return authBlock
    }

    public var isAuthBlocked: Bool { visibleAuthBlock != nil }

    /// Why the figure has stopped moving, in the popover's own words — or `nil`
    /// when there is nothing to say.
    ///
    /// 🔴 **Mutually exclusive with the auth banner, and that is a rule with a
    /// test rather than a view branch.** `CaptureAge.scarcityExplanation` offers
    /// two remedies — "a terminal session or Refresh now" — and while an auth
    /// block stands, both are dead: a terminal session lands on the login
    /// picker, and Refresh is gated. Showing it there sends the user to do
    /// something that cannot work.
    public var scarcityExplanation: String? {
        guard !isAuthBlocked else { return nil }
        return CaptureAge.scarcityExplanation(liveAge)
    }

    public var isCalibrationStale: Bool {
        guard let age = calibrationAge else { return false }
        return age > Calibration.stalenessThreshold
    }
}
