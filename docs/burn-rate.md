# Burn rate — design

How CC Status Light turns the plan-usage numbers into *rate* and *projection*,
and how it attributes burn across sessions. Three related features:

1. **Account burn projection** (0.7.0) — "at the current pace, will the session
   window run out before or after it resets?"
2. **Per-chat burn index** (0.7.0) — "which chat is burning the pool hardest right
   now, and how much is off-list?"
3. **Context vs. auto-compaction** (0.8.0) — "how full is this chat's context, how
   soon is the next auto-compaction, and is this chat nearing its practical limit?"

All are **relative / diagnostic** signals. None is an absolute "% of plan per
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

## Feature 3 — Context vs. auto-compaction (`CompactThreshold.swift`)

"How full is this chat's context, and how close to an auto-compaction?" — plus,
honestly, whether the chat is nearing the point where it becomes unusable.

### The threshold is observed, never hardcoded

Claude Code auto-compacts when the context window fills, but the trigger point is
**not** a fixed constant: it's user-configurable (Code prompts to change it) and
differs per model — across real transcripts we've seen the same account compact at
~400k, ~790k and ~1,000,000. So we read the real value out of the transcript:
every `compact_boundary` system line with `trigger: "auto"` carries
`compactMetadata.preTokens`, the exact context size at which Code fired. That IS
the threshold.

`CompactThresholdStore` keeps the **most recent** `preTokens` per model (recency
beats smoothing — the point is to track the current setting, not average over old
ones), persisted to `compact-thresholds.json`. It's shared across sessions keyed
by model, so a brand-new chat borrows the latest threshold seen for its model
until it compacts once itself. A session's *own* most-recent observation always
wins over the borrowed one. `preTokens` and our `contextTokens` (cache-read +
cache-write + input of the last assistant message) are the same unit — verified at
369,786 vs 371,209 on a real boundary — so the ratio is meaningful:
```
context %   = contextTokens / threshold
```

**Self-evidence corrects a stale borrow (0.8.2).** A borrowed threshold can be
wrong for *this* chat — the other chat's auto-compact may be set lower, or the
value predates a Claude Code upgrade or a new model (we saw Opus 5.5 inherit a
week-old 259k while a live chat sailed to 380k+ with auto-compact on and no
compaction). A chat that has reached *N* tokens **without** compacting is direct
proof its real trigger is ≥ *N*, so the threshold is never reported below the
largest context seen since the last boundary (`maxContextSinceBoundary`):
`threshold = max(observed ?? borrowed, maxContextSinceBoundary)`. This keeps the
readout ≤ 100% instead of a confusing "147% · 0 room", and the value snaps to the
exact `preTokens` the moment the chat compacts once itself. While a chat leans on a
borrowed/evidence-raised value (it hasn't compacted yet, `observedThreshold == nil`)
the figure is flagged `thresholdProvisional` and shown with a trailing **`est.`**.

We also read Code's `autoCompactEnabled` (`~/.claude/settings.json`, **read-only**)
to phrase it as "before auto-compact" vs "of the context window" when it's off.

### Time to the next compaction

`TranscriptParser` keeps a short ring of `(timestamp, contextTokens)` **since the
last compaction** (reset at each boundary) and takes its least-squares slope → a
raw context-fill rate (tokens/min). ETA = `(threshold − contextTokens) / fillRate`,
shown only when actively filling (nil when idle, so a quiet session doesn't show a
bogus countdown).

### Compaction headroom — the honest "limit" signal

There is **no fixed cap** on the number of compactions — real chats here have
recompacted 13+ times, each cycle resetting context to a stable ~40–50k baseline
with ~950k of room. So a flat "N compactions left" would be fiction. The genuine
failure mode is different: if a chat's **post-compaction baseline** creeps up
toward the threshold (an un-summarizable preserved segment), the working room per
cycle shrinks until the chat thrashes — which is when you're forced to drop it.

So we track the post-compact baseline (first `contextTokens` after each boundary)
across the last several cycles. `compactionRoom = threshold − latestBaseline` is
shown as *"~950k room/cycle · stable"*. Only when the baseline is **actually
trending up** (least-squares slope > 2% of the threshold per cycle, ≥3 cycles) do
we project *"⚠︎ room shrinking · ~N cycles left"* toward a ~90%-of-threshold
thrash ceiling. Flat or falling baselines — the healthy norm — report *stable*
with no countdown.

Verify headlessly: `CCStatusLight --parse <transcript.jsonl>` (prints
`compactThreshold`, `thresholdProvisional`, `contextPercent`, `contextFillPerMin`,
`etaToNextCompactSec`, `compactionRoom`, `compactionCyclesLeft`) and `--sessions`
(prints `ctx=NN% (compact ~Nm)`).

## Honesty constraints (do not cross)

- **Relative/diagnostic only.** Never render a per-chat figure as "this chat used
  N% of your plan" or a cost — the weighting is a proxy and the desktop pool is
  unobservable. We already removed a transcript-derived cumulative **cost** once
  because it couldn't be reconciled with `/status`; this is the same trap.
- **No new egress or credentials.** Both features ride the existing usage poll and
  the local transcripts. No extra network host, no extra Keychain read.
- **Session-only projection.** Weekly windows move too slowly at the poll cadence
  to project usefully; the burn line is the 5-hour session window only.
