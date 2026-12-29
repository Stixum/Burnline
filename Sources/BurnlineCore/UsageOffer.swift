import Foundation

/// A dated Anthropic offer that makes usage count at a different rate.
///
/// The percentages Anthropic sends already include an offer. The projection
/// does not know one ends: it carries the rate so far to the reset, so in a
/// week the offer ends inside, "At this rate" reads low. Nothing in the usage
/// data names an offer or its end, so the end is written down here.
///
/// A note and not a correction, on purpose: some plans do not get the offer,
/// and nothing here can tell which. That is also why the words start with "if".
public struct UsageOffer: Equatable, Sendable {
    /// As it reads mid-sentence.
    public let name: String
    public let end: Date

    public init(name: String, end: Date) {
        self.name = name
        self.end = end
    }

    /// Usage counted half from 2026-12-21, 11 AM PT, to 2027-01-03, 4 PM PT.
    /// https://support.claude.com/en/articles/19096155-holiday-2026-usage-promotion
    public static let holiday2026 = UsageOffer(name: "holiday 2x usage",
                                               end: Date(timeIntervalSince1970: 1_799_020_800))

    /// The line under the projection row, or `nil` when the rate behind the
    /// projection and the rest of the week count the same way: the offer ends
    /// at or after the reset, or it had ended before `basisStart`.
    func note(basisStart: Date, window: Window, timeZone: TimeZone) -> String? {
        guard basisStart < end, end < window.end else { return nil }
        let when = ResetSchedule.description(of: end, .abbreviated, on: timeZone)
        return window.now < end
            ? "If your plan has it, \(name) ends \(when). After that, this week can land higher than this rate shows."
            : "If your plan had it, \(name) ended \(when). This rate still includes it, so this week can land higher."
    }
}

extension Snapshot {
    /// Set only while there is a projection for it to qualify. The rate is
    /// measured from the re-grant when one is open (`projectionBasis`).
    public var offerNote: String? {
        guard projectedPercent != nil else { return nil }
        return UsageOffer.holiday2026.note(
            basisStart: regrant?.startedAt ?? window.start, window: window,
            timeZone: TimeZone(identifier: clockTimeZoneIdentifier) ?? .current)
    }
}
