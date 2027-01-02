import Testing
import Foundation
@testable import BurnlineCore

// "Behind pace" meant "burning too fast" and read as "used too little". One
// vocabulary now: over pace, under pace, on pace.

private func snap(used: Double?, target: Double, fiveHour: FiveHourStatus? = nil,
                  authBlock: AuthBlock? = nil, source: UsageSource = .paceOnly) -> Snapshot {
    let start = Date(timeIntervalSince1970: 0)
    let window = Window(start: start, end: start.addingTimeInterval(604_800),
                        now: start.addingTimeInterval(604_800 * target / 100))
    return Snapshot(window: window, targetPercent: target, estimatedPercent: used,
                    projectedPercent: nil, unitsInWindow: 0, calibrationAge: nil,
                    source: source, isScanning: false, fiveHour: fiveHour, authBlock: authBlock)
}

@Test func theGapIsBetweenTheTwoFiguresOnScreen() {
    // Exactly 1.2 apart, but the popover prints 64% and 66%.
    let gap = PaceGap(usedPercent: 64.4, targetPercent: 65.6)
    #expect(gap.phrase == "2 points under pace")
    #expect(gap.signedPoints == -2)
    #expect(PaceGap(usedPercent: 65.6, targetPercent: 64.4).phrase == "2 points over pace")
    #expect(PaceGap(usedPercent: 66, targetPercent: 65).phrase == "1 point over pace")
}

@Test func twoEqualFiguresAreOnPaceWhicheverSideTheyRoundedFrom() {
    for (used, target) in [(50.3, 50.1), (50.1, 50.3), (50, 50)] {
        let gap = PaceGap(usedPercent: used, targetPercent: target)
        #expect(gap.side == .on)
        #expect(gap.phrase == "on pace")
        #expect(gap.unitAndSide.isEmpty)
        #expect(gap.runningLine == "→ Right on target")
    }
}

@Test func overIsHotAndUnderIsCool() {
    let over = PaceGap(usedPercent: 80, targetPercent: 60)
    #expect(over.side == .over)
    #expect(over.unitAndSide == "points over pace")
    #expect(over.runningLine == "↑ Running hot")
    let under = PaceGap(usedPercent: 40, targetPercent: 60)
    #expect(under.side == .under)
    #expect(under.unitAndSide == "points under pace")
    #expect(under.runningLine == "↓ Running cool")
}

@Test func withNoUsageFigureThereIsNoGap() {
    #expect(snap(used: nil, target: 50).paceGap(.realTime) == nil)
    #expect(snap(used: nil, target: 50).runningLine(.realTime) == nil)
}

// MARK: - "Just over target"

/// Built the way the app builds it, so the forecast is the app's own.
private func built(used: Double, elapsed: Double, regrantAt: Double? = nil,
                   openedAt: Double = 0) -> Snapshot {
    let reset = 1_790_000_000.0
    let now = Date(timeIntervalSince1970: reset - 604_800 * (1 - elapsed))
    let capture = RateLimitCapture(version: 1, capturedAt: now.timeIntervalSince1970,
                                   sevenDay: .init(usedPercent: used, resetsAt: reset), fiveHour: nil)
    let regrant = regrantAt.map {
        RateLimitHighWater.Regrant(startedAt: reset - 604_800 * (1 - $0), startPercent: openedAt)
    }
    return SnapshotBuilder.build(cache: ScanCache(), settings: .default, rateLimit: capture,
                                 now: now, isScanning: false, regrant: regrant)
}

private let rightOn = "→ Right on target"
private let justOver = "→ Just over target"

