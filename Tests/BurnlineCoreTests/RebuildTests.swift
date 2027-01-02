import Testing
import Foundation
@testable import BurnlineCore

// One rebuild, and what one scan may start: the decisions that used to sit in
// `UsageStore`, where breaking them went unnoticed (review 2026-12-29, BL-20).

private let now = Date(timeIntervalSince1970: 1_786_000_000)
private let at = now.timeIntervalSince1970
private let weekEnds = at + 3 * 86_400
private let hour: TimeInterval = 3_600

private func reading(_ percent: Double, minutesAgo: Double, proven: Bool = true,
                     resetsAt: TimeInterval = weekEnds) -> RateLimitCapture {
    var c = RateLimitCapture(version: RateLimitCapture.currentVersion, capturedAt: at - minutesAgo * 60,
                             sevenDay: .init(usedPercent: percent, resetsAt: resetsAt),
                             fiveHour: .init(usedPercent: 22, resetsAt: at + 2 * hour))
    c.provenAt = proven ? c.capturedAt : nil
    return c
}

private func rebuild(_ candidates: [RateLimitCapture], utilization: UsageUtilization? = nil,
                     highWater: RateLimitHighWater = .empty, cache: ScanCache = ScanCache(),
                     settings: BurnlineSettings = .default,
                     authBlock: AuthBlock? = nil, isScanning: Bool = false) -> Rebuild {
    Rebuild.resolve(candidates: candidates, utilization: utilization, highWater: highWater,
                    cache: cache, settings: settings, authBlock: authBlock,
                    isScanning: isScanning, now: now)
}

// MARK: - The rebuild

@Test func aRebuildShowsSavesAndArchivesTheSameReading() {
    let built = rebuild([reading(40, minutesAgo: 30), reading(44, minutesAgo: 2)], isScanning: true)
    #expect(built.snapshot.capturedPercent == 44)
    #expect(built.snapshot.isScanning)
    #expect(built.resolution.highWater.sevenDay?.usedPercent == 44)
    #expect(built.pollAnchor == at - 120)
    #expect(built.observation == TrackingEntry(percent: 44, at: Date(timeIntervalSince1970: at - 120),
                                               resetsAt: Date(timeIntervalSince1970: weekEnds)))
}

/// Between readings the figure moves with what was scanned, priced and dated as
/// the settings say.
@Test func aRebuildUsesTheScannedUsageAndTheSettings() {
    var state = FileState()
    state.cells[String(Bucket.key(for: now.addingTimeInterval(-hour)))] = ["claude-sonnet-5": TokenCounts(output: 100)]
    let utc = TimeZone(identifier: "UTC")!
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = utc
    // A reset two days from now, set by hand.
    let reset = now.addingTimeInterval(2 * 86_400)
    var settings = BurnlineSettings.default
    settings.weights.output = 7
    settings.resetSchedule = ResetSchedule(weekday: calendar.component(.weekday, from: reset), hour: 13, timeZone: utc)
    let snapshot = rebuild([], cache: ScanCache(files: ["/p/a.jsonl": state]), settings: settings).snapshot
    #expect(snapshot.unitsInWindow == 700)
    #expect(snapshot.window.end == calendar.date(bySettingHour: 13, minute: 0, second: 0, of: reset))
}

/// The file holds a lower, older figure than the one already believed. The
/// popover says it was passed over, and the archive keeps the believed one.
@Test func aRefusedReadingIsNamedAndNotArchived() {
    let mark = rebuild([reading(44, minutesAgo: 5)]).resolution.highWater
    let built = rebuild([reading(30, minutesAgo: 1, proven: false)], highWater: mark)
    #expect(built.snapshot.capturedPercent == 44)
    #expect(built.snapshot.rejectedReading?.reportedPercent == 30)
    #expect(built.observation?.percent == 44)
}

/// A re-grant the mark holds reaches the popover.
@Test func anOpenReGrantReachesTheSnapshot() {
    let mark = RateLimitHighWater(sevenDay: .init(
        resetsAt: weekEnds, usedPercent: 12, capturedAt: at - 60, provenAt: at - 60,
        regrant: .init(startedAt: at - 5 * hour, startPercent: 1)))
    #expect(rebuild([], highWater: mark).snapshot.regrant?.startPercent == 1)
}

