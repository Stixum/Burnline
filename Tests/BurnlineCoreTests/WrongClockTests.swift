import Testing
import Foundation
@testable import BurnlineCore

// A reading taken while the Mac's clock was ahead (review 2026-12-21, BL-3).
// Once the clock was right its date was still to come, so the figure read
// "Live · just now" for a day, the refresh waited a day, and a real re-grant
// was refused as older than the mark. One rule: a date the clock has not
// reached proves nothing.

// MARK: - Fixtures

/// The moment the clock is put right, three days into the week.
private let fixedAt: TimeInterval = 1_786_690_800
private let weekEnds = fixedAt + 4 * 86_400
private let hour: TimeInterval = 3_600
/// What the clock said while it was a day ahead.
private let dayAhead = fixedAt + 24 * hour

private func clockReading(_ percent: Double, at captured: TimeInterval, provenAt: TimeInterval? = nil,
                          resetsAt: TimeInterval = weekEnds,
                          fiveHour: RateLimitCapture.Reading? = nil) -> RateLimitCapture {
    var c = RateLimitCapture(version: RateLimitCapture.currentVersion, capturedAt: captured,
                             sevenDay: .init(usedPercent: percent, resetsAt: resetsAt),
                             fiveHour: fiveHour)
    c.provenAt = provenAt
    return c
}

private func proven(_ percent: Double, at instant: TimeInterval) -> RateLimitCapture {
    clockReading(percent, at: instant, provenAt: instant)
}

private func held(_ percent: Double, at captured: TimeInterval, provenAt: TimeInterval?,
                  regrant: RateLimitHighWater.Regrant? = nil,
                  refused: [TimeInterval]? = nil) -> RateLimitHighWater {
    var mark = RateLimitHighWater(sevenDay: .init(resetsAt: weekEnds, usedPercent: percent,
                                                  capturedAt: captured, provenAt: provenAt,
                                                  regrant: regrant))
    mark.refusedDates = refused
    return mark
}

/// The rebuild loop: each pass resolves against the mark the last one saved,
/// through the encoder, because a relaunch reads it back from disk.
private struct Rebuilds {
    var mark: RateLimitHighWater
    mutating func pass(_ candidates: [RateLimitCapture], now: TimeInterval) throws -> CaptureSelection.Resolution {
        let saved = try JSONDecoder().decode(RateLimitHighWater.self, from: JSONEncoder().encode(mark))
        let resolution = CaptureSelection.resolve(candidates, against: saved, now: now)
        mark = resolution.highWater
        return resolution
    }
}

/// Seconds the footer's label counts, as `SnapshotBuilder.build` dates it.
private func labelAge(_ r: CaptureSelection.Resolution, now: TimeInterval) throws -> TimeInterval {
    let trusted = try #require(r.trusted)
    return now - min(trusted.capturedAt, r.trustedProvenAt ?? trusted.capturedAt)
}

private func polls(_ r: CaptureSelection.Resolution, now: TimeInterval) -> Bool {
    PollDecision.shouldPoll(enabled: true, anchorAge: r.lastProvenAt(now: now).map { now - $0 },
                            lastPollAt: nil, consecutiveFailures: 0, interval: 45 * 60,
                            now: Date(timeIntervalSince1970: now))
}

// MARK: - The figure on screen

@Test func aFigureReadUnderAClockThatWasAheadAgesOnceTheClockIsRight() throws {
    let onDisk = proven(40, at: dayAhead)
    var app = Rebuilds(mark: held(40, at: dayAhead, provenAt: dayAhead))

    for hours in [0.0, 1, 6, 23] {
        let now = fixedAt + hours * hour
        let r = try app.pass([onDisk], now: now)
        #expect(r.trusted?.sevenDay.usedPercent == 40)
        #expect(try labelAge(r, now: now) == hours * hour)
        #expect(polls(r, now: now))
    }
}

