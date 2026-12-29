import Foundation
import Observation
import UserNotifications
import BurnlineCore

// `HistoryFillState` is in `BurnlineCore`, next to the two rules it carries:
// which transitions force the History window to re-read the archive, and what
// that window draws for each state. Both are tested there.

/// Decides which of a fill's progress reports are worth a hop to the main actor.
///
/// A full corpus is ~2,470 files. Publishing every one would be ~2,470 hops to
/// move a bar by 0.04% each — and the fill runs off the main actor precisely so
/// the menu bar comes up while it works, so flooding the actor with updates
/// hands back the thing being bought. **The stride is 25 files**: ~100 updates
/// across the measured 20.4 seconds, smooth to the eye and nothing to the actor.
///
/// Files rather than milliseconds, because this fires thousands of times and a
/// file count is already in hand where a clock read would not be.
///
/// The first and last reports pass whatever the stride says. The first is what
/// turns an indeterminate spinner into a real denominator; the last is what
/// proves the range finished, and a bar frozen at 2,450 of 2,470 is exactly the
/// hang this was built to stop showing.
private final class ProgressGate: @unchecked Sendable {
    private static let filesBetweenUpdates = 25

    private let lock = NSLock()
    private var lastPublished = -1

    func admits(_ progress: HistoryFill.Progress) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard progress.filesOpened != lastPublished else { return false }
        guard progress.filesOpened == 0
                || progress.filesOpened == progress.filesTotal
                || progress.filesOpened - lastPublished >= Self.filesBetweenUpdates
        else { return false }
        lastPublished = progress.filesOpened
        return true
    }
}

@MainActor
@Observable
final class UsageStore {
    private(set) var snapshot: Snapshot
    private(set) var isScanning = false

    /// How the launch fill is going. Observed, so a History window can show real
    /// progress for the 20.4 seconds rather than a spinner that reads as a hang.
    private(set) var historyFillState: HistoryFillState = .idle

    /// `HistoryWriter.revision` as last seen, and when it first arrived.
    /// Observed: the History window keys its reload on the revision (through
    /// `historyArchiveKey`) and its "Read at" line on both. Without this an
    /// open window never re-read the archive after the launch fill
    /// (2026-11-26: 41% drawn, 74% on disk).
    private(set) var historyRevision = HistoryReload.Published(revision: 0, changedAt: nil)

    /// The History window's reload inputs beyond its own pickers, built here
    /// and nowhere else so the window cannot leave the revision out.
    var historyArchiveKey: HistoryReload.ArchiveKey {
        HistoryReload.ArchiveKey(fill: historyFillState.reloadPhase,
                                 weights: settings.weights,
                                 archiveRevision: historyRevision.revision)
    }

    /// Written through to disk on every mutation, so SwiftUI bindings in the
    /// settings window persist without any explicit save step.
    @ObservationIgnored private var storedSettings: BurnlineSettings
    var settings: BurnlineSettings {
        get {
            access(keyPath: \.settings)
            return storedSettings
        }
        set {
            // Single choke point for validation, so a hand-edited settings.json
            // is covered as well as the Settings text fields.
            var sanitized = newValue
            sanitized.weights = newValue.weights.sanitized()
            sanitized.notifications = newValue.notifications.sanitized()
            withMutation(keyPath: \.settings) { storedSettings = sanitized }
            try? settingsStore.save(sanitized)
            // Coalesced, not awaited: a SwiftUI binding writes here on every
            // keystroke in a weights field, and a rebuild gathers captures off
            // the main actor. One in flight at a time; the apply step reads
            // `storedSettings` when it lands, so the latest edit always wins.
            scheduleRebuild()
        }
    }

    /// What `~/.claude/settings.json` says about the statusline.
    ///
    /// Deliberately **not** refreshed on the capture timer. It only changes when
    /// the user (or this app) edits that file, so re-parsing someone's JSON
    /// every tick forever would buy nothing — and it would be doing it to drive
    /// an indicator in a window that is usually closed. Refreshed when the
    /// onboarding window appears, and after we write.
    private(set) var wiringState: StatuslineWiring.State = .noSettingsFile
    /// Non-nil when we could not read or write the settings file. Distinct from
    /// a conflict: a conflict is a decision, this is a failure.
    private(set) var wiringError: String?

    /// Whether the configured helper is actually running — `wiringState` only
    /// says the settings name it. Nil until the first capture load, so a view
    /// opened at launch shows the wiring alone rather than a false "no report
    /// yet". Refreshed on every rebuild, so the age advances on its own.
    private(set) var statuslineReport: StatuslineReport?

