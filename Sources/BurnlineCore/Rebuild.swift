import Foundation

/// One rebuild: the captures on disk, the cache, and the settings, turned into
/// everything the app shows and keeps. Pure. The caller saves and delivers.
///
/// The app and the probe both call this, so the probe cannot disagree with the
/// menu bar, and a field cannot reach one and not the other.
public struct Rebuild: Sendable {
    /// Which reading won, and the high-water mark to save.
    public let resolution: CaptureSelection.Resolution
    public let snapshot: Snapshot
    public let authBlock: AuthBlock?
    /// When a reading was last PROVEN minted: what the poll measures its
    /// anchor's age from. Never `snapshot.liveAge`, which an undated republish
    /// of the same figure keeps at "just now".
    public let pollAnchor: TimeInterval?
    /// The reading as the archive wants it. Nil unless it is Anthropic's own
    /// figure for the window on screen: an extrapolated percentage, or one from
    /// a week that has reset, must never reach a file that cannot be recomputed.
    public let observation: TrackingEntry?

    public static func resolve(candidates: [RateLimitCapture],
                               utilization: UsageUtilization?,
                               highWater: RateLimitHighWater,
                               cache: ScanCache,
                               settings: BurnlineSettings,
                               authBlock: AuthBlock?,
                               isScanning: Bool,
                               now: Date) -> Rebuild {
        let seconds = now.timeIntervalSince1970
        let resolution = CaptureSelection.resolve(candidates, against: highWater, now: seconds)

        // 🔴 Read off the CANDIDATES, never off `resolution.trusted`, which
        // `reconcile` rebuilds without `provenAt`, so a block would never
        // clear. And off the resolution's, never the ones handed in: it has
        // dropped any proof dated ahead of the clock, which would clear a real
        // block on every rebuild.
        var block = authBlock
        if let proof = AuthEvidence.fromCaptures(resolution.candidates.map(\.capture)) {
            block = AuthReducer.reduce(block, proof, now: now)
        }

        let snapshot = SnapshotBuilder.build(
            cache: cache, settings: settings,
            rateLimit: resolution.trusted,
            now: now, isScanning: isScanning,
            rejected: resolution.rejected,
            scopedLimits: utilization?.scopedLimits ?? [],
            regrant: resolution.regrant,
            authBlock: block,
            extraUsage: utilization?.extraUsage,
            reportedWindowStart: utilization?.weeklyWindowStart,
            trustedProvenAt: resolution.trustedProvenAt,
            fiveHourReadAt: resolution.fiveHourReadAt,
            surfaceBreakdown: utilization?.surfaceBreakdown)

        let observation = resolution.trusted.flatMap { capture in
            snapshot.capturedPercent == nil ? nil : TrackingEntry(
                percent: capture.sevenDay.usedPercent,
                at: capture.capturedDate,
                resetsAt: capture.sevenDay.resetsDate)
        }

        return Rebuild(resolution: resolution, snapshot: snapshot, authBlock: block,
                       pollAnchor: resolution.lastProvenAt(now: seconds),
                       observation: observation)
    }
}
