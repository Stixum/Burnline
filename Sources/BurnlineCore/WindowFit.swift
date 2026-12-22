/// Keeps a window that sizes to its content on the screen it is on.
public enum WindowFit {
    /// The height the content gets: its own, or what is left of the screen
    /// under the title bar, and then the content scrolls.
    public static func contentHeight(ideal: Double, visibleHeight: Double?, titleBar: Double) -> Double {
        guard let visibleHeight else { return ideal }
        return min(ideal, max(visibleHeight - titleBar, 0))
    }

    /// Where a window's bottom edge belongs after it grew, in AppKit's
    /// coordinates (up is positive). A window grows downward from its title
    /// bar, so one that fits the screen can still end up partly below it.
    /// The title bar wins over the bottom, because it is what moves a window.
    public static func bottomEdge(of bottom: Double, height: Double,
                                  visible: ClosedRange<Double>) -> Double {
        min(max(bottom, visible.lowerBound), visible.upperBound - height)
    }
}
