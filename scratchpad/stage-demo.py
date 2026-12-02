#!/usr/bin/env python3
"""Stage privacy-safe synthetic sessions for screenshots, then restore.

    python3 scratchpad/stage-demo.py            # stage demo sessions
    python3 scratchpad/stage-demo.py --restore  # put your real sessions back

Moves your real markers aside, writes synthetic markers + transcripts (fake
names/paths only — never real projects), so the window shows a clean demo with
burn chips. `--restore` deletes the demo and restores your real markers.
NOTE: run this yourself (e.g. `! python3 …`) so the assistant's own hooks don't
re-add a real session mid-capture. Capture, then restore.
"""
import json, os, sys, time, uuid, shutil, datetime as dt

HOME = os.path.expanduser("~")
STATE = f"{HOME}/Library/Application Support/CCStatusLight/state"
BACKUP = f"{HOME}/Library/Application Support/CCStatusLight/state-realbackup"
PROJ = f"{HOME}/.claude/projects/-ccsl-demo"
NOW = dt.datetime.now(dt.timezone.utc)

def iso(sec_ago=0):
    return (NOW - dt.timedelta(seconds=sec_ago)).strftime("%Y-%m-%dT%H:%M:%S.000Z")

def asst(sec_ago, model="claude-opus-4-8", out=0, cr=188000, cc=1200, inp=4,
         stop="end_turn", tools=None, branch="main", mode="default"):
    msg = {"model": model, "stop_reason": stop,
           "usage": {"input_tokens": inp, "cache_creation_input_tokens": cc,
                     "cache_read_input_tokens": cr, "output_tokens": out,
                     "output_tokens_details": {"thinking_tokens": out // 3}},
           "content": [{"type": "text", "text": "…"}] +
                      [{"type": "tool_use", "name": n, "id": i, "input": {}} for n, i in (tools or [])]}
    return {"type": "assistant", "isSidechain": False, "isMeta": False,
            "timestamp": iso(sec_ago), "uuid": str(uuid.uuid4()),
            "gitBranch": branch, "permissionMode": mode, "message": msg}

def user_prompt(sec_ago, text="…"):
    return {"type": "user", "isSidechain": False, "isMeta": False,
            "timestamp": iso(sec_ago), "uuid": str(uuid.uuid4()), "promptId": str(uuid.uuid4()),
            "message": {"role": "user", "content": text}}

def boundary(sec_ago, pre, trigger="auto"):
    """A synthetic auto-compaction. `pre` becomes the session's observed
    auto-compact threshold (preTokens), which the app divides contextTokens by to
    show the context-fill %. A later asst() line clears the 'compacting' state and
    records the post-compact baseline."""
    return {"type": "system", "subtype": "compact_boundary", "isMeta": False,
            "timestamp": iso(sec_ago),
            "compactMetadata": {"trigger": trigger, "preTokens": pre}}

# name, cwd, branch, mode, [transcript lines], marker extra (waiting_since)
#
# Each session gets a synthetic auto-compaction (boundary) so it has an observed
# threshold (200k here) → a deterministic context-fill %. `cr` on the *last* asst
# sets the current context (ctx ≈ cr + 1204). Levels are spread for the shot, with
# one near-full (orange). Recent asst (sec_ago < 30min) also drive the 🔥 burn chip;
# old-only sessions (waiting/idle) show context but no chip.
DEMOS = [
    # Editing · high burn · ~92% context (orange, near auto-compact)
    ("Refactor auth module", "~/Projects/acme-web", "feature/oauth", "acceptEdits",
     [asst(3000, out=5000, cr=120000),
      boundary(2400, 200000),
      asst(2200, out=2000, cr=42000),
      asst(500, out=9000, cr=120000),
      asst(120, out=14000, stop="tool_use", tools=[("Edit", "t1")],
           cr=183000, branch="feature/oauth", mode="acceptEdits")], None),

    # Running command · 2 subagents · mid burn · ~60% context
    ("Migrate to Postgres", "~/Projects/acme-api", "main", "default",
     [boundary(2000, 200000),
      asst(1800, out=1500, cr=45000),
      asst(600, out=4000, stop="tool_use", tools=[("Agent", "a1"), ("Agent", "a2")], cr=90000),
      asst(90, out=6000, stop="tool_use", tools=[("Bash", "b1")], cr=118000)], None),

    # Thinking · low burn · ~28% context
    ("Generate release notes", "~/Projects/acme-cli", "main", "plan",
     [boundary(2000, 200000),
      asst(1700, out=800, cr=30000),
      asst(400, out=1500, cr=54000), user_prompt(60)], None),

    # Attention / waiting · no chip (old burn) · ~75% context
    ("Review pull request", "~/Projects/acme-infra", "main", "default",
     [boundary(3000, 200000),
      asst(2800, out=1000, cr=50000),
      asst(2400, out=2000, stop="tool_use", tools=[("AskUserQuestion", "q1")], cr=148000)], 300),

    # Idle · ~20% context
    ("Fix flaky tests", "~/Projects/acme-ci", "main", "default",
     [boundary(6000, 200000),
      asst(5800, out=1000, cr=20000),
      asst(5400, out=3000, stop="end_turn", cr=38000)], None),

    # Idle · ~45% context
    ("Update onboarding docs", "~/Projects/acme-docs", "main", "acceptEdits",
     [boundary(8000, 200000),
      asst(7600, out=1000, cr=40000),
      asst(7200, out=2000, stop="end_turn", cr=89000)], None),
]

def stage():
    os.makedirs(STATE, exist_ok=True)
    if not os.path.isdir(BACKUP):
        os.makedirs(BACKUP)
        moved = 0
        for f in os.listdir(STATE):
            if f.endswith(".json"):
                shutil.move(f"{STATE}/{f}", f"{BACKUP}/{f}"); moved += 1
        print(f"backed up {moved} real marker(s) → state-realbackup/")
    else:
        print("backup already exists — leaving it; clearing current markers")
        for f in os.listdir(STATE):
            if f.endswith(".json"): os.remove(f"{STATE}/{f}")
    os.makedirs(PROJ, exist_ok=True)
    for name, cwd, branch, mode, lines, waiting in DEMOS:
        sid = str(uuid.uuid4())
        tp = f"{PROJ}/{sid}.jsonl"
        with open(tp, "w") as fh:
            fh.write(json.dumps({"type": "ai-title", "aiTitle": name}) + "\n")
            for ln in lines:
                fh.write(json.dumps(ln) + "\n")
        marker = {"session_id": sid, "transcript_path": tp,
                  "cwd": os.path.expanduser(cwd), "pid": 1,
                  "state": "working", "event": "PostToolUse",
                  "timestamp": NOW.strftime("%Y-%m-%dT%H:%M:%SZ")}
        if waiting is not None:
            marker["waiting_since"] = (NOW - dt.timedelta(seconds=waiting)).strftime("%Y-%m-%dT%H:%M:%SZ")
        with open(f"{STATE}/{sid}.json", "w") as fh:
            json.dump(marker, fh)
    print(f"staged {len(DEMOS)} synthetic sessions. Open the window to capture.")
    print("when done:  python3 scratchpad/stage-demo.py --restore")

def restore():
    for f in os.listdir(STATE):
        if f.endswith(".json"): os.remove(f"{STATE}/{f}")
    shutil.rmtree(PROJ, ignore_errors=True)
    # The demo writes a synthetic 200k threshold under the real model name; drop it
    # so the app relearns real thresholds from real transcripts on the next scan.
    thresh = f"{HOME}/Library/Application Support/CCStatusLight/compact-thresholds.json"
    if os.path.exists(thresh): os.remove(thresh)
    if os.path.isdir(BACKUP):
        n = 0
        for f in os.listdir(BACKUP):
            shutil.move(f"{BACKUP}/{f}", f"{STATE}/{f}"); n += 1
        os.rmdir(BACKUP)
        print(f"restored {n} real marker(s); demo removed.")
    else:
        print("no backup found; demo markers removed.")

def guard(seconds):
    """Stage, then for `seconds` keep deleting any non-demo marker that a live
    session (incl. this chat) writes back — so the window stays clean to capture."""
    stage()
    demo = {f for f in os.listdir(STATE) if f.endswith(".json")}
    print(f"guarding for {seconds}s — capture the window/popover now…")
    end = time.time() + seconds
    while time.time() < end:
        for f in os.listdir(STATE):
            if f.endswith(".json") and f not in demo:
                try: os.remove(f"{STATE}/{f}")
                except OSError: pass
        time.sleep(0.4)
    print("guard ended. When finished:  python3 scratchpad/stage-demo.py --restore")

if __name__ == "__main__":
    if "--restore" in sys.argv:
        restore()
    elif "--guard" in sys.argv:
        i = sys.argv.index("--guard")
        secs = int(sys.argv[i + 1]) if i + 1 < len(sys.argv) and sys.argv[i + 1].isdigit() else 60
        guard(secs)
    else:
        stage()