    @ObservationIgnored private var cache: ScanCache
    @ObservationIgnored private let settingsStore = SettingsStore()
    @ObservationIgnored private let cacheStore = CacheStore()
    /// Gathers and dates every capture candidate, off the main actor.
    @ObservationIgnored private let captureLoader = CaptureLoader()
    /// For pruning only; loading goes through `captureLoader`.
    @ObservationIgnored private let captureDirectory = CaptureDirectory()
    /// For the poll's before/after `fetchedAt` check only; loading goes
    /// through `captureLoader`.
    @ObservationIgnored private let utilizationStore = UtilizationStore()
    /// Supersession for overlapping rebuilds: the timer, a refresh and a
    /// settings edit can all have a load in flight, and a result that arrives
    /// after a later rebuild started is stale and discarded.
    @ObservationIgnored private var rebuildGeneration = 0
    @ObservationIgnored private var scheduledRebuild: Task<Void, Never>?
    @ObservationIgnored private let poller = UsagePoller()
    @ObservationIgnored private var lastPollAt: Date?
    /// Polls in a row that refreshed nothing. Sets the retry floor
    /// (`PollDecision.retryFloor`); reset by any poll that moved the cache.
    @ObservationIgnored private var consecutivePollFailures = 0
    /// When a reading was last PROVEN minted (`Resolution.lastProvenAt`): what
    /// the poll measures its anchor's age from. Never `snapshot.liveAge`, which
    /// an undated republish of the same figure keeps at "just now".
    @ObservationIgnored private var pollAnchor: TimeInterval?
    @ObservationIgnored private let highWaterStore = HighWaterStore()
    @ObservationIgnored private var highWater = HighWaterStore().load()

    @ObservationIgnored private let marksStore = NotificationMarksStore()
    @ObservationIgnored private var notificationMarks = NotificationMarksStore().load()
    @ObservationIgnored private let notifier = Notifier()

    /// Refreshed when Settings appears, and after the toggle changes it — not
    /// on the capture timer; it only changes when the user acts.
    private(set) var notificationAuthorization: UNAuthorizationStatus?

    /// Why the anchor has stopped moving, when Claude Code itself is the reason.
    ///
    /// Held here rather than derived, because the evidence arrives in pieces —
    /// a probe, a poll, a capture — and `AuthReducer` folds them one at a time.
    /// Deliberately NOT persisted: a stale block read off disk at launch would
    /// assert something about credentials nothing has checked this run.
    private(set) var authBlock: AuthBlock?
    @ObservationIgnored private var lastAuthProbeAt: Date?

    /// The archive's sole writer, built once and never replaced. Two paths feed
    /// it — the launch fill and the 60s flush — and the serialization that makes
    /// them safe is a property of this one instance.
    ///
    /// The schedule is a snapshot of the settings at launch. It is only the
    /// fallback for window bounds on a machine that has never seen a capture, so
    /// a mid-session change taking effect at the next launch is a fair trade for
    /// keeping a single writer.
    @ObservationIgnored private let historyWriter: HistoryWriter
    @ObservationIgnored private let historyFill = HistoryFill(rootURL: TranscriptScanner.defaultRoot)
    @ObservationIgnored private var fillTask: Task<Void, Never>?
    /// The live capture as the archive wants it, refreshed on every rebuild.
    /// Nil whenever the capture is not Anthropic's own figure for the window now
    /// on screen.
    @ObservationIgnored private var currentObservation: TrackingEntry?
    /// The last entry handed to the writer. Saves an actor hop and a file read
    /// every 10 seconds forever; `HistoryWriter.observe` stays the authority on
    /// what the archive already holds.
    @ObservationIgnored private var lastObservationSent: TrackingEntry?

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var captureTask: Task<Void, Never>?
    @ObservationIgnored private var timeZoneObserver: NSObjectProtocol?
    @ObservationIgnored private var lastRefresh = Date.distantPast
    @ObservationIgnored private var isRefreshing = false

    /// The transcript scan — the expensive half, 36ms warm and ~6s cold.
    private static let scanInterval: Duration = .seconds(60)
    /// Re-reading the captures. It used to be welded to the scan, so a capture
    /// landing just after a tick sat unread for most of a minute even though
    /// the statusline writes every 30s. The gathering is I/O (`CaptureLoader`)
    /// and runs off the main actor; only the pure selection and build run on it.
    private static let captureInterval: Duration = .seconds(10)
    /// Floor between popover-triggered refreshes.
    private static let manualRefreshFloor: TimeInterval = 5

    init() {
        // Sanitize on load, not just on write: the settings setter is the choke
        // point for mutations, but a hand-edited settings.json (say,
        // `behindPacePoints: 0`) would otherwise be live from launch until the
        // first mutation.
        var loadedSettings = settingsStore.load()
        loadedSettings.weights = loadedSettings.weights.sanitized()
        loadedSettings.notifications = loadedSettings.notifications.sanitized()
        let loadedCache = cacheStore.load()
        storedSettings = loadedSettings
        cache = loadedCache
        historyWriter = HistoryWriter(
            store: HistoryStore(directory: ApplicationSupport.historyDirectory()),
            schedule: loadedSettings.resetSchedule
        )
        // A cold cache means the first scan is a few seconds; say so in the label.
        snapshot = SnapshotBuilder.build(cache: loadedCache, settings: loadedSettings,
                                         now: Date(), isScanning: loadedCache.files.isEmpty)
    }

