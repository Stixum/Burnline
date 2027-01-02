import Foundation

/// The distance between usage and the pace target, as the app says it.
///
/// It subtracts the two whole figures on screen, not the exact ones. 64.4%
/// against 65.6% shows "64%" and "66%", so the gap beside them has to be 2.
///
/// One vocabulary everywhere: "over pace" has used more than the target,
/// "under pace" less. "Behind pace" meant the first and read as the second.
public struct PaceGap: Equatable, Sendable {
    public enum Side: Equatable, Sendable { case under, on, over }

    /// Positive means over pace, like the `+` in the menu bar's Delta format.
    public let signedPoints: Int

    public init(usedPercent: Double, targetPercent: Double) {
        signedPoints = DisplayValue.whole(usedPercent) - DisplayValue.whole(targetPercent)
    }

    public var points: Int { abs(signedPoints) }

    public var side: Side { signedPoints > 0 ? .over : signedPoints < 0 ? .under : .on }

    /// What follows the number: "points over pace". Empty when on pace, where
    /// there is no number to follow.
    public var unitAndSide: String {
        let unit = DisplayValue.pointsUnit(Double(points))
        switch side {
        case .over: return "\(unit) over pace"
        case .under: return "\(unit) under pace"
        case .on: return ""
        }
    }

    /// "12 points over pace", or "on pace".
    public var phrase: String {
        side == .on ? "on pace" : "\(points) \(unitAndSide)"
    }

    /// The line under the popover's figure. The arrow and the words both say
    /// it, so it never rests on colour alone. The popover asks the snapshot
    /// (`Snapshot.runningLine`), which also knows the forecast.
    var runningLine: String {
        switch side {
        case .over: return "↑ Running hot"
        case .under: return "↓ Running cool"
        case .on: return "→ Right on target"
        }
    }
}

extension Snapshot {
    /// `nil` without a usage figure.
    public func paceGap(_ mode: TargetMode) -> PaceGap? {
        estimatedPercent.map { PaceGap(usedPercent: $0, targetPercent: activeTarget(mode)) }
    }

    /// The line under the popover's figure. "Right on target" above a red
    /// "over limit" row reads as a contradiction, so while that row is red a
    /// gap that rounds to nothing says "Just over target", or "On target, but
    /// going too fast".
    ///
    /// 🔴 The exact figures decide which, because a red row does not mean over
    /// THIS target. The forecast carries the rate so far to the reset. An
    /// end-of-day target is ahead of now, and a re-grant shortens the span the
    /// rate is measured over, so the row can be red with usage at or under the
    /// target on screen. "Just over" would be false there.
    public func runningLine(_ mode: TargetMode) -> String? {
        guard let used = estimatedPercent, let gap = paceGap(mode) else { return nil }
        guard gap.side == .on, projectionIsWarning else { return gap.runningLine }
        return used > activeTarget(mode) ? "→ Just over target" : "→ On target, but going too fast"
    }
}