/// A figure for a week that has reset is not archived: that file cannot be
/// recomputed.
@Test func aReadingFromAnEndedWeekIsNotArchived() {
    let built = rebuild([reading(90, minutesAgo: 120, resetsAt: at - hour)])
    #expect(built.resolution.trusted != nil)
    #expect(built.observation == nil)
    #expect(built.pollAnchor == nil)
}

@Test func withNothingReadThereIsNothingToArchiveOrAnchorOn() {
    let built = rebuild([])
    #expect(built.snapshot.estimatedPercent == nil)
    #expect(built.observation == nil)
    #expect(built.pollAnchor == nil)
}

@Test func theUsageBlockReachesTheSnapshotWhole() throws {
    let formatter = ISO8601DateFormatter()
    let ends = formatter.string(from: Date(timeIntervalSince1970: weekEnds))
    let starts = formatter.string(from: Date(timeIntervalSince1970: weekEnds - 7 * 86_400))
    let block = try JSONDecoder().decode(UsageUtilization.self, from: Data("""
    {"fetchedAtMs":\(Int((at - 60) * 1000)),"utilization":{
      "seven_day":{"utilization":61,"resets_at":"\(ends)"},
      "seven_day_breakdown":{"window_started_at":"\(starts)","rows":[
        {"display_name":"Claude Code","percent":80},{"display_name":"Chats","percent":20}]},
      "limits":[{"kind":"weekly_scoped","group":"weekly","percent":88,"severity":"critical",
        "resets_at":"\(ends)","scope":{"model":{"display_name":"Fable"}},"is_active":true}],
      "spend":{"used":{"amount_minor":1240,"currency":"USD","exponent":2},
        "limit":{"amount_minor":3500,"currency":"USD","exponent":2},
        "percent":35,"severity":"normal","enabled":true,"disabled_reason":null},
      "extra_usage":{"user_disabled":false,"credits_ever_enabled":true,
        "disabled_reason":null,"spend_limit_reached":false}}}
    """.utf8))
    let snapshot = rebuild([try #require(block.asCapture())], utilization: block).snapshot
    #expect(snapshot.scopedWeekly?.modelName == "Fable")
    #expect(snapshot.extraUsage != nil)
    #expect(snapshot.surfaceShares != nil)
    guard case .agrees = snapshot.windowStartCheck else {
        Issue.record("the reported week start was not checked: \(snapshot.windowStartCheck)")
        return
    }
}

/// Each figure's age counts from its own proof, not from the last sighting.
@Test func theAgesComeFromTheProofs() {
    let mark = RateLimitHighWater(
        sevenDay: .init(resetsAt: weekEnds, usedPercent: 40, capturedAt: at - 60, provenAt: at - 3 * hour),
        fiveHour: .init(resetsAt: at + 2 * hour, usedPercent: 22, capturedAt: at - 2 * hour))
    let snapshot = rebuild([], highWater: mark).snapshot
    #expect(snapshot.source == .live(capturedAt: Date(timeIntervalSince1970: at - 3 * hour)))
    #expect(snapshot.fiveHour?.readAt == Date(timeIntervalSince1970: at - 2 * hour))
}

// MARK: - A sign-in warning

private func signedOut(hoursAgo: Double) -> AuthBlock {
    AuthBlock(kind: .signedOut, detectedAt: now.addingTimeInterval(-hoursAgo * hour))
}

/// The proof is on the candidates only: the trusted capture comes back without it.
@Test func aNewerProvenReadingClearsASignInWarning() {
    let built = rebuild([reading(40, minutesAgo: 5)], authBlock: signedOut(hoursAgo: 1))
    #expect(built.authBlock == nil)
    #expect(built.snapshot.authBlock == nil)
}

/// An older one proves nothing about now, and neither does one dated ahead.
@Test func aSignInWarningStandsWithoutARealProof() {
    for candidates in [[], [reading(40, minutesAgo: 120)], [reading(40, minutesAgo: 1, proven: false)],
                       [reading(40, minutesAgo: -24 * 60)]] {
        let built = rebuild(candidates, authBlock: signedOut(hoursAgo: 1))
        #expect(built.authBlock?.kind == .signedOut, "\(candidates)")
        #expect(built.snapshot.authBlock?.kind == .signedOut, "\(candidates)")
    }
}

// MARK: - What one scan may start

private func step(refresh: Bool, _ built: Rebuild, every: RefreshInterval = .sixty,
                  lastPollMinutesAgo: Double? = nil, failures: Int = 0,
                  lastProbeMinutesAgo: Double? = 1, isBlocked: Bool = false) -> PollDecision.Step {
    var settings = BurnlineSettings.default
    settings.refreshesUsageAutomatically = refresh
    settings.usageRefreshInterval = every
    return PollDecision.next(settings: settings, snapshot: built.snapshot, pollAnchor: built.pollAnchor,
                             lastPollAt: lastPollMinutesAgo.map { now.addingTimeInterval(-$0 * 60) },
                             consecutiveFailures: failures,
                             lastProbeAt: lastProbeMinutesAgo.map { now.addingTimeInterval(-$0 * 60) },
                             isBlocked: isBlocked, now: now)
}

/// 🔴 The one that matters most: it would use someone's allowance unasked.
@Test func withTheRefreshSwitchedOffNothingEverPolls() {
    let figures = [rebuild([]), rebuild([reading(95, minutesAgo: 600)]), rebuild([reading(20, minutesAgo: 1)])]
    for built in figures {
        for probe in [nil, 1, 20, 600] as [Double?] {
            for failures in [0, 3] {
                for blocked in [false, true] {
                    #expect(step(refresh: false, built, failures: failures, lastProbeMinutesAgo: probe,
                                 isBlocked: blocked) != .poll)
                }
            }
        }
    }
    // The same figures do poll once it is on.
    #expect(step(refresh: true, figures[0]) == .poll)
    #expect(step(refresh: true, figures[1]) == .poll)
    #expect(step(refresh: true, figures[2]) == .nothing)
}

