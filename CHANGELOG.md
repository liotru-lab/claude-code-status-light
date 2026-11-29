# Changelog

All notable changes to CC Status Light. Format follows
[Keep a Changelog](https://keepachangelog.com/); this project uses
[semantic-ish versioning](https://semver.org/) (minor = features, patch = fixes).

## [0.7.0] — unreleased

### Added
- **Burn-rate projection.** Under the session bar, the usage panel now shows how
  fast you're spending the 5-hour window **right now** and whether — at that pace —
  you'd hit the cap **before or after** it resets (e.g. *"34%/h · empty ~14:30
  (1h before reset)"* or *"steady — lasts past reset"*). The rate is a **recent**
  trailing-window slope (default 30 min, configurable), not the window average, so
  a burst shows up fast and going idle relaxes it just as fast. Readout only — it
  never tints the gauge or fires callbacks. Rides the existing usage refresh; no
  extra network or Keychain access.
- **Per-chat burn index.** Expand a session to see how hard it's burning the
  shared pool right now, as its **share of combined activity** (e.g. *"82% of
  active · ~98k/min"*), from the transcript's own token usage weighted by real
  cost. A compact 🔥 share chip also sits in the row itself, tinted for the
  heavier burners. A relative, diagnostic signal — never a per-chat plan-% or
  cost. See `docs/burn-rate.md`.
- **Off-list usage estimate.** Because the plan pool is shared with the Claude
  desktop/web apps — which this tool can't see — the burn line now shows how much
  of the rate is **off-list**, inline in parentheses: *"9%/h (4%/h off-list)"*. It
  calibrates listed-session burn against the account rate over time and shows the
  remainder; conservative and clearly an estimate, hidden until it has enough data
  and only when the residual is meaningful.

## [0.6.2] — 2026-10-19

### Fixed
- A session that just **finished compacting** its context could keep reading
  **compacting** (yellow light) for up to two minutes before settling. The
  `compact_boundary` marker is written when compaction *completes*, so the session
  is already done by the time it appears — the grace before it settles to idle is
  now 15s instead of 120s, while still covering an auto-compact's resume turn.

## [0.6.1] — 2026-10-19

### Fixed
- A session that **compacted its context** and then went quiet could stay stuck
  reading **working** (yellow light) indefinitely — the "compacting" state never
  settled when no turn followed. A quiet compaction is now treated as finished
  (idle), and `turn_duration` after a compact settles it too.
- A session whose last line was an **async-agent completion notice**
  (`<task-notification>`) could stick reading **"thinking"** after it was actually
  done — these are delivered as a `user` message with a promptId but aren't
  prompts, so they're no longer mistaken for one (same family as the `!`-bash and
  slash-command fix).

## [0.6.0] — 2026-09-02

### Added
- **Plan usage panel.** A footer gauge shows your plan's **session and weekly
  limit bars** — the same numbers as Claude's Settings ▸ Usage (Pro, Max, or
  Team), which nothing local otherwise exposes. Off by default; the gauge doubles
  as the on-switch, with a disclosure of exactly what enabling does before it
  reads anything. It reads your Claude Code login from the keychain (read-only)
  and talks only to `api.anthropic.com`. Background refreshes are silent while the
  token is valid; the keychain is re-read (which can prompt) only when a session
  has been active recently — otherwise it pauses rather than interrupting you.
  Declining the prompt stops it re-asking. Refresh interval and activity window
  are configurable.
- **Session cleanup.** Right-click a row → **Remove from List**, and auto-clean
  idle sessions after a delay (default 1 day; configurable). Working and
  waiting-on-you sessions are never removed, and a hidden session reappears the
  moment it becomes active again.
- **Tabbed Settings** — Callbacks · Sessions · Usage · Updates.

### Fixed
- A session whose last action was an inline `!` bash command (or a slash command)
  could be stuck reading **"thinking"** forever — those terminal echoes are no
  longer mistaken for prompts.

## [0.5.4] — 2026-07-20

### Fixed
- A session stayed **"waiting for you"** (red) after you answered a permission
  prompt, until its next message — now clears as soon as work resumes.

## [0.5.3] — 2026-07-20

### Added
- Detects when the installed hook is **out of date** and offers a one-click
  refresh, so app-and-hook fixes don't silently half-apply.

## [0.5.2] — 2026-07-20

### Fixed
- A session running **background agents** was wrongly shown as idle instead of
  working.

## [0.5.1] — 2026-07-19

### Fixed
- The app didn't relaunch after an in-app update (it swapped correctly but stayed
  closed).

## [0.5.0] — 2026-07-19

### Added
- **In-app update.** "Update Now" downloads the release, **verifies its signature
  and Apple notarization**, then swaps the app and restarts. The install
  one-liner also doubles as a safe updater.

## [0.4.0] — 2026-07-19

### Added
- **Opt-in update check** — asks GitHub whether a newer release exists. Off by
  default; notify-only, no telemetry.

## [0.3.2] — 2026-07-19

### Fixed
- A session stayed in **Attention** after you'd answered its question.

## [0.3.1] — 2026-07-18

### Fixed
- Background (async) subagents were cleared too early, so a session with agents
  still running read as **idle**.

## [0.3.0] — 2026-07-16

### Added
- **Event-driven state** — the list updates within ~0.15s of a hook event instead
  of on a slow poll. Click a row to force an immediate re-parse.

## [0.2.0] — 2026-07-14

### Added
- **Per-session detail** in an expandable row — model, Claude Code version, git
  branch, permission mode, and context-window tokens in use.
- **Account & lifetime-usage panel** in the footer.
- **Callbacks** — run any command when the aggregate state changes (busylight,
  notification, sound, webhook…), edited in Preferences, with a rotating fire log.

## [0.1.3] — 2026-07-14

### Fixed
- Releases reported the wrong version number.

## [0.1.2] — 2026-07-14

### Changed
- Rewrote the README and added a `curl | bash` installer; minimum macOS bumped to
  15 (guarantees `jq`).

### Fixed
- A hook command path containing spaces broke in `settings.json`.

## [0.1.1] — 2026-07-14

### Added
- In-app **"Install Hooks…"** with a hook-installed status indicator.

### Fixed
- Hook uninstall matches by script name; the menu checkmark reflects real status.

## [0.1.0] — 2026-07-14

### Added
- Initial release: a single window of running Claude Code sessions with accurate,
  subagent-aware state from each JSONL transcript, real session names, a live
  activity phrase, and the working directory. Opt-in hooks, About panel, and a
  local notarized-release pipeline.
