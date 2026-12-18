import Foundation

extension Snapshot {
    /// The popover's "By app" row: Anthropic's split of this week's use
    /// across its apps (`UsageUtilization.SurfaceBreakdown`).
    ///
    /// **Why it is worth a row.** Burnline's own token counts see only Claude
    /// Code on this Mac, and the weekly figure is account-wide. Until this
    /// split, nothing said how much of the week went to chats on claude.ai,
    /// Cowork, or anything else, so a figure climbing while this Mac was idle
    /// had no visible cause.
    ///
    /// **Shown only when it says something.** One app at 100% (the usual
    /// case for someone who only uses Claude Code) is not a split, so the row
    /// appears only when two or more apps each hold at least 1% of the week.
    public struct SurfaceShares: Equatable, Sendable {
        /// "Share by app" was considered and measured 274pt beside today's
        /// names against the row's 248pt.
        public static let label = "By app"

        /// The two leading names, together, at most this many characters:
        /// "Claude Code" and "Cowork" (17) measure 240pt of the 248pt row.
        /// Past it the row names the leader alone and counts the rest.
        public static let pairNameBudget = 17
        /// A leader's name alone, at most this many characters with its "…".
        /// The names are Anthropic's (`display_name`) and can change.
        public static let soloNameBudget = 20

        /// The two largest shares, then a count of the rest, or the largest
        /// alone when two names would not fit the popover's 248pt plain row.
        /// `theWidestSurfaceRowFitsThePopover`, `longNamesFallBackToTheLeaderAlone`.
        public let value: String
        /// When, every share, and what the figures are.
        public let tooltip: String

        /// Nil when fewer than two shares round to 1% or more.
        public init?(_ breakdown: UsageUtilization.SurfaceBreakdown, timeZone: TimeZone) {
            let shown = breakdown.shares
                .map { (name: $0.name, whole: DisplayValue.whole($0.percent)) }
                .filter { $0.whole >= 1 }
            guard shown.count >= 2 else { return nil }
            // Largest first; Anthropic's own order breaks a tie.
            let ranked = shown.enumerated()
                .sorted { $0.element.whole != $1.element.whole
                    ? $0.element.whole > $1.element.whole
                    : $0.offset < $1.offset }
                .map(\.element)

            let pairFits = ranked[0].name.count + ranked[1].name.count <= Self.pairNameBudget
            let lead = pairFits
                ? ranked.prefix(2).map { "\($0.name) \($0.whole)%" }
                : ["\(Self.capped(ranked[0].name)) \(ranked[0].whole)%"]
            let rest = ranked.count - lead.count
            value = (lead + (rest > 0 ? ["+\(rest)"] : [])).joined(separator: " · ")

            // `en_US_POSIX` and the date in the format, as the extra-usage row
            // does: with the refresh off the split can be days old.
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "EEE MMM d, h:mm a"
            let all = ranked.map { "\($0.name) \($0.whole)%" }.joined(separator: ", ")
            tooltip = "As of \(formatter.string(from: breakdown.fetchedAt)). "
                + "Share of this week's use by app, from Anthropic: \(all). "
                + "Burnline's own counts see only Claude Code on this Mac; "
                + "this split is account-wide."
        }

        static func capped(_ name: String) -> String {
            name.count <= soloNameBudget ? name : name.prefix(soloNameBudget - 1) + "…"
        }
    }
}