/// The same figure republished by an idle session, now correctly stamped, is
/// ordinary: it counts from when it was seen, and still proves nothing.
@Test func aRefreshOnceTheClockIsRightIsBelieved() throws {
    var app = Rebuilds(mark: held(40, at: dayAhead, provenAt: dayAhead))
    _ = try app.pass([proven(40, at: dayAhead)], now: fixedAt)

    let now = fixedAt + 600
    let r = try app.pass([proven(41, at: now - 5)], now: now)
    #expect(r.trusted?.sevenDay.usedPercent == 41)
    #expect(try labelAge(r, now: now) == 5)
    #expect(r.lastProvenAt(now: now) == now - 5)
    #expect(!polls(r, now: now))
}

@Test func aRealReGrantIsAcceptedAfterTheClockIsPutRight() throws {
    var app = Rebuilds(mark: held(40, at: dayAhead, provenAt: dayAhead))
    _ = try app.pass([proven(40, at: dayAhead)], now: fixedAt)

    let now = fixedAt + hour
    let r = try app.pass([proven(2, at: now - 5)], now: now)
    #expect(r.trusted?.sevenDay.usedPercent == 2)
    #expect(r.rejected == nil)
    #expect(r.regrant == .init(startedAt: now - 5, startPercent: 2))
}

/// Several files, one of them left by a session that ended while the clock was
/// ahead: it may not outrank the reading that has a real date.
@Test func aFileDatedAheadNeverOutranksOneWithARealDate() throws {
    var app = Rebuilds(mark: held(40, at: dayAhead, provenAt: dayAhead))
    _ = try app.pass([clockReading(40, at: dayAhead)], now: fixedAt)
    let now = fixedAt + hour
    let r = try app.pass([clockReading(40, at: dayAhead), proven(2, at: now - 5)], now: now)

    #expect(r.trusted?.sevenDay.usedPercent == 2)
    #expect(r.onDisk?.sevenDay.usedPercent == 2)
    #expect(r.candidates.map(\.isAheadOfTheClock) == [true, false])
}

/// A higher figure is news and takes today's date, so date alone would put it
/// first. The reading that has a real date is still the one to believe.
@Test func aHigherFigureDatedAheadDoesNotHideATrueLowerOne() {
    let r = CaptureSelection.resolve([proven(40, at: dayAhead), proven(35, at: fixedAt - 5)],
                                     against: held(30, at: fixedAt - hour, provenAt: fixedAt - hour),
                                     now: fixedAt)
    #expect(r.trusted?.sevenDay.usedPercent == 35)
    #expect(r.lastProvenAt(now: fixedAt) == fixedAt - 5)
}

/// Minutes are enough: a clock set by hand is rarely a whole day out.
@Test func aDateMinutesAheadIsRefusedToo() {
    let r = CaptureSelection.resolve([proven(40, at: fixedAt + 6 * 60)], against: .empty, now: fixedAt)
    #expect(r.candidates.map(\.isAheadOfTheClock) == [true])
    #expect(r.lastProvenAt(now: fixedAt) == nil)
}

/// The figure is real even though its date is not: with nothing better on
/// disk it is shown, dated to when the app first had it in hand.
@Test func aHigherFigureDatedAheadIsShownFromWhenItWasSeen() throws {
    var app = Rebuilds(mark: held(30, at: fixedAt - 9 * hour, provenAt: fixedAt - 9 * hour))
    let onDisk = proven(40, at: dayAhead)

    #expect(try app.pass([onDisk], now: fixedAt).trusted?.sevenDay.usedPercent == 40)
    let r = try app.pass([onDisk], now: fixedAt + 2 * hour)
    #expect(try labelAge(r, now: fixedAt + 2 * hour) == 2 * hour)
}

@Test func aLowerFigureDatedAheadCannotLowerTheMark() throws {
    var app = Rebuilds(mark: held(40, at: fixedAt - hour, provenAt: fixedAt - hour))
    let r = try app.pass([proven(12, at: dayAhead)], now: fixedAt)

    #expect(r.trusted?.sevenDay.usedPercent == 40)
    #expect(r.regrant == nil)
    #expect(try labelAge(r, now: fixedAt) == hour)
}

/// Another account's week, ending sooner, takes over only when it is seen
/// after the mark. A date ahead of the clock does not say it was.
@Test func aSoonerWeekDatedAheadDoesNotReplaceTheMark() throws {
    let mark = held(40, at: fixedAt - hour, provenAt: fixedAt - hour)
    let r = CaptureSelection.resolve([clockReading(70, at: dayAhead, resetsAt: weekEnds - 2 * 86_400)],
                                     against: mark, now: fixedAt)
    #expect(r.trusted?.sevenDay.usedPercent == 40)
}

