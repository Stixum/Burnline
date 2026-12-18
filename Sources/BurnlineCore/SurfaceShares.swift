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
        public static let label = "By app"

        /// The two largest shares, then a count of the rest: the widest
        /// realistic value has to fit the popover's 248pt plain row.
        /// `theWidestSurfaceRowFitsThePopover`.
        public let value: String
        /// Every share, and what the figures are.
        public let tooltip: String

        /// Nil when fewer than two shares round to 1% or more.
        public init?(_ breakdown: UsageUtilization.SurfaceBreakdown) {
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

            let lead = ranked.prefix(2).map { "\($0.name) \($0.whole)%" }
            let rest = ranked.count - lead.count
            value = (lead + (rest > 0 ? ["+\(rest)"] : [])).joined(separator: " · ")

            let all = ranked.map { "\($0.name) \($0.whole)%" }.joined(separator: ", ")
            tooltip = "Share of this week's use by app, from Anthropic: \(all). "
                + "Burnline's own counts see only Claude Code on this Mac; "
                + "this split is account-wide."
        }
    }
}
