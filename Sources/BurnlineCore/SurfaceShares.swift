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

        /// The two largest shares, then a count of the rest, or the largest
        /// alone when two would not fit the popover's 248pt plain row.
        ///
        /// 🔴 Fitted by rendered width (`PopoverText.rowWidth`), never by a
        /// count of characters. The names are Anthropic's (`display_name`)
        /// and can change; a character budget let wide letters overflow the
        /// row and cut narrow names that fitted. A leader too wide even alone
        /// is cut, with "…", to the longest that fits.
        /// `theWidestSurfaceRowFitsThePopover`, `longNamesFallBackToTheLeaderAlone`,
        /// `wideNamesAreFittedByWidthNotByCharacters`.
        public let value: String
        /// When, every share, and what the figures are.
        public let tooltip: String
        /// Every share with its whole name, for VoiceOver: the row's value
        /// may cut the leader's name and count the rest.
        /// `voiceOverHearsEveryNameUncut`.
        public let spokenValue: String

        /// The most of a name the row ever tries to keep.
        static let longestCut = 64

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

            func line(_ lead: [String], rest: Int) -> String {
                (lead + (rest > 0 ? ["+\(rest)"] : [])).joined(separator: " · ")
            }
            let pair = line(ranked.prefix(2).map { "\($0.name) \($0.whole)%" }, rest: ranked.count - 2)
            if Self.fits(pair) {
                value = pair
            } else {
                value = Self.longestFitting(ranked[0].name) { name in
                    line(["\(name) \(ranked[0].whole)%"], rest: ranked.count - 1)
                }
            }

            // `en_US_POSIX` and the date in the format, as the extra-usage row
            // does: with the refresh off the split can be days old.
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = timeZone
            formatter.dateFormat = "EEE MMM d, h:mm a"
            let all = ranked.map { "\($0.name) \($0.whole)%" }.joined(separator: ", ")
            spokenValue = all
            tooltip = "As of \(formatter.string(from: breakdown.fetchedAt)). "
                + "Share of this week's use by app, from Anthropic: \(all). "
                + "Burnline's own counts see only Claude Code on this Mac; "
                + "this split is account-wide."
        }

        static func fits(_ value: String) -> Bool {
            PopoverText.rowWidth(label, value) <= PopoverText.plainRowBudget
        }

        /// `name` whole if its row fits, else the longest prefix with "…"
        /// whose row fits (at least one character; no space before the "…").
        static func longestFitting(_ name: String, row: (String) -> String) -> String {
            if fits(row(name)) { return row(name) }
            func cut(_ kept: Int) -> String {
                name.prefix(kept).trimmingCharacters(in: .whitespaces) + "…"
            }
            // Capped: each try measures a line, and a name thousands of
            // characters long cost seconds on the main actor uncut (#9 review).
            var kept = min(name.count - 1, Self.longestCut)
            while kept > 1, !fits(row(cut(kept))) { kept -= 1 }
            return row(cut(kept))
        }
    }
}