@Test func aFailedPollWaitsAndTheSignInCheckHasItsOwnTurn() {
    let stale = rebuild([reading(20, minutesAgo: 600)])
    #expect(step(refresh: true, stale, lastPollMinutesAgo: 4, failures: 1) == .nothing)
    #expect(step(refresh: true, stale, lastPollMinutesAgo: 6, failures: 1) == .poll)
    #expect(step(refresh: false, stale, lastProbeMinutesAgo: nil) == .probe)
    #expect(step(refresh: false, stale, lastProbeMinutesAgo: 16) == .probe)
    #expect(step(refresh: false, stale, lastProbeMinutesAgo: 14) == .nothing)
    #expect(step(refresh: false, stale, lastProbeMinutesAgo: 2, isBlocked: true) == .probe)
}

/// A reading that keeps coming in shows the sign-in works, so nothing is run to
/// check it. By the Mac's own clock, which is what `Snapshot.liveAge` reads.
@Test func aFreshReadingNeedsNoSignInCheck() {
    let now = Date()
    func next(readingMinutesAgo: Double) -> PollDecision.Step {
        let read = now.timeIntervalSince1970 - readingMinutesAgo * 60
        var capture = RateLimitCapture(
            version: RateLimitCapture.currentVersion, capturedAt: read,
            sevenDay: .init(usedPercent: 20, resetsAt: now.timeIntervalSince1970 + 3 * 86_400), fiveHour: nil)
        capture.provenAt = read
        let built = Rebuild.resolve(candidates: [capture], utilization: nil, highWater: .empty, cache: ScanCache(),
                                    settings: .default, authBlock: nil, isScanning: false, now: now)
        return PollDecision.next(settings: .default, snapshot: built.snapshot, pollAnchor: built.pollAnchor,
                                 lastPollAt: nil, consecutiveFailures: 0,
                                 lastProbeAt: now.addingTimeInterval(-16 * 60), isBlocked: false, now: now)
    }
    #expect(next(readingMinutesAgo: 1) == .nothing)
    #expect(next(readingMinutesAgo: 600) == .probe)
}

/// An idle session keeps sending the same reading, with nothing to show when it
/// was made. The refresh must not take it for a new one. The sign-in check must,
/// or it would run every 15 minutes for as long as that session is open.
@Test func aReadingSeenButNotProvenIsPolledForAndNeedsNoSignInCheck() {
    let now = Date(), seen = now.timeIntervalSince1970 - 60
    let capture = RateLimitCapture(
        version: RateLimitCapture.currentVersion, capturedAt: seen,
        sevenDay: .init(usedPercent: 20, resetsAt: now.timeIntervalSince1970 + 3 * 86_400), fiveHour: nil)
    let built = Rebuild.resolve(candidates: [capture], utilization: nil, highWater: .empty, cache: ScanCache(),
                                settings: .default, authBlock: nil, isScanning: false, now: now)
    #expect(built.pollAnchor == nil)
    #expect(built.snapshot.liveAge.map { $0 < 120 } == true)
    func next(refresh: Bool) -> PollDecision.Step {
        var settings = BurnlineSettings.default
        settings.refreshesUsageAutomatically = refresh
        return PollDecision.next(settings: settings, snapshot: built.snapshot, pollAnchor: built.pollAnchor,
                                 lastPollAt: nil, consecutiveFailures: 0,
                                 lastProbeAt: now.addingTimeInterval(-16 * 60), isBlocked: false, now: now)
    }
    #expect(next(refresh: true) == .poll)
    #expect(next(refresh: false) == .nothing)
}