/// A new week is news whatever its date says.
@Test func aNewWeekDatedAheadStillReplacesTheMark() throws {
    let last = RateLimitHighWater(sevenDay: .init(resetsAt: fixedAt - hour, usedPercent: 90,
                                                  capturedAt: fixedAt - 2 * hour))
    let r = CaptureSelection.resolve([proven(3, at: dayAhead)], against: last, now: fixedAt)
    #expect(r.trusted?.sevenDay.usedPercent == 3)
    #expect(r.trusted?.capturedAt == fixedAt)
}

@Test func aFiveHourMarkDatedAheadCanBeLoweredAgain() throws {
    let fiveEnds = fixedAt + 4 * hour
    var mark = held(40, at: fixedAt - hour, provenAt: fixedAt - hour)
    mark.fiveHour = .init(resetsAt: fiveEnds, usedPercent: 80, capturedAt: fixedAt + 3 * hour,
                          provenAt: fixedAt + 3 * hour)
    let now = fixedAt + hour
    let settled = CaptureSelection.resolve([], against: mark, now: fixedAt).highWater
    let r = CaptureSelection.resolve([clockReading(40, at: now, provenAt: now,
                                                   fiveHour: .init(usedPercent: 10, resetsAt: fiveEnds))],
                                     against: settled, now: now)
    #expect(r.trusted?.fiveHour?.usedPercent == 10)
}

// MARK: - An open re-grant dated ahead

/// Opened under the wrong clock, it refused every true reading for a day and
/// measured the rate from an instant still to come.
@Test func aReGrantDatedAheadIsMeasuredFromWhenTheClockWasPutRight() throws {
    var app = Rebuilds(mark: held(5, at: dayAhead, provenAt: dayAhead,
                                  regrant: .init(startedAt: dayAhead - hour, startPercent: 2)))
    #expect(try app.pass([], now: fixedAt).regrant == .init(startedAt: fixedAt, startPercent: 5))

    let now = fixedAt + hour
    let r = try app.pass([clockReading(51, at: now), proven(9, at: now - 5)], now: now)
    #expect(r.trusted?.sevenDay.usedPercent == 9)
    #expect(r.regrant == .init(startedAt: fixedAt, startPercent: 5))
}

// MARK: - When the clock catches up

/// A date refused once stays refused. A day later the clock reaches it, and
/// an old, lower figure would come back as a proven, newer one: a re-grant
/// that never happened.
@Test func aRefusedDateIsNotBelievedOnceTheClockReachesIt() throws {
    let left = proven(40, at: dayAhead)
    var app = Rebuilds(mark: held(40, at: dayAhead, provenAt: dayAhead))
    _ = try app.pass([left], now: fixedAt)
    _ = try app.pass([left, proven(55, at: fixedAt + 20 * hour)], now: fixedAt + 20 * hour)

    let now = dayAhead + 60
    let r = try app.pass([left, proven(55, at: fixedAt + 20 * hour)], now: now)
    #expect(r.trusted?.sevenDay.usedPercent == 55)
    #expect(r.regrant == nil)
    #expect(r.lastProvenAt(now: now) == fixedAt + 20 * hour)
}

/// Alone on disk, the same: the label must not jump back to "just now".
@Test func aRefusedDateDoesNotMakeTheFigureFreshLater() throws {
    var app = Rebuilds(mark: held(40, at: dayAhead, provenAt: dayAhead))
    _ = try app.pass([proven(40, at: dayAhead)], now: fixedAt)
    let r = try app.pass([proven(40, at: dayAhead)], now: dayAhead + 60)

    #expect(try labelAge(r, now: dayAhead + 60) == 24 * hour + 60)
    #expect(polls(r, now: dayAhead + 60))
}

@Test func refusedDatesAreForgottenAWeekAfterTheyPass() throws {
    let old = fixedAt - 8 * 86_400, recent = fixedAt - 6 * 86_400
    let r = CaptureSelection.resolve([], against: held(40, at: fixedAt, provenAt: nil, refused: [old, recent]),
                                     now: fixedAt)
    #expect(r.highWater.refusedDates == [recent])
}

