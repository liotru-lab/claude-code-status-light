import AppKit

// Debug harness: `CCStatusLight --parse <transcript.jsonl>` runs the transcript
// parser over a file and prints the derived state as JSON, then exits. Lets the
// state machine be verified against real transcripts without the GUI.
let arguments = CommandLine.arguments
if let i = arguments.firstIndex(of: "--parse"), i + 1 < arguments.count {
    let parser = TranscriptParser(url: URL(fileURLWithPath: arguments[i + 1]))
    parser.update()
    let d = parser.detail
    let out: [String: Any] = [
        "state": parser.sessionState.rawValue,
        "activity": parser.activity,
        "subagents": parser.subagentCount,
        "name": parser.nameFromTranscript ?? "",
        "started": parser.hasStarted,
        "lastLineTime": parser.lastLineTime.map { ISO8601DateFormatter().string(from: $0) } ?? "",
        "model": d.model ?? "",
        "ccVersion": d.ccVersion ?? "",
        "gitBranch": d.gitBranch ?? "",
        "permissionMode": d.permissionMode ?? "",
        "contextTokens": d.contextTokens ?? 0,
        "compactThreshold": d.compactThreshold ?? 0,
        "thresholdProvisional": d.thresholdProvisional,
        "contextPercent": d.contextPercent.map { Int(($0 * 100).rounded()) } ?? 0,
        "contextFillPerMin": Int(d.contextFillPerMin ?? 0),
        "etaToNextCompactSec": Int(d.etaToNextCompactSec ?? 0),
        "compactionRoom": d.compactionRoom ?? 0,
        "compactionCyclesLeft": ((d.compactionCyclesLeft ?? 0) * 10).rounded() / 10,
        "autoCompactEnabled": d.autoCompactEnabled,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: out,
                                              options: [.prettyPrinted, .sortedKeys]) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
    exit(0)
}

// Debug harness: `CCStatusLight --env` prints the account/lifetime-stats panel
// data (read from ~/.claude.json and ~/.claude/stats-cache.json) and exits.
if arguments.contains("--env") {
    let e = EnvironmentStatus.load()
    let out: [String: Any] = [
        "email": e.email ?? "", "displayName": e.displayName ?? "",
        "organization": e.organization ?? "", "role": e.role ?? "",
        "planTier": e.planTier ?? "", "hasSubscription": e.hasSubscription ?? false,
        "totalSessions": e.totalSessions ?? 0, "totalMessages": e.totalMessages ?? 0,
        "longestSessionMessages": e.longestSessionMessages ?? 0,
        "models": e.models.map { ["model": $0.model, "totalTokens": $0.totalTokens] },
    ]
    if let data = try? JSONSerialization.data(withJSONObject: out,
                                              options: [.prettyPrinted, .sortedKeys]) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }
    exit(0)
}

// Debug harness: `CCStatusLight --check-update` performs one update check and
// prints the result. Verifies the GitHub lookup and version comparison without
// the GUI (and without touching the automatic-check preference).
if arguments.contains("--check-update") {
    // The result arrives via a @MainActor hop and a main-queue observer, so the
    // run loop has to actually run — a blocking semaphore would deadlock here.
    var finished = false
    MainActor.assumeIsolated {
        let checker = UpdateChecker()
        var observer: NSObjectProtocol?
        observer = NotificationCenter.default.addObserver(
            forName: .updateCheckFinished, object: nil, queue: .main) { _ in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            MainActor.assumeIsolated {
                let out: [String: Any] = [
                    "current": UpdateChecker.currentVersion,
                    "latest": checker.latestVersion ?? "",
                    "updateAvailable": checker.updateAvailable,
                    "error": checker.lastError ?? "",
                ]
                if let data = try? JSONSerialization.data(withJSONObject: out,
                                                          options: [.prettyPrinted, .sortedKeys]) {
                    FileHandle.standardOutput.write(data)
                    FileHandle.standardOutput.write(Data("\n".utf8))
                }
            }
            finished = true
        }
        checker.check()
    }
    let deadline = Date().addingTimeInterval(30)
    while !finished && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
    }
    if !finished { FileHandle.standardError.write(Data("check timed out\n".utf8)) }
    exit(finished ? 0 : 1)
}

