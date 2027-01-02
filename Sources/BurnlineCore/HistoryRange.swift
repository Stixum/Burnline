import Foundation

/// Which period "Where it went" covers.
///
/// The scoreboard and the breakdown must be pointable at the same window, or
/// their totals reconcile with nothing, so this is one value shared by the
/// range control, the highlighted scoreboard row, and the cells the bars are
/// built from.
///
/// A window is named by its `start`, which a `Picker` tag can hold.
public enum HistoryRange: Hashable, Sendable {
    /// The live window, which has no `WindowRow` until it closes.
    case currentWeek
    case window(start: Date)
    case allCoverage

    /// When the app runs hot, the question is what is burning it now.
    public static let initial = HistoryRange.currentWeek

    /// This range, or "This week" when the week it names is no longer there: a
    /// rebuilt archive can lose one. The picker and the bars both ask here, so
    /// they fall back together.
    public func resolved(in windows: [WindowRow]) -> HistoryRange {
        if case .window(let start) = self, !windows.contains(where: { $0.start == start }) { return .initial }
        return self
    }

    /// The cells the bars are built from. A week is cut by the same bucket rule
    /// as its units in the scoreboard and its curve, so the figures agree.
    public func cells(_ cells: [HistoryRow], windows: [WindowRow],
                      currentStart: Date, currentEnd: Date) -> [HistoryRow] {
        switch resolved(in: windows) {
        case .currentWeek:
            return HistoryQuery.cells(cells, from: currentStart, to: currentEnd)
        case .window(let start):
            return windows.first { $0.start == start }.map { HistoryQuery.cells(cells, in: $0) } ?? []
        case .allCoverage:
            return cells
        }
    }

    /// What stands in for the bars when there are none.
    public var emptyText: String {
        self == .currentWeek ? "Nothing to show yet this week." : "Nothing archived for this period."
    }
}