/// The figures round to the same number and the row below is red.
@Test func aHairOverTargetUnderARedForecastSaysJustOver() throws {
    let s = built(used: 15.45, elapsed: 0.15)
    #expect(s.projectionDescription == "over limit · 103% by reset")
    #expect(s.projectionIsWarning)
    #expect(s.runningLine(.realTime) == justOver)
    // Only that line. The headline, and what the menu bar says and speaks, stay.
    #expect(try #require(s.paceGap(.realTime)).side == .on)
    // The same figures with no reading date: its age is told by the real clock.
    let undated = Snapshot(window: s.window, targetPercent: s.targetPercent,
                           estimatedPercent: s.estimatedPercent, projectedPercent: s.projectedPercent,
                           unitsInWindow: 0, calibrationAge: nil, source: .paceOnly, isScanning: false)
    #expect(undated.runningLine(.realTime) == justOver)
    #expect(MenuBarFormatter.text(for: undated, display: .delta) == "0")
    #expect(MenuBarFormatter.accessibilityLabel(for: undated).hasSuffix("on pace"))
}

/// The same rounded gap, over by a hair, with no red row below it.
@Test func aHairOverTargetWithNoRedRowIsStillRightOnTarget() {
    // Re-granted at 40% on day one, so the rate since then lands well inside.
    let inside = built(used: 60.3, elapsed: 0.6, regrantAt: 0.1, openedAt: 40)
    #expect(inside.targetPercent < 60.1)
    #expect(inside.projectionDescription == "77% by reset")
    #expect(inside.runningLine(.realTime) == rightOn)
    // Over the limit on less than a day of rate is "early", not red.
    let early = built(used: 10.4, elapsed: 0.1)
    #expect(early.projectionDescription == "early · 104% by reset")
    #expect(early.runningLine(.realTime) == rightOn)
}

/// The forecast carries the rate so far to the reset, so it can be red while
/// usage is under tonight's target, or under the target after a re-grant.
/// "Just over" would be false.
@Test func underTargetNeverSaysOverEvenWithARedRow() throws {
    let endOfDay = built(used: 71.38, elapsed: 0.595)
    #expect(abs(endOfDay.activeTarget(.endOfDay) - 71.43) < 0.01)
    #expect(endOfDay.projectionDescription == "over limit · 120% by reset")
    #expect(endOfDay.runningLine(.endOfDay) == rightOn)

    let regranted = built(used: 58.95, elapsed: 0.59, regrantAt: 0.3)
    #expect(regranted.projectionIsWarning)
    #expect(regranted.runningLine(.realTime) == rightOn)
}

@Test func exactlyOnTargetUnderARedRowIsStillRightOnTarget() {
    let target = built(used: 1, elapsed: 0.59, regrantAt: 0.3).targetPercent
    let s = built(used: target, elapsed: 0.59, regrantAt: 0.3)
    #expect(s.estimatedPercent == s.targetPercent)
    #expect(s.projectionIsWarning)
    #expect(s.runningLine(.realTime) == rightOn)
}

/// Across the week, both targets, with and without a re-grant: the words
/// change only when all three things are true.
@Test func justOverIsSaidOnlyWhenItIsTrueAndTheRowIsRed() {
    var said = 0
    for step in 2..<99 {
        let elapsed = Double(step) / 100
        for regrantAt in [nil, 0.1, 0.4] as [Double?] where (regrantAt ?? 0) < elapsed {
            for mode in TargetMode.allCases {
                let target = built(used: 1, elapsed: elapsed, regrantAt: regrantAt).activeTarget(mode)
                for offset in [-3, -0.6, -0.2, 0.2, 0.6, 3] {
                    let s = built(used: target + offset, elapsed: elapsed, regrantAt: regrantAt)
                    guard let gap = s.paceGap(mode), let used = s.estimatedPercent else { continue }
                    let expected = gap.points == 0 && used > s.activeTarget(mode) && s.projectionIsWarning
                    said += expected ? 1 : 0
                    #expect(s.runningLine(mode) == (expected ? justOver : gap.runningLine))
                }
            }
        }
    }
    #expect(said > 100)
}

