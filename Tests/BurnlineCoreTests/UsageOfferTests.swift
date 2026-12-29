import Testing
import Foundation
@testable import BurnlineCore

// Every date here is fixed, and so is `now`: nothing reads the clock.

private let hour: TimeInterval = 3_600
private let week: TimeInterval = 7 * 86_400
private let offerEnd = UsageOffer.holiday2026.end

/// A week starting `startsBefore` ahead of the offer's end, seen `at` seconds
/// after that end (negative for before).
private func snapshot(startsBefore: TimeInterval, at offset: TimeInterval,
                      projected: Double? = 40, regrantAt: TimeInterval? = nil,
                      zone: String = "America/Chicago") -> Snapshot {
    let start = offerEnd.addingTimeInterval(-startsBefore)
    let window = Window(start: start, end: start.addingTimeInterval(week),
                        now: offerEnd.addingTimeInterval(offset))
    let regrant = regrantAt.map {
        Snapshot.Regrant(startedAt: offerEnd.addingTimeInterval($0), startPercent: 0)
    }
    return Snapshot(window: window, targetPercent: 25, estimatedPercent: 10,
                    projectedPercent: projected, unitsInWindow: 0, calibrationAge: nil,
                    isScanning: false, clockTimeZoneIdentifier: zone, regrant: regrant)
}

/// The page says January 3, 2027, 4 PM Pacific.
@Test func theHolidayOfferEndsWhenAnthropicSaysItDoes() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
    let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: offerEnd)
    #expect(parts == DateComponents(year: 2027, month: 1, day: 3, hour: 16, minute: 0, second: 0))
}

@Test func aWeekTheOfferEndsInsideSaysSoBeforeAndAfter() {
    #expect(snapshot(startsBefore: 65 * hour, at: -23 * hour).offerNote
        == "If your plan has it, holiday 2x usage ends Sun 6:00 PM. "
        + "After that, this week can land higher than this rate shows.")
    #expect(snapshot(startsBefore: 65 * hour, at: hour).offerNote
        == "If your plan had it, holiday 2x usage ended Sun 6:00 PM. "
        + "This rate still includes it, so this week can land higher.")
}

/// The instant itself is already the normal rate.
@Test func theWordsChangeAtTheInstantTheOfferEnds() throws {
    let before = try #require(snapshot(startsBefore: 65 * hour, at: -1).offerNote)
    let atEnd = try #require(snapshot(startsBefore: 65 * hour, at: 0).offerNote)
    #expect(before.contains("ends Sun"))
    #expect(atEnd.contains("ended Sun"))
}

@Test func theOfferEndIsReadOnTheUsersClock() throws {
    let note = try #require(snapshot(startsBefore: 65 * hour, at: -hour, zone: "Europe/London").offerNote)
    #expect(note.contains("ends Mon 12:00 AM"))
}

/// A week wholly at one rate projects correctly, so there is nothing to say.
@Test func aWeekWhollyInsideOrWhollyAfterTheOfferSaysNothing() {
    // Resets before the end, and exactly at it.
    #expect(snapshot(startsBefore: week + hour, at: -2 * hour).offerNote == nil)
    #expect(snapshot(startsBefore: week, at: -hour).offerNote == nil)
    // Starts exactly at the end, and after it.
    #expect(snapshot(startsBefore: 0, at: hour).offerNote == nil)
    #expect(snapshot(startsBefore: -hour, at: 2 * hour).offerNote == nil)
}

/// The rate is measured from the re-grant, so one opened after the offer
/// ended holds no offer usage, and one opened before it still does.
@Test func aRegrantAfterTheOfferEndedNeedsNoNote() {
    #expect(snapshot(startsBefore: 65 * hour, at: 30 * hour, regrantAt: 2 * hour).offerNote == nil)
    #expect(snapshot(startsBefore: 65 * hour, at: 30 * hour, regrantAt: -2 * hour).offerNote != nil)
}

@Test func withoutAProjectionThereIsNothingToQualify() {
    #expect(snapshot(startsBefore: 65 * hour, at: -hour, projected: nil).offerNote == nil)
}

/// A source pin, because a missing row fails nothing else.
@Test func thePopoverDrawsTheOfferNoteUnderTheProjection() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let popover = try String(contentsOf: root.appendingPathComponent("Sources/Burnline/PopoverView.swift"),
                             encoding: .utf8)
        .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    #expect(popover.contains("Theme.danger : Theme.textSecondary) if let note = snapshot.offerNote { OfferNote(text: note) }"))
}