// Debug harness: `CCStatusLight --usage` reads the plan-usage bars from
// /api/oauth/usage (Keychain token → api.anthropic.com) and prints them, so the
// network + parsing path is verifiable without the GUI. Forces the feature on
// for this run only (does not touch the persisted preference).
if arguments.contains("--usage") {
    UserDefaults.standard.set(true, forKey: UsageStore.enabledKey)
    let store = MainActor.assumeIsolated { UsageStore() }
    MainActor.assumeIsolated { store.refresh(interactive: true) }
    var done = false
    let deadline = Date().addingTimeInterval(20)
    while !done && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.15))
        MainActor.assumeIsolated {
            if store.isLoading { return }
            if let e = store.lastError {
                FileHandle.standardError.write(Data("error: \(e)\n".utf8)); done = true; return
            }
            if let at = store.snapshot.fetchedAt {
                var out = "fetched \(ISO8601DateFormatter().string(from: at))\n"
                for l in store.snapshot.limits {
                    out += "  \(l.title): \(l.percent)% [\(l.severity.rawValue)]"
                    if let r = l.resetsAt { out += " resets \(ISO8601DateFormatter().string(from: r))" }
                    out += "\n"
                }
                FileHandle.standardOutput.write(Data(out.utf8)); done = true
            }
        }
    }
    UserDefaults.standard.removeObject(forKey: UsageStore.enabledKey)
    exit(done ? 0 : 1)
}

// Debug harness: `CCStatusLight --burn` loads the persisted usage-sample history
// and prints the recent burn rate + exhaustion-vs-reset projection, so the
// projection logic is verifiable without the GUI or a network/Keychain read.
// Optional `--file <path>` points at a hand-crafted history for testing.
if arguments.contains("--burn") {
    let url: URL
    if let i = arguments.firstIndex(of: "--file"), i + 1 < arguments.count {
        url = URL(fileURLWithPath: arguments[i + 1])
    } else {
        url = BurnRateTracker.defaultURL
    }
    let tracker = BurnRateTracker(fileURL: url)
    let now = Date()
    var out = "samples: \(tracker.samples.count)  window: \(BurnRateTracker.windowMinutes)min\n"
    if let last = tracker.samples.last {
        out += "latest: \(last.percent)% at \(ISO8601DateFormatter().string(from: last.at))\n"
    }
    if let reset = tracker.resetsAt {
        out += "resetsAt: \(ISO8601DateFormatter().string(from: reset))\n"
    }
    if let rate = tracker.recentRatePerHour(now: now) {
        out += String(format: "recent rate: %.2f %%/h\n", rate)
    } else {
        out += "recent rate: (not enough samples)\n"
    }
    switch tracker.currentOutlook(now: now) {
    case .measuring:
        out += "outlook: measuring\n"
    case .steady(let r):
        out += String(format: "outlook: steady (%.2f %%/h) — lasts past reset\n", r)
    case .safe(let r, let proj):
        out += String(format: "outlook: safe (%.1f %%/h) — ~%d%% by reset\n", r, proj)
    case .warning(let r, let emptyAt, let before):
        out += String(format: "outlook: WARNING (%.1f %%/h) — empty %@ (%.0f min before reset)\n",
                      r, ISO8601DateFormatter().string(from: emptyAt), before / 60)
    case .exhausted:
        out += "outlook: exhausted\n"
    }
    // Off-list residual (Stage B): calibrator state, and an estimate if --eff given.
    let calURL: URL = {
        if let i = arguments.firstIndex(of: "--cal-file"), i + 1 < arguments.count {
            return URL(fileURLWithPath: arguments[i + 1])
        }
        return OffListCalibrator.defaultURL
    }()
    let cal = OffListCalibrator(fileURL: calURL)
    out += "calibration pairs: \(cal.pairs.count)"
    if let k = cal.k { out += String(format: "  k=%.6g %%/h per eff/min\n", k) }
    else { out += "  k=(not calibrated)\n" }
    if let i = arguments.firstIndex(of: "--eff"), i + 1 < arguments.count,
       let eff = Double(arguments[i + 1]) {
        let acct = tracker.recentRatePerHour(now: now) ?? 0
        if let est = cal.estimate(effPerMin: eff, accountPerHour: acct) {
            out += String(format: "off-list: account %.1f%%/h = explained %.1f%%/h + residual %.1f%%/h\n",
                          est.accountPerHour, est.explainedPerHour, est.residualPerHour)
        } else {
            out += "off-list: (needs calibration + a positive account rate)\n"
        }
    }
    FileHandle.standardOutput.write(Data(out.utf8))
    exit(0)
}

