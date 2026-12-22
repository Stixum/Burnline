import Testing
@testable import BurnlineCore

// Settings with Advanced open is 907pt with refresh on. A 1440 × 900 laptop
// has about 875 without the Dock and 800 with it.

@Test func aWindowThatFitsKeepsItsOwnHeight() {
    #expect(WindowFit.contentHeight(ideal: 678, visibleHeight: 970, titleBar: 28) == 678)
    // Exactly full is still a fit: no scrolling for zero points.
    #expect(WindowFit.contentHeight(ideal: 942, visibleHeight: 970, titleBar: 28) == 942)
}

@Test func aWindowTallerThanTheScreenStopsAtTheScreenTitleBarIncluded() {
    #expect(WindowFit.contentHeight(ideal: 879, visibleHeight: 800, titleBar: 28) == 772)
}

@Test func anUnknownScreenDoesNotShrinkTheWindow() {
    #expect(WindowFit.contentHeight(ideal: 879, visibleHeight: nil, titleBar: 28) == 879)
}

@Test func aScreenShorterThanTheTitleBarNeverGivesANegativeHeight() {
    #expect(WindowFit.contentHeight(ideal: 879, visibleHeight: 10, titleBar: 28) == 0)
}

// AppKit coordinates: the origin is the bottom left, and a window grows down.

@Test func aWindowThatGrewPastTheBottomIsRaisedUntilItsBottomShows() {
    #expect(WindowFit.bottomEdge(of: -60, height: 700, visible: 70...870) == 70)
}

@Test func aWindowAlreadyInViewDoesNotMove() {
    #expect(WindowFit.bottomEdge(of: 120, height: 700, visible: 70...870) == 120)
}

@Test func raisingNeverPushesTheTitleBarOffTheTop() {
    // Taller than the screen: the top wins, because the title bar moves it.
    #expect(WindowFit.bottomEdge(of: -300, height: 900, visible: 70...870) == -30)
}