/// A mark saved by an earlier version has no such list and still loads.
@Test func aMarkSavedBeforeRefusedDatesStillLoads() throws {
    let saved = #"{"version":2,"sevenDay":{"resetsAt":100,"usedPercent":40,"capturedAt":50}}"#
    let mark = try JSONDecoder().decode(RateLimitHighWater.self, from: Data(saved.utf8))
    #expect(mark.isCompatible)
    #expect(mark.sevenDay?.usedPercent == 40)
}

// MARK: - A source whose own clock runs a little ahead

/// Claude Code in a container can stamp every reading a minute or two ahead of
/// the Mac for as long as it runs. Refusing each one meant the source was never
/// believed, a real re-grant included, and the refused dates piled up.
@Test func aSourceRunningMinutesAheadIsBelievedAndNothingIsStored() throws {
    var app = Rebuilds(mark: held(40, at: fixedAt - hour, provenAt: fixedAt - hour))
    for pass in 0..<200 {
        let now = fixedAt + Double(pass) * 30
        let percent = pass < 100 ? 41.0 : 2
        let r = try app.pass([proven(percent, at: now + 120)], now: now)
        #expect(r.trusted?.sevenDay.usedPercent == percent)
        #expect(try labelAge(r, now: now) == 0)
        #expect(r.lastProvenAt(now: now) == now)
        #expect(r.highWater.refusedDates == nil)
        #expect(r.regrant == (pass < 100 ? nil : .init(startedAt: fixedAt + 3_000, startPercent: 2)))
    }
}

/// Two sessions in that container: the one that spoke last still wins. Dating
/// both "now" would have left it to the order of the files.
@Test(arguments: [30.0, 90])
func sessionsOfOneFastSourceKeepTheirOrder(olderLead: TimeInterval) {
    let r = CaptureSelection.resolve([proven(40, at: fixedAt + olderLead), proven(2, at: fixedAt + 120)],
                                     against: held(40, at: fixedAt - hour, provenAt: fixedAt - hour),
                                     now: fixedAt)
    #expect(r.trusted?.sevenDay.usedPercent == 2)
    #expect(r.rejected == nil)
}

/// The lead belongs to the source that is ahead. The Mac's own dates beside it
/// stay as they are, and a file left a whole day ahead does not count as lead.
@Test func onlyTheFastSourcesDatesMoveAndOnlyByItsOwnLead() {
    let r = CaptureSelection.resolve([proven(41, at: fixedAt - 30), clockReading(41, at: fixedAt + 120),
                                      proven(41, at: dayAhead)],
                                     against: .empty, now: fixedAt)
    #expect(r.candidates.map(\.isAheadOfTheClock) == [false, false, true])
    #expect(r.candidates[0].capture == proven(41, at: fixedAt - 30))
    #expect(r.candidates[1].capture == clockReading(41, at: fixedAt))
}

/// A file left minutes ahead does not stay "just now": it ages from its own date.
@Test func aFileLeftMinutesAheadAgesOnceTheClockPassesIt() throws {
    var app = Rebuilds(mark: .empty)
    let left = proven(40, at: fixedAt + 120)
    #expect(try labelAge(app.pass([left], now: fixedAt), now: fixedAt) == 0)
    let now = fixedAt + 600
    #expect(try labelAge(app.pass([left], now: now), now: now) == 480)
}

/// Further ahead is still refused, and the list of dates stays short. The date
/// of a file that is still on disk is never the one dropped.
@Test func aSourceAnHourAheadCannotFillTheMarkFile() throws {
    var app = Rebuilds(mark: held(40, at: fixedAt - hour, provenAt: fixedAt - hour))
    let left = proven(12, at: fixedAt + 7 * 60)
    for pass in 0..<400 {
        let now = fixedAt + Double(pass) * 30
        let r = try app.pass([left, proven(40, at: now + hour)], now: now)
        let dates = try #require(r.highWater.refusedDates)
        #expect(dates.count <= ClockSkew.rememberedDates + 2)
        #expect(dates.contains(left.capturedAt))
        #expect(r.trusted?.sevenDay.usedPercent == 40)
    }
    #expect(app.mark.refusedDates?.count == ClockSkew.rememberedDates + 2)
    // What is dropped is what the clock reaches first: the rest is the danger.
    #expect(app.mark.refusedDates?.contains(fixedAt + 398 * 30 + hour) == true)
}

