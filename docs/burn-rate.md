# Burn rate — design

How CC Status Light turns the plan-usage numbers into *rate* and *projection*,
and how it attributes burn across sessions. Two related features:

1. **Account burn projection** (0.7.0, shipped) — "at the current pace, will the
   session window run out before or after it resets?"
2. **Per-chat burn index** (0.7.0, Stage A done; Stage B designed) — "which chat
   is burning the pool hardest right now, and how much is off-list?"

Both are **relative / diagnostic** signals. Neither is an absolute "% of plan per
chat" or a dollar cost — see *Honesty constraints* below for why that's not
possible from the data we have.

---

## What data we actually have

| Source | Granularity | Carries |
|---|---|---|
| `/api/oauth/usage` (`UsageStore`) | **account-wide**, all surfaces | per-window **percent** + `resets_at` (session 5h, weekly-all, weekly-per-model). **No raw token counts.** |
| JSONL transcripts (`TranscriptParser`) | **per CC session** | per-assistant-message `usage`: `input`, `output` (incl. thinking), `cache_creation`, `cache_read` tokens, with a timestamp. |

Key limits that shape everything:

- The usage endpoint gives **percent, not tokens**, and the percent is the whole
  account pool across **every** surface — Claude Code, desktop, web, mobile.
- Transcripts exist **only for Claude Code sessions**. Desktop/web/mobile burn is
  **invisible** to us.
- There is **no public token→% conversion**, and it's model-weighted (that's why
  per-model weekly bars exist).

---

## Feature 1 — Account burn projection (`BurnRate.swift`)

`BurnRateTracker` keeps a small, persisted history of **session-window** samples
`(timestamp, percent)` at `~/Library/Application Support/CCStatusLight/usage-history.json`,
appended on each successful usage fetch (rides the existing poll; no extra
network/Keychain).

**Recent rate, not window average.** Usage ebbs and flows inside a 5-hour window,
so the rate is a **least-squares slope over a trailing window** (`burnRateWindowMinutes`,
default 30, configurable 15/30/45/60) — older samples are kept only for
reset-segmentation and do **not** drag the rate. A burst shows up fast; going idle
relaxes it just as fast.

**Reset handling (two independent guards):**
- At record time: a percent drop, or a changed `resets_at`, clears the history.
- At compute time: the trailing-window filter ignores samples older than the
  window anyway.

**Projection → `BurnOutlook`:**
```
remaining   = 100 − currentPercent
emptyAt     = now + remaining / recentRate            (recentRate in %/h)
             .measuring   — not enough recent samples yet
             .steady      — recentRate ≈ 0 (idle): won't run out before reset
             .safe        — emptyAt ≥ resetsAt: reaches reset with headroom
             .warning     — emptyAt < resetsAt: hits the cap this far before reset
             .exhausted   — already ≥ 100%
```
Rendered under the session bar in the usage popover (`BurnRateLine`):
`↗ 9%/h · ~36% by reset`, `Steady — lasts past reset`, or
`▲ 34%/h · empty ~14:30 (1h before reset)`. **Readout only** — it never tints the
gauge or fires callbacks.

Headless check: `CCStatusLight --burn [--file <history.json>]`.

---

## Feature 2 — Per-chat burn index

Answers "which chat is the heavy one", plus (Stage B) how much of the account
burn is **not** explained by listed sessions.

### Weighting — why raw tokens are useless

Raw totals are dominated by `cache_read` (e.g. 177k cache-read vs 1.3k output in
one message). We weight each message into **effective tokens** by real relative
cost:

| token type | weight | rationale |
|---|---|---|
| output (incl. thinking) | ×5 | the expensive part |
| cache **write** | ×1.25 | just above input |
| input (fresh) | ×1 | baseline |
| cache **read** | ×0.1 | cheap — but large contexts still accumulate |

This is cost-faithful: in that sample it puts cache-read ≈2.8× output, matching
actual dollar cost — so a big-context session reads as heavy even with modest
output, which is correct. Weights live in `TranscriptParser` (`effWeight*`).

### Stage A — index + share (done)

`TranscriptParser` keeps a per-message ring `(timestamp, effTokens)` (pruned to
~2h) and exposes `recentEffPerMin(window:)` — effective tokens/min over the same
trailing window as Feature 1, or `nil` if the session has been quiet in it.
Surfaced on `SessionDetail.burnPerMin`.

UI (expanded session detail, `SessionDetailView.burnText`): **leads with the
share** of combined live-session burn, rate as supporting detail:
`82% of active · ~98k/min`. Share is computed in `ContentView.burnShare` across
all live sessions. Headless check: `CCStatusLight --sessions` (prints
`burn=<eff/min> (<share>%)`).

### Stage B — off-list residual (done)

Turns the desktop-is-invisible limitation into information. We know the account
`recentRate` (%/h, Feature 1) and the summed listed-session `effPerMin` (fed from
the app via `UsageStore.noteListedBurn`). `OffListCalibrator` (`OffList.swift`)
calibrates a conversion `k` (%/h per eff-tok/min) from the **lower envelope** of
observed `(Σ effPerMin, account %/h)` pairs — the leanest ratios (15th percentile,
not the lone min), so concurrent desktop usage isn't absorbed into `k`:
`account%/h = k·Σeff + offlist%/h ≥ k·Σeff`. Pairs persist to
`offlist-calibration.json`; needs ≥8 before it reports. Then:
```
explained %/h = k × Σ effPerMin(listed)          (clamped ≤ account)
residual  %/h = account %/h − explained          (floored at 0)
              = off-list (desktop / web / other)
```
Shown **inline on the account burn line** as a parenthetical (`BurnRateLine`),
e.g. `↗ 9%/h (4%/h off-list) · ~36% by reset` — the rate is the whole pool, the
parenthetical is the part that isn't the listed sessions — with the full split
(`account = explained + residual`) in its tooltip. Only shown when the residual is
≥ 0.5%/h; hidden otherwise (CC-only use → no residual, which is correct). Verify
headlessly: `--burn --cal-file <pairs.json> --eff <Σeff/min>`. A DEBUG-only
`debugForceOffList` UserDefaults value injects a synthetic residual for visual
testing (never compiled into Release).

**Known limitation:** if desktop is *always* on at some baseline, no sample is
desktop-free, so `k` is slightly high and the residual slightly low. The lower
envelope minimizes this but can't eliminate it — hence the conservative framing.

---

## Honesty constraints (do not cross)

- **Relative/diagnostic only.** Never render a per-chat figure as "this chat used
  N% of your plan" or a cost — the weighting is a proxy and the desktop pool is
  unobservable. We already removed a transcript-derived cumulative **cost** once
  because it couldn't be reconciled with `/status`; this is the same trap.
- **No new egress or credentials.** Both features ride the existing usage poll and
  the local transcripts. No extra network host, no extra Keychain read.
- **Session-only projection.** Weekly windows move too slowly at the poll cadence
  to project usefully; the burn line is the 5-hour session window only.