// Debug harness: `CCStatusLight --self-update` runs a real in-app update
// (download → verify → hand off to the swap helper) against this bundle, so the
// updater can be exercised without clicking through the GUI.
if arguments.contains("--self-update") {
    var settled = false
    let updater = MainActor.assumeIsolated { SelfUpdater() }
    MainActor.assumeIsolated {
        let checker = UpdateChecker()
        updater.onHandoff = {
            FileHandle.standardOutput.write(Data("handoff: helper launched\n".utf8))
            settled = true
        }
        var observer: NSObjectProtocol?
        observer = NotificationCenter.default.addObserver(
            forName: .updateCheckFinished, object: nil, queue: .main) { _ in
            if let observer { NotificationCenter.default.removeObserver(observer) }
            MainActor.assumeIsolated {
                guard let asset = checker.latestAssetURL else {
                    FileHandle.standardError.write(Data("no .zip asset in latest release\n".utf8))
                    settled = true
                    return
                }
                FileHandle.standardOutput.write(Data("""
                    current: \(UpdateChecker.currentVersion)
                    latest:  \(checker.latestVersion ?? "?")
                    asset:   \(asset.lastPathComponent)

                    """.utf8))
                updater.update(from: asset)
            }
        }
        checker.check()
    }

    // Pump the run loop, echoing phase changes so a verification failure is visible.
    let deadline = Date().addingTimeInterval(180)
    var lastPhase: SelfUpdater.Phase = .idle
    while !settled && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
        let phase = MainActor.assumeIsolated { updater.phase }
        if phase != lastPhase {
            lastPhase = phase
            switch phase {
            case .working(let s):
                FileHandle.standardOutput.write(Data("  \(s)\n".utf8))
            case .failed(let m):
                FileHandle.standardError.write(Data("FAILED: \(m)\n".utf8))
                settled = true
                exit(1)
            case .idle:
                break
            }
        }
    }
    exit(settled ? 0 : 1)
}

// Debug harness: `CCStatusLight --sessions` runs the real SessionScanner once and
// prints each composed session's final state — i.e. with the app-side overlays and
// staleness nets applied (unlike `--parse`, which is the raw per-transcript parser).
if arguments.contains("--sessions") {
    let scanner = SessionScanner(directory: SessionStore.stateDirectory)
    var done = false
    scanner.scan { sessions in
        let totalBurn = sessions.filter { $0.live }
            .compactMap { $0.detail?.burnPerMin }.reduce(0.0, +)
        for s in sessions {
            var burn = ""
            if let b = s.detail?.burnPerMin, b > 0 {
                let share = totalBurn > 0 ? Int((b / totalBurn * 100).rounded()) : 0
                burn = String(format: "  burn=%.0f/min (%d%%)", b, share)
            }
            var ctx = ""
            if let p = s.detail?.contextPercent {
                ctx = String(format: "  ctx=%d%%", Int((p * 100).rounded()))
                if let eta = s.detail?.etaToNextCompactSec { ctx += String(format: " (compact ~%dm)", Int((eta / 60).rounded())) }
            }
            let line = "\(String(s.id.prefix(8)))  \(s.state.rawValue)/\(s.activity)  sub\(s.subagentCount)  live=\(s.live)  \(s.displayName)\(burn)\(ctx)\n"
            FileHandle.standardOutput.write(Data(line.utf8))
        }
        done = true
    }
    let deadline = Date().addingTimeInterval(10)
    while !done && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.1))
    }
    exit(done ? 0 : 1)
}

// Classic AppKit entry point. The app fully owns its NSWindow (created in
// AppDelegate) so the POC's window rules — closing the window does not quit,
// dock-click reopens, "Show on all Spaces" — are exact and not fighting a
// SwiftUI-managed scene.
//
// Program entry always runs on the main thread; assert that isolation so we can
// build the @MainActor AppDelegate and run the app.
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.regular)   // normal app: real dock icon, normal window
    app.run()
}