@Test func thePopoverShowsTheSnapshotsLine() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let popover = try String(contentsOf: root.appendingPathComponent("Sources/Burnline/PopoverView.swift"),
                             encoding: .utf8)
    #expect(popover.contains("Text(snapshot.runningLine(mode)"))
}

/// `+` is over pace. The sign, the popover, the spoken label, and the alert
/// must all say the same thing about one snapshot.
@Test func theMenuBarSignAgreesWithTheWords() {
    let cases: [(Double, Double, String, String)] = [
        (77, 65, "+12", "12 points over pace"), (53, 65, "-12", "12 points under pace"),
        (65.4, 64.6, "0", "on pace"), (64.4, 65.6, "-2", "2 points under pace")]
    for (used, target, sign, words) in cases {
        let s = snap(used: used, target: target)
        #expect(MenuBarFormatter.text(for: s, display: .delta) == sign)
        #expect(s.paceGap(.realTime)?.phrase == words)
        #expect(MenuBarFormatter.accessibilityLabel(for: s).hasSuffix(words))
    }
}

/// The alert still fires on the exact gap. Its text must never print a number
/// below the threshold that fired it.
@Test func anAlertNeverPrintsLessThanItsThreshold() {
    var on = NotificationSettings.default
    on.enabled = true
    for step in 0..<200 {
        let target = 40 + Double(step) * 0.05
        for extra in [0.0, 0.01, 0.4, 0.5, 0.99] {
            let used = target + on.behindPacePoints + extra
            let fired = NotificationDecision.evaluate(
                snapshot: snap(used: used, target: target), settings: on,
                targetMode: .realTime, marks: NotificationMarks()).emissions
            // Float rounding can leave the exact gap a hair under 10.
            guard used - target >= on.behindPacePoints else { continue }
            #expect(fired.map(\.title) == ["Burning too fast"])
            let points = fired.first.flatMap { Int($0.body.prefix { $0.isNumber }) } ?? 0
            #expect(points >= Int(on.behindPacePoints), "\(fired)")
        }
    }
}

/// The alert goes by the exact gap, so rounding never makes it fire early:
/// 9.8 points over can show as "10 points over pace" and is still under 10.
@Test func theAlertWaitsForTheExactThreshold() {
    var on = NotificationSettings.default
    on.enabled = true
    func titles(used: Double) -> [String] {
        NotificationDecision.evaluate(snapshot: snap(used: used, target: 40.4), settings: on,
                                      targetMode: .realTime, marks: NotificationMarks())
            .emissions.map(\.title)
    }
    #expect(on.behindPacePoints == 10)
    #expect(PaceGap(usedPercent: 50.2, targetPercent: 40.4).points == 10)
    #expect(titles(used: 50.2).isEmpty)
    #expect(titles(used: 50.5) == ["Burning too fast"])
}