    func start() {
        guard scanTask == nil else { return }

        notifier.activate()
        refreshNotificationAuthorization()

        startHistoryFill()

        scanTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: UsageStore.scanInterval)
            }
        }

        // Decoupled from the scan on purpose. Pacing the capture read to the
        // cost of the scan was wasting most of a minute of freshness for
        // nothing. It also makes the pace target advance smoothly instead of
        // stepping once a minute. Sleeps first: `refresh()` above already
        // rebuilds at launch.
        captureTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: UsageStore.captureInterval)
                guard !Task.isCancelled else { return }
                await self?.rebuild()
            }
        }

        // `TimeZone.current` is cached for the life of the process until it is
        // reset, and a menu bar app outlives a flight. Without this the reset
        // and midnight stay on the zone the app launched in.
        timeZoneObserver = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            NSTimeZone.resetSystemTimeZone()
            MainActor.assumeIsolated { self?.scheduleRebuild() }
        }
    }

    func stop() {
        scanTask?.cancel()
        scanTask = nil
        captureTask?.cancel()
        captureTask = nil
        fillTask?.cancel()
        fillTask = nil
        timeZoneObserver.map(NotificationCenter.default.removeObserver)
        timeZoneObserver = nil
    }

    // MARK: - History archive

    /// Archives every bucket range the archive does not already hold, back to
    /// one day past Claude Code's 30-day `cleanupPeriodDays` default — far
    /// enough to reach everything that can still exist, without walking further
    /// back on every launch forever.
    ///
    /// ⚠️ **Detached and deliberately never awaited.** Over a full corpus this
    /// is 15–25 seconds of file I/O, and the menu bar has to be live long before
    /// that; nothing in the UI may wait on it.
    ///
    /// It collides with the first flush on the very first launch, because
    /// `start()` kicks `refresh()` immediately. That is expected: `HistoryWriter`
    /// is what serializes the two, and a second guard here would only hide the
    /// case it already handles.
    private func startHistoryFill() {
        let writer = historyWriter
        let fill = historyFill
        fillTask = Task.detached(priority: .utility) { [weak self] in
            let now = Date()
            let horizon = Int(now.addingTimeInterval(-HistoryWriter.fillHorizon).timeIntervalSince1970)
            // A read hint only — it narrows which transcripts get opened. The
            // writer re-decides what is genuinely uncovered at commit, inside
            // the actor, so a range that went stale in between is harmless.
            let uncovered = await writer.currentCoverage()
                .uncovered(from: horizon, through: Int(now.timeIntervalSince1970))

            // Asked BEFORE the fill below commits anything: on a fresh install
            // the archive is empty, so it is marked current here and the fill's
            // own rows — counted by the current parser — are never re-read.
            // Only the answer is used here. The range is taken after the fill.
            let cleanupPeriodDays = ClaudeSettingsFile.cleanupPeriodDays(
                in: try? ClaudeSettingsFile().read())
            let healableSince = HistoryWriter.healableSince(now: now, cleanupPeriodDays: cleanupPeriodDays)
            let needsHeal = await writer.rangeToHeal(since: healableSince) != nil

            var failure: String?

            for range in uncovered {
                // Nothing is published on cancellation. `stop()` is the app
                // going away, so the last state anyone could see is moot.
                guard !Task.isCancelled else { return }

                // Per range, because each range counts its own files. A second
                // range restarts the bar, which is honest — the total genuinely
                // changed — and on the launch this matters for there is one.
                let gate = ProgressGate()
                do {
                    // `inBuckets`, never `from:to:` with the range's bounds:
                    // those are bucket STARTS, so the last bucket would be read
                    // only at its first instant and then claimed whole.
                    let result = try fill.cells(inBuckets: range) { progress in
                        // Synchronous, called from the fill's own thread: it
                        // cannot await the main actor without giving back the
                        // 20 seconds of responsiveness this whole path buys.
                        // So the hop is fire-and-forget, and `publish` is what
                        // copes with the reports arriving out of order.
                        guard gate.admits(progress) else { return }
                        Task { @MainActor in self?.publishFillProgress(progress) }
                    }

                    // The span reaches `now`, which is inside the still-filling
                    // bucket. `HistoryWriter.commit` clamps it — clamping here as
                    // well would drop a bucket the flush is entitled to restate.
                    await writer.commit(payload: .init(fill: result, span: range),
                                        filledBy: "fill", observation: nil)
                } catch {
                    // A range that could not be read claims no coverage: skipping
                    // the commit leaves it uncovered for the next launch to retry,
                    // where claiming a range never written is unrecoverable.
                    // Recorded rather than thrown, so one bad range does not cost
                    // the others — but it must still reach the UI, because a fill
                    // that quietly did less than it said is how a gap goes unseen.
                    failure = error.localizedDescription
                }
            }

            // The one-time heal of cells an older parser counted. After the
            // gap fill, so the History window's progress reads as one more
            // range rather than holding back the weeks that were missing; and
            // inside the same `.filling` state, so the window reloads once, on
            // the healed archive. A failure leaves the archive unmarked and the
            // next launch heals again.
            //
            // The range is asked for again: the fill may have claimed buckets
            // still holding an older parser's row (`neverSmaller`), and those
            // need healing too.
            if needsHeal, !Task.isCancelled,
               let healRange = await writer.rangeToHeal(since: healableSince) {
                let gate = ProgressGate()
                do {
                    let result = try fill.cells(inBuckets: healRange) { progress in
                        guard gate.admits(progress) else { return }
                        Task { @MainActor in self?.publishFillProgress(progress) }
                    }
                    guard !Task.isCancelled else { return }
                    // A refusal is not reported: nothing was lost, and the next
                    // launch tries again once the transcripts can be read.
                    if await writer.heal(result, range: healRange) == .failed {
                        failure = "The archive could not be rewritten. It will be retried at next launch."
                    }
                } catch {
                    failure = error.localizedDescription
                }
            }

            await self?.syncHistoryRevision()
            await self?.finishHistoryFill(failure: failure)
        }
    }

    /// Publishes a progress report, ignoring any that would walk the bar
    /// backwards or reopen a finished fill.
    ///
    /// The reports leave the fill in order and arrive here as unordered
    /// fire-and-forget hops, so the ordering guarantee has to be re-established
    /// on this side. `filesTotal` is part of the comparison because it is fixed
    /// within a range: without it, this would suppress the next range's opening
    /// report for looking like a regression.
    private func publishFillProgress(_ progress: HistoryFill.Progress) {
        if case .complete = historyFillState { return }
        if case .failed = historyFillState { return }
        if case .filling(let current) = historyFillState,
           current.filesTotal == progress.filesTotal,
           current.filesOpened > progress.filesOpened { return }
        historyFillState = .filling(progress)
    }

    /// The terminal state, and the one a UI actually branches on: past this
    /// point an empty archive means empty, not "not yet".
    private func finishHistoryFill(failure: String?) {
        historyFillState = failure.map { .failed($0) } ?? .complete
    }

    /// Publishes the writer's revision after anything that may have written
    /// the archive: the flush, an observation, the fill. The rule (only a
    /// change is published, stamped when it first arrives) is
    /// `HistoryReload.publish`.
    private func syncHistoryRevision() async {
        let revision = await historyWriter.revision
        if let next = HistoryReload.publish(writerRevision: revision, over: historyRevision,
                                            now: Date()) {
            historyRevision = next
        }
    }

    /// The archive's forward path, run after every successful scan.
    ///
    /// Off the main actor throughout: `payload` walks every cell in the cache
    /// and the commit is file I/O. Awaiting it does not block the UI — the main
    /// actor is free while it runs — and it keeps the flush ordered behind the
    /// scan that produced it.
    private func flushHistory(cache: ScanCache, observation: TrackingEntry?, now: Date) async {
        let writer = historyWriter
        await Task.detached(priority: .utility) {
            // Again a read hint, narrowing what the payload has to compute.
            let payload = HistoryArchive.payload(from: cache,
                                                 coverage: await writer.currentCoverage(),
                                                 through: Int(now.timeIntervalSince1970))
            await writer.commit(payload: payload, filledBy: "scan", observation: observation)
        }.value
    }

    /// Called when the popover opens. Debounced so repeated clicks don't rescan.
    func refreshIfStale() {
        guard Date().timeIntervalSince(lastRefresh) > Self.manualRefreshFloor else { return }
        Task { await refresh() }
    }

    func refresh() async {
        // `lastRefresh` isn't set until a scan finishes, so during a cold scan
        // the debounce above lets every popover open start another one. One at a
        // time: a second scan of the same tree would only repeat the work.
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        isScanning = true
        await rebuild()

        let scanner = TranscriptScanner()
        let current = cache
        let now = Date()
        let store = cacheStore

        // ScanCache, TranscriptScanner and CacheStore are all Sendable,
        // so the scan hops off the main actor cleanly with no locking. Persisting
        // goes with it: the cache is a few hundred KB and encoding it has no
        // business on the UI thread.
        let updated = await Task.detached(priority: .utility) {
            guard let scanned = try? scanner.scan(cache: current, now: now) else { return current }
            // Only when something actually moved. The timer fires every 60s
            // whether or not Claude Code ran, and an idle machine would otherwise
            // rewrite the whole cache overnight for no change at all.
            if scanned != current { try? store.save(scanned) }
            return scanned
        }.value

        cache = updated
        lastRefresh = Date()
        isScanning = false
        // If the 10s timer's rebuild started while this one was loading, this
        // one is discarded as superseded and the flush and prune below run
        // against the timer's apply instead — one tick's difference in the
        // observation and the prune cutoff, which is harmless. Impossible
        // while `rebuild()` was synchronous; noted so it is not mistaken for
        // a race when it shows up in a log.
        await rebuild()

        // After the rebuild, so the observation handed to the writer is the one
        // that matches the snapshot now on screen. `now` is the scan's clock,
        // not a fresh one: the cache was built against it, so anything later
        // would claim coverage for buckets this scan never read.
        await flushHistory(cache: updated, observation: currentObservation, now: now)
        await syncHistoryRevision()

        // On the 60s scan path, not the 10s rebuild: this is directory I/O plus
        // deletes. Placed after `rebuild()` so `snapshot.window` is the current
        // one — pruning from inside `rebuild()` would, for one tick after a
        // reset, prune against the previous window and delete the very capture
        // proving the new one had started.
        captureDirectory.prune(before: snapshot.window.start.timeIntervalSince1970)

        // Last, and only when the anchor has actually gone stale. Nothing else
        // on this Mac will move it: an idle session republishes its cached
        // reading forever, and a desktop session never publishes at all.
        // Adaptive: the tighter the pressure on any limit, the more often the
        // anchor is worth 3.5 CPU-seconds and a ~27s process.
        let interval = PollDecision.interval(
            weeklyPercent: snapshot.estimatedPercent,
            fiveHourPercent: snapshot.fiveHour?.usedPercent,
            scopedWeeklyPercent: snapshot.highestScopedPercent,
            projectedPercent: snapshot.projectedPercent,
            ceiling: storedSettings.usageRefreshInterval)

        if PollDecision.shouldPoll(enabled: storedSettings.refreshesUsageAutomatically,
                                   anchorAge: pollAnchor.map { Date().timeIntervalSince1970 - $0 },
                                   lastPollAt: lastPollAt,
                                   consecutiveFailures: consecutivePollFailures,
                                   interval: interval,
                                   now: Date()) {
            lastPollAt = Date()
            await runPollGatheringAuthEvidence()
            // The poll refreshed ~/.claude.json, not our own files.
            await rebuild()
        } else if AuthProbeDecision.shouldProbe(anchorAge: snapshot.liveAge,
                                                lastProbeAt: lastAuthProbeAt,
                                                isBlocked: authBlock != nil,
                                                now: Date()) {
            // ⚠️ Not an `else` for tidiness. `refreshesUsageAutomatically`
            // defaults to **false**, so for most users no poll ever runs — and
            // without this branch a blocked machine would never learn why its
            // figure froze, nor ever discover that it had been fixed.
            await probeAuthorization()
            await rebuild()
        }
    }

    /// Runs a poll and folds what it revealed into `authBlock`.
    ///
    /// ⚠️ **The `fetchedAtMs` diff is only evidence when it MOVED.** The CLI
    /// throttles that write to five minutes, and every non-auth failure —
    /// network, 429, 5xx, timeout — leaves it unmoved too. So an unmoved cache
    /// is not a verdict; it is a reason to ask the adjudicator again, which is
    /// what `discoveredByPoll` marks.
    private func runPollGatheringAuthEvidence() async {
        // 🔴 **`isPolling` is owned HERE, not by `pollNow()` alone.** It drives
        // the Refresh glyph's spinner and its disabled state, and a background
        // poll started from the scan path used to leave it `false`. The glyph
        // therefore looked ready during a poll that was already running: the
        // click passed `pollNow`'s guard, reached `UsagePoller`, and was refused
        // by that type's separate `running` guard — instantly, with no feedback.
        // Reported as "refresh doesn't work"; the log showed five clicks inside
        // one second, every one answered "skipped: already running".
        //
        // ⚠️ Two guards for one condition is the shape of the bug. This one is
        // the user-visible state, so it has to be set wherever a poll actually
        // begins, not only where a person asked for it.
        guard !isPolling else { return }
        isPolling = true
        defer { isPolling = false }

        let before = utilizationStore.load()?.fetchedAt
        let outcome = await poller.poll(cacheStamp: { utilizationStore.load()?.fetchedAt })

        switch outcome {
        case let .skippedSignedOut(kind):
            // The poller's own pre-spawn probe already answered; folding it here
            // saves asking twice for one finding.
            consecutivePollFailures += 1
            lastAuthProbeAt = Date()
            authBlock = AuthReducer.reduce(authBlock, .probe(.blocked(kind), discoveredByPoll: false),
                                           now: Date())

        case .completed:
            if let after = utilizationStore.load()?.fetchedAt, after != before {
                // `poll()` probes before it spawns, so a completed poll has
                // already asked — recording that keeps the standalone trigger
                // from asking again a second later.
                consecutivePollFailures = 0
                lastAuthProbeAt = Date()
                authBlock = AuthReducer.reduce(authBlock, .pollRefreshedCache, now: Date())
            } else {
                consecutivePollFailures += 1
                await probeAuthorization(discoveredByPoll: true)
            }

        case .failed:
            consecutivePollFailures += 1

        case .skippedBusy:
            // Another poll is already running; this one attempted nothing.
            break
        }
    }

    /// Probes because the user is looking, not because a timer fired.
    ///
    /// 🔴 **The design specified this trigger and an earlier revision shipped
    /// without it.** Opening the popover is what a person does immediately after
    /// acting on the banner's own button, and with no probe wired to it the only
    /// route back was a background timer — so the banner went on saying "signed
    /// out" to someone who had just signed in. Reported from a real session.
    ///
    /// Only while blocked: probing on every popover open would spawn a process
    /// for a question already answered.
    func probeAuthorizationIfBlocked() {
        guard authBlock != nil else { return }
        Task { @MainActor in
            await probeAuthorization()
            await rebuild()
        }
    }

    /// The user has gone off to fix it, so drop the floor.
    ///
    /// Pressing the remedy button is a statement that the answer is about to
    /// change. Making them wait out a cadence sized for an idle machine is how
    /// a working fix looks broken.
    func expectAuthorizationChange() {
        lastAuthProbeAt = nil
    }

    /// Asks Claude Code about its credentials and folds the answer in.
    private func probeAuthorization(discoveredByPoll: Bool = false) async {
        lastAuthProbeAt = Date()
        let result = await poller.probeAuthorization()
        authBlock = AuthReducer.reduce(authBlock, .probe(result, discoveredByPoll: discoveredByPoll),
                                       now: Date())
    }

    /// Where `claude` was found, or nil if it wasn't.
    ///
    /// Cached rather than resolved in a view body: it is four `stat` calls, and
    /// it only changes when the user installs or moves Claude Code. Refreshed
    /// when Settings appears.
    private(set) var claudeExecutable: String?

    func refreshClaudeExecutable() {
        claudeExecutable = ClaudeExecutable.resolve()
    }

    // MARK: - The offer to refresh automatically

    /// The popover's offer, when there is one to make. The rule is
    /// `RefreshOffer.resolve`; this only hands it what the store holds.
    var refreshOffer: RefreshOffer? {
        RefreshOffer.resolve(choice: settings.refreshChoice, snapshot: snapshot,
                             helper: statuslineReport,
                             claudeFound: claudeExecutable != nil)
    }

    /// Records a yes or a no to automatic refresh, from wherever it was given:
    /// the Settings switch, its confirmation, or the offer's "No thanks".
    /// Either way the offer is answered and does not come back.
    func chooseAutomaticRefresh(_ on: Bool) {
        var updated = storedSettings
        updated.chooseAutomaticRefresh(on)
        settings = updated
    }

    /// Set by the offer's "Turn on…": Settings shows its confirmation when it
    /// sees this, and clears it. The offer never enables anything itself, so
    /// there is one confirmation and one place the switch lives.
    private(set) var refreshConfirmationRequested = false

    func requestRefreshConfirmation() {
        refreshConfirmationRequested = true
    }

    /// True once per request.
    func takeRefreshConfirmationRequest() -> Bool {
        guard refreshConfirmationRequested else { return false }
        refreshConfirmationRequested = false
        return true
    }

    /// True while a manual check is running, so the button can say so. A poll
    /// takes a few seconds, or roughly half a minute on the `/usage` fallback;
    /// without feedback it looks like nothing happened.
    private(set) var isPolling = false

    /// Refresh the anchor right now, because the user asked.
    ///
    /// Deliberately independent of `refreshesUsageAutomatically`. That setting
    /// governs whether Burnline may start a Claude Code session *on its own
    /// initiative*, which is the part that warrants an up-front confirmation.
    /// Pressing a button labelled "Check now" is the consent, and it gives
    /// people who would rather nothing ran in the background a way to get a
    /// current figure on demand.
    ///
    /// Does nothing if Claude Code cannot be found; the popover hides the button
    /// in that case rather than leaving a control that cannot work.
    func pollNow() async {
        guard !isPolling, ClaudeExecutable.resolve() != nil else { return }
        lastPollAt = Date()
        await runPollGatheringAuthEvidence()
        // The poll refreshes ~/.claude.json, not our own files, so a rebuild is
        // what surfaces it.
        await rebuild()
    }

    // MARK: - Statusline wiring

    /// The capture helper inside *this* bundle.
    ///
    /// Resolved at runtime, never hardcoded: the user may have Burnline
    /// somewhere other than /Applications, and moving it must not silently
    /// break the statusline. `StatuslineWiring.stalePath` is what detects that
    /// afterwards, and it can only work if this is the real current path.
    var helperPath: String {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/MacOS/burnline-statusline")
            .path
    }

    func refreshWiringState() {
        do {
            wiringState = StatuslineWiring.state(
                settings: try ClaudeSettingsFile().read(), helperPath: helperPath
            )
            wiringError = nil
        } catch {
            // A settings.json we cannot parse is the user's to fix, and we must
            // not offer to overwrite it — `.unreadable` is not automatically
            // fixable, same as `.conflict`.
            //
            // 🔴 It is NOT reported as a conflict, which is what it used to be.
            // That kept the automatic button hidden and told the user, in two
            // windows, that they already had somebody else's status line — a
            // claim about the contents of a file nothing had read.
            wiringState = .unreadable
            wiringError = "Could not read ~/.claude/settings.json: \(error.localizedDescription)"
        }
    }

    /// Writes our statusline into `~/.claude/settings.json`.
    ///
    /// Guarded on `isAutomaticallyFixable`, so a foreign statusline is never
    /// overwritten even if a caller asks. `ClaudeSettingsFile` backs the file up
    /// first regardless.
    func configureStatusline() {
        guard wiringState.isAutomaticallyFixable else { return }
        do {
            let file = ClaudeSettingsFile()
            let existing = try file.read() ?? [:]
            try file.write(StatuslineWiring.merged(into: existing, helperPath: helperPath))
            wiringError = nil
        } catch {
            wiringError = "Could not write ~/.claude/settings.json: \(error.localizedDescription)"
        }
        refreshWiringState()
    }

    /// Reconciles the stored launch-at-login flag with what macOS reports.
    ///
    /// The flag is written on the success path of `register()` and nowhere
    /// else, so a user who switches the item off in System Settings leaves the
    /// app believing it is on. Settings reads `SMAppService.mainApp.status` and
    /// hands the verdict here; the rule for what counts as "on" is
    /// `LoginItemRegistration.isOn`, tested in Core.
    func syncLaunchAtLogin(_ registration: LoginItemRegistration) {
        guard storedSettings.launchAtLogin != registration.isOn else { return }
        var updated = storedSettings
        updated.launchAtLogin = registration.isOn
        settings = updated
    }

    /// Marks onboarding as offered. Called once at launch whatever the user
    /// then does — declining is an answer.
    func markOnboardingSeen() {
        guard !storedSettings.hasSeenOnboarding else { return }
        var updated = storedSettings
        updated.hasSeenOnboarding = true
        settings = updated
    }

    /// Records a `/usage` reading as a calibration anchor. Only a fallback now —
    /// a live capture takes precedence over anchors.
    func calibrate(observedPercent: Double) {
        let now = Date()
        // Anchor against the window actually on screen, which may have come
        // from a live capture rather than the configured schedule.
        let window = snapshot.window
        // Raw tokens, not weighted units: the anchor is re-weighted at read
        // time, so a later weight edit cannot rescale the calibration.
        let tokens = cache.tokens(from: window.start, to: window.end)
        var updated = storedSettings
        updated.calibrationAnchors.append(
            CalibrationAnchor(timestamp: now, observedPercent: observedPercent,
                              tokensInWindow: tokens, weights: storedSettings.weights)
        )
        // Prune on write. `validAnchors` only filters what the fit may use, so
        // without this the stored list — and the Settings display — grows forever.
        updated.calibrationAnchors = Calibration.retained(updated.calibrationAnchors, now: now)
        settings = updated
    }

    func removeAnchor(_ anchor: CalibrationAnchor) {
        var updated = storedSettings
        updated.calibrationAnchors.removeAll { $0.id == anchor.id }
        settings = updated
    }

    /// One rebuild at a time per trigger, for callers that cannot await —
    /// the settings setter. A rebuild already scheduled covers the new edit:
    /// `apply` reads `storedSettings` after the load lands.
    private func scheduleRebuild() {
        guard scheduledRebuild == nil else { return }
        scheduledRebuild = Task { [weak self] in
            await self?.rebuild()
            self?.scheduledRebuild = nil
        }
    }

    private func rebuild() async {
        // Re-read every time: the statusline helper rewrites these files from
        // another process whenever Claude Code produces a response. Gathering
        // and dating is I/O and runs on the loader's actor; everything below
        // the await is pure and runs here.
        rebuildGeneration += 1
        let generation = rebuildGeneration
        let loaded = await captureLoader.load()
        // A later rebuild started while this one was loading. Its result is
        // the fresher one and it will apply itself; this one is stale.
        guard generation == rebuildGeneration else { return }
        apply(loaded)
    }

    /// The pure half of a rebuild: reconcile against the high-water mark, build
    /// the snapshot, evaluate notifications, feed the archive's observation.
    ///
    /// Reconcile before trusting. Every open Claude Code session writes the
    /// shared file on its own timer, and an idle one keeps publishing the stale
    /// rate_limits snapshot it started with — so the last writer is routinely
    /// not the freshest.
    private func apply(_ loaded: CaptureLoader.Loaded) {
        statuslineReport = StatuslineReport(lastWrote: loaded.statuslineLastWrote, now: Date())
        let utilization = loaded.utilization
        let dated = loaded.candidates
        // Select, then reconcile, then report — one pure step, in
        // `CaptureSelection.resolve`, because the ORDER of those three is
        // load-bearing and this target has no tests. Selection is what refuses a
        // reading that cannot postdate an open allowance re-grant; doing it
        // after reconciliation leaves the mark already corrupted, and computing
        // the rejection from the selected capture silences the row that explains
        // the disagreement. Both are pinned in `CaptureSelectionTests`.
        //
        // `resolution.rejected` is kept so the popover can say the file was
        // overridden. Silently disagreeing with the user's own terminal status
        // line reads as a broken app rather than as the protection it is.
        // 🔴 Read off the CANDIDATES, never off
        // `resolution.trusted`, which `reconcile` rebuilds without `provenAt`.
        // The obvious version compiles and never clears a block. Pinned by
        // `theTrustedCaptureDoesNotCarryProofWhichIsWhyCandidatesAreRead`.
        // Through the resolution all the same: it has dropped any proof dated
        // ahead of the clock, which would clear a real block every rebuild.
        let now = Date()
        let resolution = CaptureSelection.resolve(dated, against: highWater,
                                                  now: now.timeIntervalSince1970)
        if let proof = AuthEvidence.fromCaptures(resolution.candidates.map(\.capture)) {
            authBlock = AuthReducer.reduce(authBlock, proof, now: now)
        }

        let capture = resolution.trusted
        pollAnchor = resolution.lastProvenAt(now: now.timeIntervalSince1970)
        if resolution.highWater != highWater {
            highWater = resolution.highWater
            try? highWaterStore.save(resolution.highWater)
        }

        // The allowance epoch the mark is in, carried onto the snapshot so every
        // reader gets one answer rather than each recomputing it. Read off the
        // resolution, not the property assigned above, so this cannot silently
        // depend on that assignment having happened. `SnapshotBuilder` drops it
        // if it belongs to a window that has since reset.
        snapshot = SnapshotBuilder.build(cache: cache, settings: storedSettings,
                                         rateLimit: capture,
                                         now: Date(), isScanning: isScanning,
                                         rejected: resolution.rejected,
                                         scopedLimits: utilization?.scopedLimits ?? [],
                                         regrant: resolution.regrant,
                                         authBlock: authBlock,
                                         extraUsage: utilization?.extraUsage,
                                         planCredit: PlanCredit(rateLimitTier: utilization?.rateLimitTier),
                                         reportedWindowStart: utilization?.weeklyWindowStart,
                                         trustedProvenAt: resolution.trustedProvenAt,
                                         fiveHourReadAt: resolution.fiveHourReadAt,
                                         surfaceBreakdown: utilization?.surfaceBreakdown)

        // Before the observation feed's guards: the evaluation must run on
        // every rebuild, and the block below returns early.
        evaluateNotifications()

        // The archive's observation feed. Gated on `capturedPercent` rather than
        // on the capture existing: that is non-nil only when the reading is
        // Anthropic's own figure for the window now on screen, so an
        // extrapolated percentage — or one belonging to a window that has
        // already reset — can never reach a file that cannot be recomputed.
        //
        // `capture` is the high-water-reconciled reading the snapshot was built
        // from, so both halves of the entry come from the same capture.
        guard snapshot.capturedPercent != nil, let capture else {
            currentObservation = nil
            return
        }
        let entry = TrackingEntry(percent: capture.sevenDay.usedPercent,
                                  at: capture.capturedDate,
                                  resetsAt: capture.sevenDay.resetsDate)
        currentObservation = entry

        // Fire and forget. `apply` is @MainActor and runs every 10 seconds
        // plus on every settings mutation — it may never wait on the actor, and
        // it may never write a file itself.
        guard entry != lastObservationSent else { return }
        lastObservationSent = entry
        let writer = historyWriter
        // The revision is read back after the write, so a new reading reaches
        // an open History window within one rebuild rather than at the next
        // 60s flush.
        Task.detached(priority: .utility) { [weak self] in
            await writer.observe(entry)
            await self?.syncHistoryRevision()
        }
    }

    // MARK: - Notifications

    /// The notification evaluation site: every rebuild, so both the 10s loop
    /// and settings edits are covered. All decisions are in
    /// `NotificationDecision`; this only persists marks and hands off I/O.
    private func evaluateNotifications() {
        // Never mint a mark for a notification the system would drop: while
        // authorization is undetermined, denied, or not yet read, skip
        // evaluation entirely — the crossing then fires (late, once) when
        // permission arrives and the next rebuild runs.
        guard notificationAuthorization == .authorized
                || notificationAuthorization == .provisional else {
            // Self-heal the cached status: grant-after-deny in System Settings
            // while the Settings window stays open is otherwise invisible until
            // a relaunch — this re-read lets the next 10s tick see the grant.
            if storedSettings.notifications.enabled {
                refreshNotificationAuthorization()
            }
            return
        }
        let (emissions, updated) = NotificationDecision.evaluate(
            snapshot: snapshot,
            settings: storedSettings.notifications,
            targetMode: storedSettings.targetMode,
            marks: notificationMarks)
        if updated != notificationMarks {
            notificationMarks = updated
            // Fire and forget: rebuild() may never write a file itself. Saves
            // are unordered and can be lost to a quit; both are bounded by the
            // same worst case the marks versioning accepts — one repeated
            // notification at the next launch.
            let store = marksStore
            Task.detached(priority: .utility) { try? store.save(updated) }
        }
        guard !emissions.isEmpty else { return }
        // Residual race: a revocation in System Settings mid-run leaves
        // `notificationAuthorization` stale until the next refresh — bounded by
        // the same one-repeated-or-one-lost-notification worst case the marks
        // already accept.
        notifier.deliver(emissions)
    }

    /// The master-toggle path. Turning it on requests notification permission
    /// if the system has never asked — keyed on `.notDetermined`, not a stored
    /// flag, so resetting permissions re-asks on the next enable.
    func setNotificationsEnabled(_ enabled: Bool) {
        var updated = storedSettings
        updated.notifications.enabled = enabled
        settings = updated
        guard enabled else { return }
        Task {
            await notifier.requestAuthorizationIfNeeded()
            notificationAuthorization = await notifier.authorizationStatus()
        }
    }

    func refreshNotificationAuthorization() {
        Task { notificationAuthorization = await notifier.authorizationStatus() }
    }
}