// MARK: - Saying so

/// Burnline was closed while the clock was ahead, so the newest real reading
/// has a date that cannot be believed. An older one is shown, and the row says
/// another figure was left out.
@Test func aNewerFigureDatedAheadIsReportedWhenAnOlderOneIsShown() throws {
    let files = [proven(40, at: dayAhead), proven(35, at: fixedAt - 5)]
    var app = Rebuilds(mark: held(30, at: fixedAt - hour, provenAt: fixedAt - hour))
    let r = try app.pass(files, now: fixedAt)
    let row = try #require(r.rejected)
    #expect(row.rowValue == "said 40%, kept 35%")
    #expect(row.rowLabel == "Reading ignored")
    #expect(row.explanation.contains("ahead of this Mac's clock"))
    // The other reasons are not this one.
    #expect(!row.explanation.contains("re-granted"))

    // It stays until a true reading catches up.
    #expect(try app.pass(files, now: fixedAt + hour).rejected == row)
    let now = fixedAt + 2 * hour
    #expect(try app.pass(files + [proven(41, at: now)], now: now).rejected == nil)
}

/// Several left out: the highest is the one that can be newest.
@Test func theHighestFigureDatedAheadIsTheOneReported() {
    let r = CaptureSelection.resolve([proven(45, at: dayAhead - hour), proven(40, at: dayAhead), proven(35, at: fixedAt - 5)],
                                     against: held(30, at: fixedAt - hour, provenAt: fixedAt - hour), now: fixedAt)
    #expect(r.rejected?.rowValue == "said 45%, kept 35%")
}

/// An older file with a true date is outranked as it always was, with no row.
@Test func aHigherFigureWithATrueOlderDateIsNotCalledDatedAhead() {
    let r = CaptureSelection.resolve([proven(40, at: fixedAt - 600), proven(35, at: fixedAt - 5)],
                                     against: held(30, at: fixedAt - hour, provenAt: fixedAt - hour), now: fixedAt)
    #expect(r.trusted?.sevenDay.usedPercent == 35)
    #expect(r.rejected == nil)
}

/// With nothing better on disk, no figure is left out for its date.
@Test func filesThatAreAllDatedAheadReportNothing() throws {
    let files = [proven(35, at: dayAhead - hour), proven(40, at: dayAhead)]
    var app = Rebuilds(mark: held(30, at: fixedAt - hour, provenAt: fixedAt - hour))
    #expect(try app.pass(files, now: fixedAt).rejected == nil)
    let r = try app.pass(files, now: fixedAt + 30)
    #expect(r.trusted?.sevenDay.usedPercent == 40)
    #expect(r.rejected == nil)
}

/// A lower one, or one from before a re-grant, is an old reading like any other
/// left on disk: nothing newer is being hidden.
@Test func anOldFigureDatedAheadIsNotReported() throws {
    let lower = CaptureSelection.resolve([proven(12, at: dayAhead), proven(35, at: fixedAt - 5)],
                                         against: held(30, at: fixedAt - hour, provenAt: fixedAt - hour),
                                         now: fixedAt)
    #expect(lower.rejected == nil)

    var app = Rebuilds(mark: held(40, at: fixedAt - hour, provenAt: fixedAt - hour))
    for pass in 0..<3 {
        let now = fixedAt + Double(pass) * 30
        #expect(try app.pass([proven(40, at: dayAhead), proven(2, at: fixedAt - 5)], now: now).rejected == nil)
    }
}

// MARK: - What must not change

@Test func withAClockThatIsRightNothingIsTouched() {
    let captures = [clockReading(41, at: fixedAt), proven(40, at: fixedAt - 60), proven(41, at: fixedAt + 60)]
    let mark = held(40, at: fixedAt - 600, provenAt: fixedAt - 600,
                    regrant: .init(startedAt: fixedAt - hour, startPercent: 1))
    #expect(CaptureSelection.resolve(captures, against: mark, now: fixedAt)
            == CaptureSelection.resolve(captures, against: mark))
}

