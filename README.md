# Burnline

[![Download](https://img.shields.io/badge/download-DMG-7C5CFF)](https://github.com/Stixum/Burnline/releases/latest)
[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-informational)](https://github.com/Stixum/Burnline/releases/latest)
[![Universal](https://img.shields.io/badge/binary-universal-informational)](https://github.com/Stixum/Burnline/releases/latest)
[![MIT](https://img.shields.io/badge/license-MIT-informational)](LICENSE)

A macOS menu bar app that shows where you *should* be in your Claude weekly usage window, next to where you actually are.

```
64/65
```

64% used, 65% of the week gone. One point under pace. Settings can put the delta, the projection or the 5-hour figure there instead.

<img src="docs/images/popover.png" alt="Burnline popover: 15 points under pace, running cool. 48% used across all models, against a target of 63% now and 71% by the end of today. Day 4.4 of 7, resets Friday at 1:00 AM, 76% by the reset at this rate, and 22% of the 5-hour window used" width="300">

- **Violet fill** is what you've spent.
- **Solid marker** is where you should be right now.
- **Translucent band** runs out to the end-of-day target. Spend into it and the day finishes level.

## Why

Your weekly limit resets on a fixed day and time. Seven days is 100%, so each day is about 14.3%, and on day 5 you're roughly 71% through.

The reset is fixed in UTC, so where clocks change it moves an hour on yours: 2:00 AM in summer was 1:00 AM after the autumn change. Burnline reads the real reset from Claude Code and follows it. The day and time you can type in Settings are only a stand-in until the first reading arrives, and they do not move by themselves.

`/usage` gives you the actual number. Nothing gives you the target to judge it against, and neither is visible without stopping what you're doing.

## Install

> ### ⬇️ [Download the latest release](https://github.com/Stixum/Burnline/releases/latest)
>
> Open `Burnline.dmg`, drag Burnline to Applications, launch it. Signed and notarized, so no right-click-to-open dance.
>
> **Universal binary**, Apple silicon and Intel. macOS 14 or later.

Or with Homebrew:

```bash
brew install --cask stixum/tap/burnline
```

Burnline keeps itself up to date: it checks for new versions and offers them in place. Automatic checking can be turned off in Settings. Updates are signed, and one that fails signature verification is refused. Homebrew installs can keep using `brew upgrade --cask burnline` instead.

## What it reads

Local files. No credentials, no telemetry, and no usage data ever leaves your Mac. The only request Burnline makes on its own is an update check against GitHub — no system profile is sent with it (`SUSendProfileInfo` is explicitly false).

| Path | Access | Why |
|---|---|---|
| `~/.claude/projects/**/*.jsonl` | read | Token counts between readings |
| `~/Library/Application Support/Burnline/` | read/write | Its own cache and settings |
| `~/.claude.json` | read | The `cachedUsageUtilization` block, plus your plan tier |
| `~/.claude/settings.json` | read, and write on your click | The status line, backed up first, and how long Claude Code keeps transcripts |

From the transcripts it keeps each response's timestamp, model, token counts, project directory and the working directory Claude Code recorded (that is where project names come from), never the message text. `~/.claude.json` also lists every project path on your machine and your account's email; Burnline keeps nothing from it except the usage block and the plan tier string.

**Unsandboxed, on purpose.** `~/.claude` is a home dotfolder, not a TCC-protected location like Documents. An unsandboxed app reads it with no prompt and no Full Disk Access. Sandboxing would cut off the only data source.

## Setup

Burnline works the moment you launch it. One step keeps the number current.

The setup window opens on first launch. Click **Set up automatically** and it adds this to `~/.claude/settings.json`:

```json
"statusLine": {
  "type": "command",
  "command": "/Applications/Burnline.app/Contents/MacOS/burnline-statusline",
  "refreshInterval": 30
}
```

Claude Code then reports usage after every response in a terminal session. Skip it and the figure goes stale and stays stale.

**Only use the desktop app?** It never runs a status line, so the step above does nothing for you. Turn on [automatic refresh](#automatic-refresh) instead; Burnline offers it in the popover once the figure has gone a day without a reading.

**Already have a status line?** Burnline leaves it alone and shows you the snippet to merge yourself.

**Closed the window?** Settings, under Status line. It also tells you whether the connection is live.

## Where the numbers come from

**The pace half is exact.** Calendar arithmetic. It cannot be wrong.

**The usage half has three sources, and the popover always names the one in play.**

1. **Live.** Anthropic's figure and the real reset time, from whichever is fresher:
   - the [status line](https://code.claude.com/docs/en/statusline), which fires after every response
   - `~/.claude.json`, which also carries the per-model weekly limit
2. **Calibrated.** No reading available, but you've typed `/usage` numbers into **Calibrate** in the popover.
3. **Pace only.** Neither. The clock target on its own, which is still useful.

Between readings it extrapolates from token counts in `~/.claude/projects/**/*.jsonl`. Those see **only Claude Code on this Mac**. Browser sessions, the desktop app, and your other machines are invisible to them.

Every real reading is account-wide and corrects for all of it. Only the forward guess is blind, and past an hour the popover says "Extrapolated" instead of "Live" and the menu bar figure gains a `~`. So does an old 5-hour figure, which is never guessed forward. A reading dies with its window: past the reset it describes a period that no longer exists, so it is discarded.

If the figure stops because **Claude Code is signed out**, the menu bar figure gains a `!` instead of a `~` — an extrapolation that can never correct itself is a stronger statement than one that will — and the popover says so, with a button that opens a Terminal window running `claude auth login`. Burnline never starts a sign-in on its own; you click, or nothing happens.

## Extra usage and API credits

**If you use extra usage, the popover shows what you've spent this month against your cap**, as `Extra usage  $12.40 of $35`. Past an hour old it says so (`· 3h ago`), because the figure only moves when `/usage` runs. It turns amber with a ⚠ at the limit, and goes grey with a ⏸ while Anthropic has paused it and you've left it on (`paused · out of credits`). Turned off, or never set up, there is no row.

**Settings states the API credits your plan includes**: $200 a month on Ultra, $100 on Max, with a link to the Console. That is eligibility, not a balance. The credits live in a Console organization Burnline can't read, and they pay for the API and the Agent SDK, not Claude Code, so they never move the weekly figure.

## Re-grants

**Anthropic sometimes re-grants the weekly limit mid-window, without moving the reset.** Seen 2026-09-01: 51% to 0%, same reset. Burnline used to read a falling figure as a stale session and freeze for days.

It now believes a lower reading when its date is proven later than the one it replaces, by an explicit `fetchedAtMs` or the exact transcript turn that minted it. An inferred date still cannot.

A drop of two points or more opens a new allowance. The **At this rate** row, which projects where the week lands, is measured from it and becomes **Rate since re-grant**. **The pace target does not move**, because the window did not. The popover says **Re-granted**, and the week's row in History reads `Re-granted day 4, opened at 3%`.

**The instant itself is unrecoverable.** It fell between two readings, and the popover dates it to the later one.

## History

Click the chart icon in the popover for past weeks: this week's burn curve laid over the last two, totals week over week (the newest four, with the rest a click away), and where the usage actually went, by project and by model. That last part opens on this week, and you can pick any other.

**The curves toggle between Units and Percent, and the two know different things.** Units are counted from this Mac's transcripts: every retained week, and they never fall, so a re-grant leaves no mark on them. Percent is Anthropic's figure: every machine, but flat wherever nothing reported. A re-grant shows only in Percent. The line breaks rather than plunging, a ring marks the first reading after it, and a band spans the stretch it is known to lie in.

<img src="docs/images/history.png" alt="Burnline History window: the burn curve switched to Percent, with this week's line breaking at a mid-window re-grant and climbing again from zero; below it five completed weeks with unit totals and Anthropic's recorded figures, then usage by project" width="620">

Burnline builds this from the transcripts Claude Code still has, once, on first launch. That takes from a few seconds to a couple of minutes, depending on how many there are. **It keeps them, which matters, because Claude Code deletes its own transcripts after 30 days unless you change that.** From then on it records each week as it closes.

Two honest limits worth knowing:

- **Anthropic's figure is recorded from the day you install this, not before.** Earlier weeks show Burnline's own unit total instead, marked "not recorded" — the real figure for a week that has already closed exists nowhere on your Mac and cannot be reconstructed.
- **Weeks when Burnline wasn't running are drawn as gaps, not as zero usage.** Those are different things and the chart says which.

## Automatic refresh

**"Refresh usage automatically" is off by default.** Turn it on and Burnline asks Claude Code for your usage in a brief background session when the figure goes stale, because otherwise nothing corrects it.

It sends no message; if it has to fall back to `/usage`, Claude Code sends one small Haiku request. Normally it takes a few seconds; the `/usage` fallback takes about half a minute.

**Burnline asks once, and never turns it on itself.** When the figure has gone a day without a reading from Anthropic (or there is none at all and no status line has reported), the popover offers it. "Turn on…" opens Settings and asks you to confirm; "No thanks" is remembered and the offer does not come back. The switch is always in Settings, under General, and once it is off Burnline starts a session only when you click Refresh. Nothing is installed or scheduled outside the app: the refresh only runs while Burnline is running.

If a refresh fails, it tries again after five minutes, then ten, twenty and forty, and then settles back at its normal pace.

Before starting a session, and when the figure is old even with this off, it runs `claude auth status`, which reads no network and spends nothing. It skips the session entirely if there is no usable credential — a signed-out session cannot refresh anything. While that is true the Refresh control is hidden rather than left to spin.

**macOS will ask for folder access the first time, naming Claude Code.** Documents, Downloads, whatever cloud drives you have. That is Claude Code looking at your home directory when it starts, which it does whenever you run it.

**Decline all of them. It still works, and Burnline never wanted them.** Verified on a clean machine with the `/usage` session; the newer usage request has not been tried on one.

The sessions it starts contact Anthropic. Leave the setting off, and unless you click Refresh the only network request left is the update check.

## Notifications

**"Send notifications" is off by default.** Turn it on in Settings and Burnline posts a macOS notification when you go a set number of points over pace, when weekly or 5-hour usage reaches a percentage you pick, or when Anthropic marks a model's own weekly limit as a warning or critical. macOS asks for notification permission the first time you enable it.

Each threshold fires once per allowance and re-arms when a new one starts — at its own reset, or when Anthropic re-grants the weekly limit mid-window. A nudge, not a nag.

## Build from source

```bash
swift test
./build.sh --install
```

`--install` copies to `/Applications`. Plain `./build.sh` just assembles the bundle.

SwiftPM, no Xcode project. Four targets:

- `BurnlineCore`: all the logic, no SwiftUI
- `Burnline`: the app
- `BurnlineProbe`: prints a snapshot from your real transcripts, the fastest way to see what the app sees. Read-only against live data; it runs the archive fill only under `BURNLINE_DATA_DIR` or when `BURNLINE_PROBE_FILL=1` asks for it
- `BurnlineStatusline`: the capture helper that ships inside the bundle

```bash
swift run BurnlineProbe
```

**Running `BurnlineStatusline` writes the live capture file.** Redirect every Burnline data path first; `HOME` does nothing, because the directory resolves through `FileManager`, which ignores it.

```bash
BURNLINE_DATA_DIR=/tmp/burnline-test .build/debug/BurnlineStatusline < payload.json
```

The probe's first line says which directory is in play. `BURNLINE_OPEN_SETTINGS=1`, `BURNLINE_OPEN_HISTORY=1`, `BURNLINE_OPEN_POPOVER=1` and `BURNLINE_OPEN_ONBOARDING=1` open those windows at launch, which is how they get checked from a terminal. `BURNLINE_CLAUDE_DIR` redirects the `~/.claude/settings.json` the onboarding writes, and `BURNLINE_CLAUDE_CONFIG` the `~/.claude.json` the utilization source reads; `BURNLINE_POLL_LOG` names a file the `/usage` poll logs to.

### Where to start reading

Everything funnels through **`SnapshotBuilder`**, which builds the one immutable `Snapshot` every view reads. The app and the probe both go through it, so start there and work outwards.

- `SnapshotBuilder.windowFromReset`: Anthropic's reset instant plus now, into window bounds. A week is exactly 168 hours. `WindowMath` does the same from the typed stand-in schedule, on the wall clock.
- `TranscriptScanner`: walks `~/.claude/projects` incrementally. `ConsumptionModel` weights the result.
- `RateLimitHighWater`: picks which reading to trust when sources disagree, which they routinely do, and decides whether a falling figure is a re-grant or a replay.
- `UsagePoller`: starts the Claude Code session behind a refresh. It and the Sparkle update check are the only routes to the network. Two other things start a process: `ClaudeAuthProbe` runs `claude auth status`, and the sign-in button opens Terminal.

Two rules worth knowing before you change anything:

- **`BurnlineCore` imports no SwiftUI.** The target graph enforces it, not discipline.
- **Views do no arithmetic.** If a number needs computing it belongs in a pure unit with tests.

The reasoning behind the non-obvious decisions lives in comments beside the code. A separate document drifts; a comment two lines up usually doesn't.

## License

MIT. See [LICENSE](LICENSE).