/// The words changed and the saved names did not: renaming a key would reset
/// everyone's choice, or fire an alert again that already fired.
@Test func theSavedNamesAreUnchanged() throws {
    let settings = try JSONDecoder().decode(NotificationSettings.self, from: Data(
        #"{"enabled":true,"behindPacePoints":25,"weeklyPercent":75,"fiveHourPercent":60}"#.utf8))
    #expect(settings.behindPacePoints == 25)
    let marks = try JSONDecoder().decode(NotificationMarks.self, from: Data(
        #"{"version":\#(NotificationMarks().version),"behindPace":{"resetsAt":100,"threshold":10,"epochStartedAt":5}}"#.utf8))
    #expect(marks.behindPace == NotificationMarks.Mark(resetsAt: 100, threshold: 10, epochStartedAt: 5))
    #expect(NotificationDecision.Signal.behindPace.rawValue == "behind-pace")
}

/// No text a person sees may go back to the old words.
@Test func theOldPaceWordsAreGoneFromTheApp() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    var texts = [try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8)]
    for folder in ["Sources/BurnlineCore", "Sources/Burnline"] {
        let directory = root.appendingPathComponent(folder)
        for file in try FileManager.default.contentsOfDirectory(atPath: directory.path)
        where file.hasSuffix(".swift") {
            let code = try String(contentsOf: directory.appendingPathComponent(file), encoding: .utf8)
            texts += code.split(separator: "\n").map(String.init)
                .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        }
    }
    #expect(texts.count > 1_000)
    for text in texts {
        let lowered = text.lowercased()
        for old in ["behind pace", "ahead of pace", "ahead of or behind"] {
            #expect(!lowered.contains(old), "\(text)")
        }
    }
}

// MARK: - The age of the 5-hour figure

private func five(readAgo: TimeInterval?) -> FiveHourStatus {
    FiveHourStatus(usedPercent: 42, resetsAt: Date().addingTimeInterval(4_200), timeRemaining: 4_200,
                   readAt: readAgo.map { Date().addingTimeInterval(-$0) })
}

@Test func anOldFiveHourFigureIsMarkedAndSaysItsAge() {
    let old = five(readAgo: 3 * 3_600 + 60)
    #expect(old.rowValue == "42% · 1h 10m left · 3h ago")
    // With and without a weekly figure: after a weekly reset there is none.
    for used in [nil, 50.0] {
        let s = snap(used: used, target: 60, fiveHour: old)
        #expect(MenuBarFormatter.text(for: s, display: .fiveHour) == "~42%")
        #expect(MenuBarFormatter.accessibilityLabel(for: s, display: .fiveHour)
            .hasSuffix("5-hour window 42 percent used, 1h 10m left, read 3h ago"))
    }
}

@Test func aFreshOrUndatedFiveHourFigureIsUnmarked() {
    for fresh in [five(readAgo: 120), five(readAgo: nil)] {
        let s = snap(used: 50, target: 60, fiveHour: fresh)
        #expect(fresh.rowValue == "42% · 1h 10m left")
        #expect(MenuBarFormatter.text(for: s, display: .fiveHour) == "42%")
        #expect(!MenuBarFormatter.accessibilityLabel(for: s, display: .fiveHour).contains("read"))
    }
}

@Test func aBlockStillOutranksTheTildeOnTheFiveHourFigure() {
    let s = snap(used: 50, target: 60, fiveHour: five(readAgo: 2 * 3_600),
                 authBlock: AuthBlock(kind: .signedOut, detectedAt: Date()),
                 source: .live(capturedAt: Date().addingTimeInterval(-2 * 3_600)))
    #expect(MenuBarFormatter.text(for: s, display: .fiveHour) == "!42%")
}

@Test func theBuilderDatesTheFiveHourFigureEvenAfterTheWeekReset() throws {
    let now = Date()
    let read = now.addingTimeInterval(-7_200)
    // The week ended an hour ago. The 5-hour window has two hours left.
    let capture = RateLimitCapture(
        version: 1, capturedAt: read.timeIntervalSince1970,
        sevenDay: .init(usedPercent: 90, resetsAt: now.addingTimeInterval(-3_600).timeIntervalSince1970),
        fiveHour: .init(usedPercent: 42, resetsAt: now.addingTimeInterval(7_200).timeIntervalSince1970))
    let s = SnapshotBuilder.build(cache: ScanCache(), settings: .default, rateLimit: capture,
                                  now: now, isScanning: false)
    #expect(s.isPaceOnly)
    let fiveHour = try #require(s.fiveHour)
    #expect(abs(try #require(fiveHour.readAt).timeIntervalSince(read)) < 0.01)
    #expect(MenuBarFormatter.text(for: s, display: .fiveHour) == "~42%")
}

/// The app's own composition: resolve against the mark, then build. `weekly`
/// and `fiveHour` are what the mark holds; every date is hours before now.
private func resolved(weekly: (percent: Double, seen: Double, proven: Double?),
                      fiveHour: (percent: Double, seen: Double, proven: Double?, resetsIn: Double),
                      incoming: (weekly: Double, fiveHour: Double, resetsIn: Double, seen: Double, proven: Double?))
    -> (snapshot: Snapshot, resolution: CaptureSelection.Resolution) {
    let now = Date()
    func ago(_ hours: Double) -> TimeInterval { now.timeIntervalSince1970 - hours * 3_600 }
    let weekReset = ago(-48)
    let mark = RateLimitHighWater(
        sevenDay: .init(resetsAt: weekReset, usedPercent: weekly.percent,
                        capturedAt: ago(weekly.seen), provenAt: weekly.proven.map(ago)),
        fiveHour: .init(resetsAt: ago(-fiveHour.resetsIn), usedPercent: fiveHour.percent,
                        capturedAt: ago(fiveHour.seen), provenAt: fiveHour.proven.map(ago)))
    var capture = RateLimitCapture(
        version: RateLimitCapture.currentVersion, capturedAt: ago(incoming.seen),
        sevenDay: .init(usedPercent: incoming.weekly, resetsAt: weekReset),
        fiveHour: .init(usedPercent: incoming.fiveHour, resetsAt: ago(-incoming.resetsIn)))
    capture.provenAt = incoming.proven.map(ago)
    let resolution = CaptureSelection.resolve([capture], against: mark, now: now.timeIntervalSince1970)
    let snapshot = SnapshotBuilder.build(cache: ScanCache(), settings: .default,
                                         rateLimit: resolution.trusted, now: now, isScanning: false,
                                         trustedProvenAt: resolution.trustedProvenAt,
                                         fiveHourReadAt: resolution.fiveHourReadAt)
    return (snapshot, resolution)
}

/// The weekly figure was last proven three hours ago. An undated reading then
/// repeats it beside a new 5-hour window, which is news and counts from now.
@Test func aNewFiveHourWindowIsFreshBesideAnOldWeeklyProof() throws {
    let s = resolved(weekly: (40, seen: 3, proven: 3), fiveHour: (80, seen: 3, proven: 3, resetsIn: -0.5),
                     incoming: (weekly: 40, fiveHour: 3, resetsIn: 4.5, seen: 0, proven: nil)).snapshot
    let fiveHour = try #require(s.fiveHour)
    #expect(fiveHour.usedPercent == 3)
    #expect(fiveHour.staleAge == nil)
    #expect(MenuBarFormatter.text(for: s, display: .fiveHour) == "3%")
    // The weekly figure keeps its own age.
    #expect(try #require(s.liveAge) > 2.9 * 3_600)
}

/// The other way: a higher weekly figure lands now, undated, beside a 5-hour
/// figure it only repeats. That one was last proven two hours ago.
@Test func anOldFiveHourProofShowsItsAgeBesideAFreshWeeklyFigure() throws {
    let s = resolved(weekly: (40, seen: 2, proven: 2), fiveHour: (22, seen: 2, proven: 2, resetsIn: 2.5),
                     incoming: (weekly: 41, fiveHour: 22, resetsIn: 2.5, seen: 0, proven: nil)).snapshot
    let fiveHour = try #require(s.fiveHour)
    #expect(fiveHour.usedPercent == 22)
    #expect(fiveHour.staleAge == "2h ago")
    #expect(MenuBarFormatter.text(for: s, display: .fiveHour) == "~22%")
    #expect(try #require(s.liveAge) < 60)
}

/// With no proof, a 5-hour figure kept over a lower reading counts from when
/// it was last seen, not from the reading that was refused.
@Test func aKeptFiveHourFigureCountsFromItsOwnLastSighting() throws {
    let s = resolved(weekly: (40, seen: 2, proven: nil), fiveHour: (22, seen: 2, proven: nil, resetsIn: 2.5),
                     incoming: (weekly: 41, fiveHour: 5, resetsIn: 2.5, seen: 0, proven: nil)).snapshot
    #expect(try #require(s.fiveHour).usedPercent == 22)
    #expect(s.fiveHour?.staleAge == "2h ago")
}

/// When nothing on disk is eligible the mark stands in, with both its dates.
@Test func aStandInKeepsEachFiguresOwnAge() throws {
    let now = Date().timeIntervalSince1970
    let mark = RateLimitHighWater(
        sevenDay: .init(resetsAt: now + 172_800, usedPercent: 40, capturedAt: now - 60, provenAt: now - 60),
        fiveHour: .init(resetsAt: now + 7_200, usedPercent: 22, capturedAt: now - 7_300))
    let r = CaptureSelection.resolve([], against: mark, now: now)
    #expect(r.trustedProvenAt == now - 60)
    #expect(r.fiveHourReadAt == now - 7_300)
}

/// The app target's rebuild has no test of its own, so its call is read.
@Test func theAppAndTheProbePassTheFiveHourDate() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    for file in ["Sources/Burnline/UsageStore.swift", "Sources/BurnlineProbe/main.swift"] {
        let code = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        #expect(code.contains("fiveHourReadAt: resolution.fiveHourReadAt,"), "\(file)")
    }
}