/// A clock far BEHIND makes every true date look ahead. A week's end is
/// Anthropic's time and never more than a week off, so that clock is the wrong
/// one, and the true dates are kept for when it is right.
@Test func aClockFarBehindRefusesNoDates() {
    let captures = [proven(41, at: fixedAt)]
    let mark = held(40, at: fixedAt - 60, provenAt: fixedAt - 60)
    let wrong = fixedAt - 30 * 86_400
    #expect(CaptureSelection.resolve(captures, against: mark, now: wrong)
            == CaptureSelection.resolve(captures, against: mark))
    // Either alone is enough to tell.
    #expect(CaptureSelection.resolve(captures, against: .empty, now: wrong)
            == CaptureSelection.resolve(captures, against: .empty))
    #expect(CaptureSelection.resolve([], against: mark, now: wrong).highWater == mark)
}

/// A clock only hours behind cannot be told from one that is right, so true
/// dates are refused meanwhile. The next reading puts everything back.
@Test func aClockAFewHoursBehindRecoversWithTheNextReading() throws {
    var app = Rebuilds(mark: held(40, at: fixedAt, provenAt: fixedAt))
    _ = try app.pass([proven(40, at: fixedAt)], now: fixedAt - 5 * hour)

    let now = fixedAt + 600
    let r = try app.pass([proven(40, at: fixedAt), proven(41, at: now - 5)], now: now)
    #expect(r.trusted?.sevenDay.usedPercent == 41)
    #expect(r.trustedProvenAt == now - 5)
    #expect(r.regrant == nil)
}

// MARK: - The timers

@Test func aPollStampedAheadDoesNotHoldTheNextOneBack() {
    func shouldPoll(last: TimeInterval) -> Bool {
        PollDecision.shouldPoll(enabled: true, anchorAge: nil,
                                lastPollAt: Date(timeIntervalSince1970: last),
                                consecutiveFailures: 0, interval: 45 * 60,
                                now: Date(timeIntervalSince1970: fixedAt))
    }
    #expect(shouldPoll(last: dayAhead))
    #expect(!shouldPoll(last: fixedAt - 60))
    #expect(!shouldPoll(last: fixedAt + 30))
}

/// The probe is what clears a sign-in warning, so a day without one left the
/// warning up for a day.
@Test func aSignInCheckStampedAheadDoesNotHoldTheNextOneBack() {
    func shouldProbe(last: TimeInterval) -> Bool {
        AuthProbeDecision.shouldProbe(anchorAge: nil, lastProbeAt: Date(timeIntervalSince1970: last),
                                      isBlocked: true, now: Date(timeIntervalSince1970: fixedAt))
    }
    #expect(shouldProbe(last: dayAhead))
    #expect(!shouldProbe(last: fixedAt - 30))
    #expect(!shouldProbe(last: fixedAt + 30))
}

/// A proof dated ahead cleared a real sign-in warning on every rebuild.
@Test func aProofDatedAheadDoesNotClearASignInWarning() {
    let r = CaptureSelection.resolve([proven(40, at: dayAhead)], against: .empty, now: fixedAt)
    #expect(AuthEvidence.fromCaptures(r.candidates.map(\.capture)) == nil)
}

// MARK: - The app's wiring (source text: a tripwire, not proof)

@Test func theAppReadsProofsAndHealsInTheOrderTheRulesNeed() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
    let store = try String(contentsOf: root.appendingPathComponent("Sources/Burnline/UsageStore.swift"),
                           encoding: .utf8).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    // A sign-in proof comes from the settled candidates, never the raw ones.
    #expect(store.contains("AuthEvidence.fromCaptures(resolution.candidates.map(\\.capture))"))
    #expect(!store.contains("AuthEvidence.fromCaptures(dated)"))
    // Whether to heal is asked before the gap fill, its range after.
    let asked = try #require(store.range(of: "let needsHeal = await writer.rangeToHeal(since: healableSince) != nil"))
    let filled = try #require(store.range(of: "try fill.cells(inBuckets: range)"))
    let range = try #require(store.range(of: "let healRange = await writer.rangeToHeal(since: healableSince)"))
    #expect(asked.lowerBound < filled.lowerBound)
    #expect(filled.lowerBound < range.lowerBound)
}
