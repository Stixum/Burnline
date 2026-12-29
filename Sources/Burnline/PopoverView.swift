import SwiftUI
import BurnlineCore

struct PopoverView: View {
    @Bindable var store: UsageStore
    @Environment(\.openWindow) private var openWindow
    @State private var calibrationInput = ""
    @State private var isCalibrating = false
    /// Why the last figure was refused, shown under the field until the next try.
    @State private var calibrationProblem: CalibrationInput.Problem?

    private var snapshot: Snapshot { store.snapshot }
    private var mode: TargetMode { store.settings.targetMode }

    /// Names the target being compared against, so the number is never ambiguous.
    private var legendTarget: String {
        switch mode {
        case .realTime: return "now \(DisplayValue.whole(snapshot.targetPercent))% · today \(DisplayValue.whole(snapshot.endOfDayPercent))%"
        case .endOfDay: return "today \(DisplayValue.whole(snapshot.endOfDayPercent))% · now \(DisplayValue.whole(snapshot.targetPercent))%"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Weekly window").eyebrow()

            hero

            // Exceptions-only, and mutually exclusive with each other: the
            // scarcity copy offers "a terminal session or Refresh now", and
            // while an auth block stands both are dead. `Snapshot` owns that
            // rule so it can be tested; this only renders the outcome.
            authBanner

            // Names the cause of a frozen figure instead of leaving the user to
            // infer it from an age string — which is what made "stuck at 69%"
            // read as a broken app.
            if let explanation = snapshot.scarcityExplanation {
                Text(explanation)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.warning)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 5)
            }

            // Exceptions-only: a day without a reading, the refresh off, and
            // nobody has said yes or no to it. `RefreshOffer` owns the rule.
            refreshOffer

            UsageBar(estimatedPercent: snapshot.estimatedPercent,
                     targetPercent: snapshot.targetPercent,
                     endOfDayPercent: snapshot.endOfDayPercent,
                     mode: mode)
                .padding(.top, 12)

