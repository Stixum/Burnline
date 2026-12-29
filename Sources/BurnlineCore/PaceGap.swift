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
    /// it, so it never rests on colour alone.
    public var runningLine: String {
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
}