/// Each figure on its own can shorten the wait, and so can the setting.
@Test func theWaitFollowsTheFigureClosestToItsLimit() {
    func due(weekly: Double? = 20, fiveHour: Double? = nil, model: Double? = nil, projected: Double? = nil,
             every: RefreshInterval = .sixty, anchorMinutesAgo: Double) -> Bool {
        var settings = BurnlineSettings.default
        settings.refreshesUsageAutomatically = true
        settings.usageRefreshInterval = every
        let window = Window(start: now.addingTimeInterval(-4 * 86_400), end: now.addingTimeInterval(3 * 86_400), now: now)
        let snapshot = Snapshot(
            window: window, targetPercent: 50, estimatedPercent: weekly, projectedPercent: projected,
            unitsInWindow: 0, calibrationAge: nil, source: .live(capturedAt: now), isScanning: false,
            fiveHour: fiveHour.map { FiveHourStatus(usedPercent: $0, resetsAt: now.addingTimeInterval(hour), timeRemaining: hour) },
            scopedLimits: model.map { [.init(percent: $0, severity: "normal", modelName: "Fable", resetsAt: window.end)] } ?? [])
        return PollDecision.next(settings: settings, snapshot: snapshot, pollAnchor: at - anchorMinutesAgo * 60,
                                 lastPollAt: nil, consecutiveFailures: 0, lastProbeAt: now,
                                 isBlocked: false, now: now) == .poll
    }
    #expect(!due(anchorMinutesAgo: 25))
    #expect(due(anchorMinutesAgo: 56))
    #expect(due(every: .fifteen, anchorMinutesAgo: 16))
    // Near a limit it is 20 minutes, and 10 when one is about to be hit.
    for near in [due(weekly: 85, anchorMinutesAgo: 21), due(fiveHour: 75, anchorMinutesAgo: 21),
                 due(model: 85, anchorMinutesAgo: 21), due(projected: 130, anchorMinutesAgo: 21)] {
        #expect(near)
    }
    #expect(!due(weekly: 85, anchorMinutesAgo: 19))
    #expect(due(model: 94, anchorMinutesAgo: 11))
    #expect(!due(model: 94, anchorMinutesAgo: 9))
}

// MARK: - Alerts follow "Compare against"

/// 52% used against 40% now and 43% by the end of today: 12 points over by one
/// choice, and 9 by the other. The alert is set at 10.
@Test func theAlertIsMeasuredAgainstTheChosenTarget() {
    let window = Window(start: now.addingTimeInterval(-2.8 * 86_400), end: now.addingTimeInterval(4.2 * 86_400), now: now)
    let snapshot = Snapshot(window: window, targetPercent: window.targetPercent, estimatedPercent: 52,
                            projectedPercent: nil, unitsInWindow: 0, calibrationAge: nil,
                            source: .live(capturedAt: now), isScanning: false)
    var settings = BurnlineSettings.default
    settings.notifications = NotificationSettings(enabled: true, behindPacePoints: 10,
                                                  weeklyPercent: 99, fiveHourPercent: 99)
    settings.targetMode = .realTime
    #expect(NotificationDecision.evaluate(snapshot: snapshot, settings: settings, marks: NotificationMarks())
        .emissions.map(\.signal) == [.behindPace])
    settings.targetMode = .endOfDay
    #expect(NotificationDecision.evaluate(snapshot: snapshot, settings: settings, marks: NotificationMarks())
        .emissions.isEmpty)
    settings.targetMode = .realTime
    settings.notifications.enabled = false
    #expect(NotificationDecision.evaluate(snapshot: snapshot, settings: settings, marks: NotificationMarks())
        .emissions.isEmpty)
}
