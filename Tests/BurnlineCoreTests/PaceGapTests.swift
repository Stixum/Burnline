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

// MARK: - Model names

@Test func aModelIdReadsAsAName() {
    for (id, name) in [("claude-opus-5-6", "Opus 5.6"), ("claude-fable-5-2", "Fable 5.2"),
                       ("claude-sonnet-5", "Sonnet 5"), ("claude-haiku-4-5-20251001", "Haiku 4.5"),
                       ("claude-opus-4-20250514", "Opus 4"), ("claude-3-5-sonnet-20241022", "Sonnet 3.5")] {
        #expect(ModelName.display(id) == name)
    }
    // Not a shape we know, so not a name we make up.
    for id in ["", "<synthetic>", "mystery-model", "claude", "claude-opus", "claude-opus-5-6[1m]",
               "claude-opus-5-6-fast", "us.anthropic.claude-opus-5-6", "claude-1-opus-2", "claude-5-6"] {
        #expect(ModelName.display(id) == id)
    }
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