// MARK: - Model names

@Test func aModelIdReadsAsAName() {
    for (id, name) in [("claude-opus-5-6", "Opus 5.6"), ("claude-fable-5-2", "Fable 5.2"),
                       ("claude-sonnet-5", "Sonnet 5"), ("claude-haiku-4-5-20251001", "Haiku 4.5"),
                       ("claude-opus-4-20250514", "Opus 4"), ("claude-3-5-sonnet", "Sonnet 3.5"),
                       ("claude-3-5-haiku-20241022", "Haiku 3.5")] {
        #expect(ModelName.display(id) == name)
    }
    // Not a shape we know, so not a name we make up.
    for id in ["", "<synthetic>", "mystery-model", "claude", "claude-opus", "claude-opus-5-6[1m]",
               "claude-opus-5-6-fast", "us.anthropic.claude-opus-5-6", "claude-1-opus-2", "claude-5-6"] {
        #expect(ModelName.display(id) == id)
    }
}

/// Anthropic released two different models under this one name, four months
/// apart, and only the date in the id tells them apart.
@Test func theTwoSonnet35ReleasesAreTwoBars() {
    let june = "claude-3-5-sonnet-20240620", october = "claude-3-5-sonnet-20241022"
    #expect(ModelName.display(june) == "Sonnet 3.5 (Jun)")
    #expect(ModelName.display(october) == "Sonnet 3.5 (Oct)")
    let cells = [june, october].map {
        HistoryRow(bucket: 0, project: "p", model: $0, counts: TokenCounts(input: 100))
    }
    let rows = HistoryQuery.breakdown(cells: cells, by: .model, weights: .default, limit: 10)
    #expect(Set(rows.map(\.label)) == ["Sonnet 3.5 (Jun)", "Sonnet 3.5 (Oct)"])
}

@Test func twoIdsOfOneModelShareABarAndTheTotalIsUnchanged() {
    let ids = ["claude-haiku-4-5", "claude-haiku-4-5-20251001", "claude-opus-5-6", "mystery-model"]
    let cells = ids.map {
        HistoryRow(bucket: 0, project: "p", model: $0,
                   counts: TokenCounts(input: 100, output: 10, cacheWrite: 0, cacheRead: 0))
    }
    let rows = HistoryQuery.breakdown(cells: cells, by: .model, weights: .default, limit: 10)
    #expect(Set(rows.map(\.label)) == ["Haiku 4.5", "Opus 5.6", "mystery-model"])
    let whole = HistoryQuery.breakdown(cells: cells, by: .project, weights: .default, limit: 10)
    let byModel: Double = rows.map(\.units).reduce(0, +)
    #expect(abs(byModel - whole[0].units) < 1e-9)
}