            legend
            Divider().overlay(Theme.hairline).padding(.vertical, 9)
            rows
            Divider().overlay(Theme.hairline).padding(.vertical, 9)
            footer
        }
        .padding(14)
        .frame(width: Theme.popoverWidth)
        .background(Theme.background)
        .preferredColorScheme(.dark)
        .onAppear {
            store.refreshIfStale()
            store.refreshClaudeExecutable()
            // wiringState starts at .noSettingsFile, so without this a correctly
            // configured user would see a spurious "Set up" until something else
            // refreshed it. One small file read per popover open, not on a timer.
            store.refreshWiringState()
            // Only does anything while blocked — the recovery route for someone
            // who has just used the banner's button. See `probeAuthorizationIfBlocked`.
            store.probeAuthorizationIfBlocked()
        }
    }

    /// Why the figure stopped, when Claude Code itself is the reason.
    ///
    /// The view itself is `AuthBanner`, which takes no store — so it can be put
    /// through `ImageRenderer` in a throwaway target and checked pixel by pixel
    /// without a running app or an awake display. That is the only technique on
    /// this project that has ever proven a *drawing* rejects a defect.
    @ViewBuilder private var authBanner: some View {
        if let block = snapshot.visibleAuthBlock {
            AuthBanner(block: block, anchorAge: snapshot.liveAge) { remedy(block.kind) }
        }
    }

    /// The offer to turn on automatic refresh, for someone whose figure has
    /// gone a day without a reading and who has never been asked.
    ///
    /// "Turn on…" enables nothing: it opens Settings, which shows the same
    /// confirmation its own switch does, and that is where the switch then
    /// lives. "No thanks" is recorded and the offer does not come back.
    @ViewBuilder private var refreshOffer: some View {
        if let offer = store.refreshOffer {
            RefreshOfferBanner(offer: offer) {
                store.requestRefreshConfirmation()
                SettingsWindow.open(using: openWindow)
            } decline: {
                store.chooseAutomaticRefresh(false)
            }
        }
    }

    /// Hands the user a terminal, or the command, and never runs it unasked.
    private func remedy(_ kind: AuthBlock.Kind) {
        // They are about to change the answer; don't make them wait out a
        // cadence sized for an idle machine before we ask again.
        store.expectAuthorizationChange()
        let executable = store.claudeExecutable ?? "claude"
        // Option-click copies instead — the fallback for a machine whose
        // `.command` handler is an editor rather than a terminal.
        guard !NSEvent.modifierFlags.contains(.option) else {
            AuthRemedy.copy(kind, claudeExecutable: executable)
            return
        }
        if !AuthRemedy.open(kind, claudeExecutable: executable) {
            AuthRemedy.copy(kind, claudeExecutable: executable)
        }
    }

    @ViewBuilder private var hero: some View {
        if snapshot.isPaceOnly {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(DisplayValue.whole(snapshot.activeTarget(mode)))%")
                    .font(.system(size: 34, weight: .heavy)).monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                Text("of the window elapsed")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)
            }
            .padding(.top, 8)
            Text(paceOnlyExplanation)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(Theme.textMuted)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            let delta = snapshot.delta(mode) ?? 0
            let under = snapshot.isUnder(mode) ?? true
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(DisplayValue.whole(abs(delta)))")
                    .font(.system(size: 34, weight: .heavy)).monospacedDigit()
                    .foregroundStyle(Theme.textPrimary)
                // The noun agrees with the figure beside it: the hero renders
                // the number at 34pt and the words at 12pt, so it takes the
                // unit alone rather than the whole `DisplayValue.points`
                // string. "ahead of / behind pace" is the app's one vocabulary
                // for this comparison — the menu bar's spoken label, the
                // notification body and the Settings stepper all use it.
                Text("\(DisplayValue.pointsUnit(abs(delta))) \(under ? "ahead of pace" : "behind pace")")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.textMuted)
            }
            .padding(.top, 8)
            // Word + arrow + color. Never color alone.
            Text(under ? "↓ Running cool" : "↑ Running hot")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(under ? Theme.success : Theme.danger)
        }
    }

    /// ⚠️ Branches on the wiring state, because "usage appears after its next
    /// response" is a promise only a configured status line can keep. Without a
    /// status line no response ever produces a figure, and the panel sat there
    /// waiting for something that was never coming.
    private var paceOnlyExplanation: String {
        if snapshot.isScanning { return "Scanning transcripts…" }
        if store.wiringState != .configured {
            return "No usage figure yet. Set up the status line, or run /usage in Claude Code."
        }
        // "in a terminal session": the desktop app's sessions never report, and
        // without those words this promised them a figure that never came.
        return "Waiting for Claude Code. Usage appears after its next response "
            + "in a terminal session."
    }

    private var legend: some View {
        HStack {
            // Names the all-models limit: `Snapshot.usedLegend` (tested).
            Text(snapshot.usedLegend)
            Spacer()
            Text(legendTarget)
        }
        .font(.system(size: 10.5)).monospacedDigit()
        .foregroundStyle(Theme.textMuted)
        // The bar's caption. At 7 it sat almost on the bar's edge while the gap
        // below it was larger — the group read upside down.
        .padding(.top, 10)
    }

    private var rows: some View {
        VStack(spacing: 3) {
            row("Day", String(format: "%.1f of 7", snapshot.window.dayIndex))
            row("Resets", resetDescription)
            row("Time left", snapshot.window.timeLeftDescription)
            // The one row that should change what you do next, so it is allowed
            // to shout when the week is heading past the limit.
            // ⚠️ The label is `snapshot.projectionLabel`, not a literal: this
            // row's denominator is the allowance epoch while the pace figure
            // above it is the window's, and once a re-grant opens those are
            // different spans. The rule lives on `Snapshot` because a view
            // branch is a rule no test can see.
            // The alarm waits for a day of rate: `Snapshot.projectionIsWarning`.
            row(snapshot.projectionLabel, snapshot.projectionDescription,
                tint: snapshot.projectionIsWarning ? Theme.danger : Theme.textSecondary)
            if let note = snapshot.offerNote { OfferNote(text: note) }
            // Only when a live capture carries one — it's absent on plans that
            // don't report a 5-hour limit, and dies with its own window.
            if let fiveHour = snapshot.fiveHour {
                row("5-hour", fiveHour.rowValue)
            }
            // Per-model weekly limit. Only the utilization source reports this —
            // the statusline payload omits it entirely, which is why this was
            // recorded for months as impossible to obtain.
            if let scoped = snapshot.scopedWeekly {
                scopedRow(scoped)
            }
            // Anthropic's split of the week across its apps, only when two or
            // more hold a share. Words and the rule are `Snapshot.SurfaceShares`.
            if let shares = snapshot.surfaceShares {
                row(Snapshot.SurfaceShares.label, shares.value)
                    .help(shares.tooltip)
                    // One element, read with every name whole.
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(Snapshot.SurfaceShares.label)
                    .accessibilityValue(shares.spokenValue)
            }
            // Extra usage, on or paused by Anthropic. Every string and the
            // shape come from `Snapshot.ExtraUsageRow`; this only draws it.
            if let extra = snapshot.extraUsage {
                extraUsageRow(extra)
            }
            // Exceptions-only, and above the rejection row on purpose: a
            // re-grant is the CAUSE of the disagreement the rejection row
            // reports, so it reads cause then consequence.
            if let regrant = snapshot.regrant {
                regrantRow(regrant)
            }
            // Exceptions-only, per the portfolio status-chip standard: absent
            // unless the file actually disagrees with what's on screen.
            if let rejected = snapshot.rejectedReading {
                rejectionRow(rejected)
            }
        }
    }

    /// Explains a disagreement with the user's own terminal status line.
    ///
    /// Another Claude Code session republishing a lower reading is the normal
    /// case, not an error — every open session rewrites the same file on its own
    /// timer, carrying whatever its last API response said. Without this row the
    /// app just quietly shows a different number than the terminal does, which
    /// is what made the 2026-08-11 investigation start from "the app is stuck".
    ///
    /// ⚠️ The reason lives on `RejectedReading.explanation`, not here: since the
    /// allowance can be re-issued inside a window, the stale reading is
    /// sometimes the HIGHER one, and the wording has to follow the direction.
    /// Branching in a view body would put that rule outside the tests.
    ///
    /// Symbol + word + colour. Never colour alone.
    private func rejectionRow(_ rejected: RateLimitHighWater.RejectedReading) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 9))
            // ⚠️ `rejected.rowLabel`, not a literal. `Stale session` was
            // unconditional across three branches, two of which have not
            // checked a date — see `RejectedReading.rowLabel`.
            Text(rejected.rowLabel)
            Spacer()
            Text(rejected.rowValue).monospacedDigit()
        }
        .font(.system(size: 11.5))
        .foregroundStyle(Theme.warning)
        .help(rejected.explanation)
    }

    /// Plain, muted-with-symbol (paused) or amber-with-symbol (at limit or a
    /// raised severity). Paused is not amber: it can stand for weeks, and amber
    /// rows here are exceptions. Symbol + word + colour, never colour alone.
    ///
    /// Geometry is mirrored in `RowWidth` (tests); keep the two in step.
    @ViewBuilder
    private func extraUsageRow(_ extra: Snapshot.ExtraUsageRow) -> some View {
        Group {
            switch extra.style {
            case .plain:
                row(Snapshot.ExtraUsageRow.label, extra.value)
            case .paused:
                symbolRow("pause.circle.fill", Snapshot.ExtraUsageRow.label, extra.value,
                          tint: Theme.textMuted)
            case .warning:
                symbolRow("exclamationmark.triangle.fill", Snapshot.ExtraUsageRow.label,
                          extra.value, tint: Theme.warning)
            }
        }
        .help(extra.tooltip)
    }

    /// The per-model weekly limit, graded by Anthropic: plain, amber with a
    /// symbol (`warning`), or red with a symbol (`critical`). The grade is also
    /// a word in the value, so status is never colour alone. Style, words and
    /// tooltip are `ScopedLimit`'s (tested); this only draws them.
    @ViewBuilder
    private func scopedRow(_ scoped: UsageUtilization.ScopedLimit) -> some View {
        Group {
            switch scoped.rowStyle {
            case .plain:
                row(scoped.rowLabel, scoped.rowValue)
            case .warning:
                symbolRow("exclamationmark.triangle.fill", scoped.rowLabel, scoped.rowValue,
                          tint: Theme.warning)
            case .critical:
                symbolRow("exclamationmark.octagon.fill", scoped.rowLabel, scoped.rowValue,
                          tint: Theme.danger)
            }
        }
        .help(scoped.rowHelp)
    }

    /// The `rejectionRow` shape — 9pt symbol, 5pt gaps — in any tint.
    private func symbolRow(_ symbol: String, _ label: String, _ value: String,
                           tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 9))
            Text(label)
            Spacer()
            Text(value).monospacedDigit()
        }
        .font(.system(size: 11.5))
        .foregroundStyle(tint)
    }

    /// The one thing that can make the figure fall without the window
    /// resetting: Anthropic re-issued the weekly allowance mid-window.
    ///
    /// Without this row the drop has no cause on screen, which is the shape of
    /// the 2026-09-01 incident in reverse — the app was believed broken because
    /// its number disagreed with the terminal and nothing said why.
    ///
    /// Accent violet, not amber: this is notable, not wrong, and the amber
    /// rejection row can sit directly beneath it. Symbol + word + colour, never
    /// colour alone.
    ///
    /// Both strings are `Snapshot.Regrant`'s; this target has no tests, so
    /// nothing is assembled here. ⚠️ The label was `Limits re-granted` and the
    /// value truncated to `Fri 3:06 PM, opened at…` on the real 2026-09-04
    /// re-grant. `RegrantRowTests` now measures label plus widest value against
    /// this row's geometry — keep the two in step if the layout here changes.
    private func regrantRow(_ regrant: Snapshot.Regrant) -> some View {
        HStack(spacing: 5) {
            Image(systemName: "arrow.counterclockwise.circle.fill").font(.system(size: 9))
            Text(Snapshot.Regrant.rowLabel)
            Spacer()
            Text(regrant.rowValue).monospacedDigit()
        }
        .font(.system(size: 11.5))
        .foregroundStyle(Theme.accent)
        .help("Anthropic re-granted the weekly limit inside this window, "
              + "without moving the reset. The rate above is measured from "
              + "there; the pace target still runs from the window's own start.")
    }

    private func row(_ label: String, _ value: String,
                     tint: Color = Theme.textSecondary) -> some View {
        HStack {
            Text(label).foregroundStyle(Theme.textMuted)
            Spacer()
            Text(value).foregroundStyle(tint).monospacedDigit()
        }
        .font(.system(size: 11.5))
    }

    @ViewBuilder private var footer: some View {
        if isCalibrating {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("/usage says").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                    TextField("40", text: $calibrationInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 54)
                        .onSubmit(commitCalibration)
                    Text("%").font(.system(size: 11)).foregroundStyle(Theme.textMuted)
                    Spacer()
                    Button("Save", action: commitCalibration).font(.system(size: 11))
                    Button("Cancel", action: cancelCalibration)
                        .font(.system(size: 11))
                }
                if let calibrationProblem {
                    Text(calibrationProblem.message)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.danger)
                }
            }
        } else {
            // The label and the controls are two groups with one flexible gap.
            // As a single row with 12pt between every item and a default
            // spacer, the label could never come closer than 32pt to the first
            // control, and "Extrapolated · 3d ago" truncated to "Extrapolated ·
            // 3…": the age cut off in exactly the state that is about the age.
            // The controls keep their size whatever happens; the label is the
            // part that gives (see `sourceLabel`).
            HStack(spacing: 0) {
                sourceLabel
                Spacer(minLength: 6)
                footerControls.fixedSize()
            }
        }
    }

    private var footerControls: some View {
        HStack(spacing: 12) {
            // Only when the status line is not wired. This is where a user
            // notices the figure has stopped moving, so it is where the
            // remedy belongs — but it must not add a row in the normal case,
            // which is already a dense 300pt panel.
            if store.wiringState != .configured {
                Button("Set up") { OnboardingWindow.open(using: openWindow) }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
            checkNowButton
            historyButton
            Button("Settings") { SettingsWindow.open(using: openWindow) }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textMuted)
                .keyboardShortcut(",")
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.plain).font(.system(size: 11))
                .foregroundStyle(Theme.textMuted)
                .keyboardShortcut("q")
        }
    }

    /// Says plainly where the number came from — exact, estimated, or absent.
    ///
    /// A capture that has aged past the threshold is no longer a reading, it is
    /// an hour or more of extrapolation from local tokens alone. Word and colour
    /// both change; never colour alone.
    @ViewBuilder private var sourceLabel: some View {
        switch snapshot.source {
        case .live:
            let stale = CaptureAge.isStale(snapshot.liveAge)
            HStack(spacing: 4) {
                Circle().fill(stale ? Theme.warning : Theme.success).frame(width: 5, height: 5)
                // The words are `CaptureAge.sourceLabel`, so an old figure
                // cannot be worded as a current one here. Whole, or else the
                // age alone: never the age cut off. The tight case is an
                // unwired status line, where "Set up" joins the controls; the
                // dot keeps its colour and the amber line above keeps the words.
                ViewThatFits(in: .horizontal) {
                    Text(CaptureAge.sourceLabel(snapshot.liveAge))
                    Text(CaptureAge.description(snapshot.liveAge))
                }
                .lineLimit(1)
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(stale ? Theme.warning : Theme.success)
            // The stale branch does not repeat the amber row directly above
            // it, which already names the cause and the elapsed time.
            .help(stale
                  ? "Carried forward from local token counts, which see only this Mac."
                  : "Exact figure from Claude Code, carried forward by local token counts. They see only this Mac.")
        case .calibrated, .paceOnly:
            Button(calibrationLabel) { isCalibrating = true }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(snapshot.isCalibrationStale ? Theme.danger : Theme.accent)
        }
    }

    /// Manual refresh, for people who want a current number without leaving
    /// anything running in the background.
    ///
    /// Hidden rather than disabled when Claude Code is missing: a permanently
    /// dead control in a 300pt panel is worse than no control, and Settings
    /// already explains why it could not be found.
    @ViewBuilder private var checkNowButton: some View {
        // ⚠️ Hidden while blocked as well as while `claude` is missing, and for
        // the same reason the comment above gives: `ClaudeAuthStatus.blocksPolling`
        // gates every poll in that state, so the glyph could only ever spin and
        // refresh nothing. The banner's own button takes over the job.
        if store.claudeExecutable != nil, !snapshot.isAuthBlocked {
            // A glyph, not a label. "Check now" as text cost ~70pt in a 300pt
            // footer that already carries the source label, Settings and Quit,
            // and it pushed both itself and "Live · 5m ago" into truncation.
            // A refresh arrow beside a timestamp is the conventional form and
            // costs ~16pt.
            // ⚠️ The same accent arrow while polling, turning: never a
            // `ProgressView` (it ignores the tint) and never `.disabled` (that
            // dims the glyph). Both together drew a 2.19:1 grey "sparkle"
            // (2026-12-07). A click mid-poll is refused by `pollNow`'s own
            // `isPolling` guard. `theRefreshGlyphIsNeverASpinnerOrDimmedWhilePolling`.
            Button {
                Task { await store.pollNow() }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11, weight: .semibold))
                    .turning(store.isPolling)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
            // A glyph button has no text to derive an accessible name from, so
            // the name is stated. The History button beside it already does.
            .accessibilityLabel("Refresh now")
            .accessibilityValue(store.isPolling ? "Refreshing" : "")
            .help("Refresh now: asks Claude Code for your usage in a brief "
                  + "background session. Usually a few seconds.")
        }
    }

    /// The way into the History window.
    ///
    /// A glyph rather than the word, for the reason `checkNowButton` already
    /// records: this footer is 272pt wide and already carries the source label,
    /// a refresh control, Settings and Quit. "History" as text costs ~40pt and
    /// pushes "Extrapolated · 2h ago" into truncation, which is the one string
    /// here that must stay readable. The tooltip and the accessibility label
    /// carry the word.
    private var historyButton: some View {
        Button { HistoryWindow.open(using: openWindow) } label: {
            Image(systemName: "chart.bar.xaxis")
                .font(.system(size: 11, weight: .semibold))
        }
        .buttonStyle(.plain)
        .foregroundStyle(Theme.textMuted)
        .accessibilityLabel("Usage history")
        .help("Usage history: past weeks, burn curves, and where it went.")
    }

    private var calibrationLabel: String {
        guard let age = snapshot.calibrationAge else { return "Calibrate" }
        let days = DisplayValue.seconds(age) / 86_400
        return days < 1 ? "Calibrated today" : "Calibrated \(days)d ago"
    }

    private var resetDescription: String {
        snapshot.resetDescription(.abbreviated)
    }

    /// A refused figure keeps the field open and says why; it used to close
    /// the field with nothing saved. The rule is `CalibrationInput`.
    private func commitCalibration() {
        switch CalibrationInput.parse(calibrationInput) {
        case .success(let value):
            store.calibrate(observedPercent: value)
            cancelCalibration()
        case .failure(let problem):
            calibrationProblem = problem
        }
    }

    private func cancelCalibration() {
        calibrationInput = ""
        calibrationProblem = nil
        isCalibrating = false
    }
}

private extension View {
    /// Turns the refresh arrow while a poll runs. macOS 14 has no rotate
    /// effect, so there the arrow stays still: still accent, still readable.
    @ViewBuilder
    func turning(_ isActive: Bool) -> some View {
        if #available(macOS 15.0, *) {
            self.symbolEffect(.rotate, options: .repeating, isActive: isActive)
        } else {
            self
        }
    }
}
