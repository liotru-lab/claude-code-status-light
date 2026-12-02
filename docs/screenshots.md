# Reproducing the README screenshots

Everything needed to regenerate the `docs/*.png` images. The main-window shot
**must** use staged synthetic data — never real project names, paths, or your
email (see the screenshot-privacy rule).

## The images

| File | Shows | Staging? | Build |
|---|---|---|---|
| `docs/screenshot.png` | Main window: sessions in varied states + 🔥 burn chips + context-fill % | **Yes** (synthetic sessions) | any |
| `docs/usage.png` | Plan-usage popover: session/weekly bars + burn line + off-list | No (real usage %s aren't sensitive) | **Debug** (for the off-list parenthetical) |
| `docs/settings-usage.png` | Settings ▸ Usage tab (incl. the Burn-rate window picker) | No | any |
| `docs/settings-sessions.png` | Settings ▸ Sessions | No | any |
| `docs/settings-callbacks.png` | Settings ▸ Callbacks | No | any |
| `docs/settings-updates.png` | Settings ▸ Updates | No | any |

All are macOS window captures (⌘⇧4, then **Space**, then click the window —
captures just that window with its shadow, to file or, with Ctrl held, to the
clipboard). Save each to its path above at the same ~2× scale as the existing set.

## One build that covers everything

The only thing needing a special build is the **off-list parenthetical** in
`usage.png` (it rides a DEBUG-only flag, compiled out of Release). So capture all
shots from a **Debug build with the flag set**; the UI is pixel-identical to the
notarized app.

```sh
cd <repo>
xcodebuild -project CCStatusLight.xcodeproj -target CCStatusLight -configuration Debug \
  -arch arm64 CONFIGURATION_BUILD_DIR="$PWD/build/Debug" build
# force a synthetic off-list residual so the parenthetical renders:
defaults write com.liotru-lab.claude-code-status-light debugForceOffList -float 4
osascript -e 'quit app "CCStatusLight"'; pkill -f CCStatusLight.app/Contents/MacOS/
rm -rf /Applications/CCStatusLight.app
ditto build/Debug/CCStatusLight.app /Applications/CCStatusLight.app
open -a /Applications/CCStatusLight.app
```

## Capture steps

1. **Stage the demo.** Plain `stage` is not enough on its own — any **active**
   real session (including this chat, via its hooks) rewrites its marker right back
   and leaks into the shot. Use **`--guard`**, which stages and then deletes any
   intruding real marker every ~0.4s for N seconds while you capture:
   ```sh
   python3 scratchpad/stage-demo.py --guard 90
   ```
   Run it yourself (`! python3 …`) and capture *while it's running*; glance that the
   list shows only the 6 `acme-*` fakes before each shot. (`stage` without a guard
   only holds if nothing else is active.) This backs up your real markers to
   `state-realbackup/` and writes 6 synthetic sessions (states + 🔥 burn chips +
   context-fill %, each with a synthetic auto-compaction giving a 200k threshold):
   - **Refactor auth module** — Editing, 🔥 ~61%, **ctx 92%** (orange, near compact)
   - **Migrate to Postgres** — Running command, 2-subagent badge, 🔥 ~30%, ctx 60%
   - **Generate release notes** — thinking, 🔥 ~9%, ctx 28%
   - **Review pull request** — Attention / "waiting for you" (no chip), ctx 75%
   - **Fix flaky tests** — Idle, ctx 20%
   - **Update onboarding docs** — Idle, ctx 45%

2. **`docs/screenshot.png`** — capture the main window.

3. **`docs/usage.png`** — click the footer gauge, press **↻** (applies the forced
   off-list), capture the popover. The session bar shows the burn line like
   `↗ 9%/h (4%/h off-list) · ~36% by reset`.

4. **`docs/settings-usage.png`** — ⌘, → Usage tab (enable the toggle so the
   Burn-rate window picker is visible), capture the Settings window. Repeat the
   other Settings tabs if refreshing them too.

5. **Restore + clean up:**
   ```sh
   python3 scratchpad/stage-demo.py --restore            # real sessions back
   defaults delete com.liotru-lab.claude-code-status-light debugForceOffList
   # reinstall the notarized release over the Debug build:
   rm -rf /Applications/CCStatusLight.app
   ditto build/release/CCStatusLight.app /Applications/CCStatusLight.app   # if present
   open -a /Applications/CCStatusLight.app
   ```
   (Or re-run `scripts/release.sh`'s install, or download the release zip.)

## The generator

`scratchpad/stage-demo.py` — edit the `DEMOS` list to change sessions. Each entry
is `(name, cwd, branch, mode, [transcript lines], waiting_since_seconds|None)`.
Burn chips come from `asst(..., out=…)` lines **within the 30-min window** (recent
`sec_ago`); older lines parse for state but don't produce a chip. Markers use
`pid: 1` (always reads alive). `--restore` is idempotent and always safe to run.
