import Foundation

/// Derives a session's live state by incrementally tailing its JSONL transcript.
///
/// This is a Swift port of the upstream `claude-status` state machine, adapted to
/// the current on-disk schema (subagents live in separate `subagents/*.jsonl`
/// files, async agents complete via a `queue-operation` task-notification).
///
/// The machine's load-bearing invariant: a `Set` of `Agent` tool_use ids pins the
/// state to `.active` even after the orchestrator's turn ends — so a session with
/// running subagents reads as *working*, not *idle*. Sync agents are removed on
/// their `completed` tool_result; async agents survive their immediate
/// `async_launched` result and are removed only by a later completion notification.
final class TranscriptParser {
    /// Internal 4-state model (mapped to the app's 5 states below).
    enum State { case active, waiting, idle, compacting }

    let url: URL

    private(set) var state: State = .idle
    private(set) var activity: String = ""
    private(set) var lastLineTime: Date?   // newest envelope timestamp seen
    /// Newest **main-thread** assistant message. Background agents write
    /// `queue-operation` notifications (and their own sidechain files), so this
    /// advances only when the orchestrator itself speaks — the signal that a
    /// prompt was answered and work resumed. See `Marker.waitingSince`.
    private(set) var lastMainAssistantTime: Date?
    private var activeAgents: Set<String> = []
    /// tool_use id of an outstanding AskUserQuestion / ExitPlanMode. Its
    /// tool_result means you answered, so the session stops "waiting" — without
    /// this it stays red until the *next* assistant message, which during a long
    /// thinking phase can be minutes away (the transcript is silent meanwhile).
    private var pendingQuestionId: String?
    /// Subset of `activeAgents` launched as background/async agents (their
    /// tool_result returns immediately with `isAsync`). They legitimately outlive
    /// the orchestrator's turn, so `turn_duration` must not clear them — only a
    /// completion notification does.
    private var asyncAgents: Set<String> = []
    private var compacting = false
    private var sawAssistant = false

    // Status detail (last value wins), surfaced in the per-session detail view.
    private var model: String?
    private var ccVersion: String?
    private var gitBranch: String?
    private var permissionMode: String?
    private var contextTokens: Int?   // point-in-time: context window in use (last msg)

    /// Per-message weighted-token history for the relative burn index. Each
    /// assistant message contributes `effective tokens` weighted by real cost
    /// ratios (output ×5, cache-write ×1.25, input ×1, cache-read ×0.1), so a
    /// large-context session reads as heavy even with modest output. This is a
    /// **relative / diagnostic** signal only — never an absolute % of plan or a
    /// cost figure (see the `contextTokens` note; a reconciled cumulative number
    /// isn't possible from the transcript, and the shared pool also includes
    /// invisible desktop/web usage).
    private var burnSamples: [(at: Date, eff: Double)] = []
    private static let effWeightOutput = 5.0
    private static let effWeightCacheWrite = 1.25
    private static let effWeightInput = 1.0
    private static let effWeightCacheRead = 0.1

    /// Context-fill tracking for the auto-compaction readout. `contextSamples` is
    /// the point-in-time context size per assistant message **since the last
    /// compaction** (reset at each boundary) → a fill rate and an ETA to the next
    /// compaction. `postCompactBaselines` is the context size right *after* each
    /// compaction (last few kept) → whether the working room per cycle is shrinking
    /// toward the threshold, which is the "approaching the compaction limit" signal.
    /// `observedThreshold` is this session's most recent auto `preTokens`.
    private var contextSamples: [(at: Date, tokens: Int)] = []
    private var postCompactBaselines: [(at: Date, tokens: Int)] = []
    private var awaitingBaseline = false
    private var observedThreshold: Int?
    /// Largest context seen since the last boundary. A chat that reached N tokens
    /// WITHOUT auto-compacting proves its real trigger is ≥ N, so this is a lower
    /// bound on the threshold — used to correct a stale/borrowed value.
    private var maxContextSinceBoundary: Int = 0

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static func parseDate(_ s: String) -> Date? {
        isoFractional.date(from: s) ?? iso.date(from: s)
    }

    // Name candidates (last value wins). Preference: custom (user) > ai > slug.
    private var customTitle: String?
    private var aiTitle: String?
    private var slug: String?

    // Incremental read cursor.
    private var offset: UInt64 = 0
    private var partial = Data()

    /// Cap the very first read so a huge transcript can't stall discovery. We lose
    /// some early context (recovered as the tail replays repeated name/slug lines).
    private static let maxInitialBytes: UInt64 = 20 * 1024 * 1024

    init(url: URL) { self.url = url }

    var subagentCount: Int { activeAgents.count }
    /// True while the last-seen transcript state is a context compaction. Compaction
    /// is bounded, so a stale `isCompacting` means it finished (see SessionScanner).
    var isCompacting: Bool { state == .compacting }
    var hasStarted: Bool { sawAssistant }
    var nameFromTranscript: String? { customTitle ?? aiTitle ?? slug }

    /// Recent weighted-token burn rate (effective tokens per minute) over the
    /// trailing window, or nil if there's been no activity in it (so a session
    /// gone quiet reads as no-burn rather than a stale number). Relative index.
    func recentEffPerMin(now: Date = Date(), windowMinutes: Int) -> Double? {
        guard windowMinutes > 0 else { return nil }
        let window = TimeInterval(windowMinutes * 60)
        let recent = burnSamples.filter { $0.at <= now && now.timeIntervalSince($0.at) <= window }
        guard !recent.isEmpty else { return nil }
        let total = recent.reduce(0.0) { $0 + $1.eff }
        return total / Double(windowMinutes)
    }

    /// Where this session's model auto-compacts, if known — its own most-recent
    /// observation, else any observation for the same model from another chat.
    ///
    /// Never report a value below the largest context this chat has reached without
    /// compacting: that context is direct proof the real trigger is at least that
    /// high, so a stale or borrowed value (e.g. learned from another chat, or from
    /// before a Claude Code upgrade) is corrected by the chat's own evidence. This
    /// keeps the readout ≤ 100% instead of a confusing "147%"; when the chat
    /// actually compacts, its exact `preTokens` refines it.
    var compactThreshold: Int? {
        let base = observedThreshold ?? CompactThresholdStore.shared.threshold(for: model)
        guard let b = base else { return nil }
        return max(b, maxContextSinceBoundary)
    }

    /// True when the threshold is not this chat's own confirmed observation — it's
    /// borrowed from another chat of the same model (the chat hasn't auto-compacted
    /// yet), so the percentage is an estimate, not a measured limit.
    var thresholdProvisional: Bool {
        observedThreshold == nil && compactThreshold != nil
    }

    /// Raw context tokens added per minute since the last compaction (least-squares
    /// slope), or nil without enough spread or when not currently filling (idle).
    func contextFillPerMin(now: Date = Date()) -> Double? {
        let pts = contextSamples.filter { $0.at <= now }
        guard pts.count >= 2, let slope = Self.slope(pts.map { ($0.at.timeIntervalSince(pts[0].at) / 60, Double($0.tokens)) }),
              pts.last!.at.timeIntervalSince(pts[0].at) >= 60 else { return nil }
        return slope > 0 ? slope : nil
    }

    /// Latest working room per compaction cycle (threshold − most recent
    /// post-compact baseline), if both are known.
    var compactionRoom: Int? {
        guard let t = compactThreshold, let b = postCompactBaselines.last?.tokens else { return nil }
        return max(0, t - b)
    }

    /// Estimated compaction cycles of working room left — but ONLY when the
    /// post-compact baseline is actually trending up toward the threshold (the
    /// chat-degrades-into-thrash case). A flat or falling baseline (the healthy
    /// norm, confirmed across real transcripts) returns nil: there's no genuine
    /// limit to count down to, so inventing one would be dishonest.
    var compactionCyclesLeft: Double? {
        guard let t = compactThreshold, postCompactBaselines.count >= 3,
              let slopePerCycle = Self.slope(postCompactBaselines.enumerated().map { (Double($0.offset), Double($0.element.tokens)) })
        else { return nil }
        // Require a materially rising baseline (> 2% of the threshold per cycle) so
        // ordinary cycle-to-cycle noise doesn't manufacture a countdown.
        guard slopePerCycle > Double(t) * 0.02 else { return nil }
        let ceiling = Double(t) * 0.9   // thrash territory: < ~10% of the threshold left
        let left = (ceiling - Double(postCompactBaselines.last!.tokens)) / slopePerCycle
        return max(0, left)
    }

    /// Least-squares slope dy/dx for `(x, y)` points, or nil if degenerate.
    private static func slope(_ pts: [(Double, Double)]) -> Double? {
        let n = Double(pts.count)
        guard n >= 2 else { return nil }
        let sx = pts.reduce(0) { $0 + $1.0 }, sy = pts.reduce(0) { $0 + $1.1 }
        let sxx = pts.reduce(0) { $0 + $1.0 * $1.0 }, sxy = pts.reduce(0) { $0 + $1.0 * $1.1 }
        let denom = n * sxx - sx * sx
        guard abs(denom) > 1e-9 else { return nil }
        return (n * sxy - sx * sy) / denom
    }

    /// `/status`-style detail derived from the transcript.
    var detail: SessionDetail {
        SessionDetail(model: model, ccVersion: ccVersion, gitBranch: gitBranch,
                      permissionMode: permissionMode, contextTokens: contextTokens,
                      burnPerMin: recentEffPerMin(windowMinutes: BurnRateTracker.windowMinutes),
                      compactThreshold: compactThreshold,
                      thresholdProvisional: thresholdProvisional,
                      contextFillPerMin: contextFillPerMin(),
                      compactionRoom: compactionRoom,
                      compactionCyclesLeft: compactionCyclesLeft,
                      autoCompactEnabled: ClaudeSettings.autoCompactEnabled())
    }

    /// State mapped into the app's five-state model.
    var sessionState: SessionState {
        switch state {
        case .active:     return .working
        case .compacting: return .working
        case .waiting:    return .notification   // a real question / permission = needs you
        case .idle:       return sawAssistant ? .idle : .ready
        }
    }

    // MARK: - Incremental read

    func update() {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }

        let size = (try? handle.seekToEnd()) ?? 0
        if size == offset { return }            // nothing new
        if size < offset { resetMachine() }     // truncated / rotated

        if offset == 0, size > Self.maxInitialBytes {
            // Skip to a bounded tail and drop the first (partial) line.
            offset = size - Self.maxInitialBytes
            try? handle.seek(toOffset: offset)
            if let head = try? handle.readToEnd() {
                var d = head
                if let nl = d.firstIndex(of: 0x0A) {
                    d = d.subdata(in: d.index(after: nl)..<d.endIndex)
                }
                offset = size
                consume(d)
            }
            return
        }

        try? handle.seek(toOffset: offset)
        guard let chunk = try? handle.readToEnd() else { return }
        offset = size
        consume(chunk)
    }

    private func consume(_ chunk: Data) {
        var data = partial + chunk
        partial = Data()
        while let nl = data.firstIndex(of: 0x0A) {
            let line = data.subdata(in: data.startIndex..<nl)
            data = data.subdata(in: data.index(after: nl)..<data.endIndex)
            processLine(line)
        }
        partial = data
    }

    private func resetMachine() {
        offset = 0; partial = Data()
        state = .idle; activity = ""; lastLineTime = nil; lastMainAssistantTime = nil
        activeAgents.removeAll(); asyncAgents.removeAll()
        pendingQuestionId = nil
        compacting = false; sawAssistant = false
        customTitle = nil; aiTitle = nil; slug = nil
        model = nil; ccVersion = nil; gitBranch = nil; permissionMode = nil
        contextTokens = nil
        contextSamples.removeAll(); postCompactBaselines.removeAll()
        awaitingBaseline = false; observedThreshold = nil
        maxContextSinceBoundary = 0
    }

    // MARK: - Line dispatch

    private func processLine(_ data: Data) {
        guard !data.isEmpty,
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any],
              let type = dict["type"] as? String
        else { return }

        if let ts = dict["timestamp"] as? String, let d = Self.parseDate(ts) {
            if lastLineTime == nil || d > lastLineTime! { lastLineTime = d }
        }

        // Status detail carried on most envelopes (last non-empty value wins).
        if let v = dict["version"] as? String, !v.isEmpty { ccVersion = v }
        if let b = dict["gitBranch"] as? String, !b.isEmpty { gitBranch = b }
        if let pm = dict["permissionMode"] as? String, !pm.isEmpty { permissionMode = pm }

        // Standalone name lines carry almost no envelope.
        switch type {
        case "custom-title": if let s = dict["customTitle"] as? String, !s.isEmpty { customTitle = s }; return
        case "ai-title":     if let s = dict["aiTitle"] as? String, !s.isEmpty { aiTitle = s }; return
        default: break
        }
        if let s = dict["slug"] as? String, !s.isEmpty { slug = s }

        if dict["isMeta"] as? Bool == true { return }

        if type == "assistant", dict["isSidechain"] as? Bool != true,
           let ts = dict["timestamp"] as? String, let d = Self.parseDate(ts) {
            if lastMainAssistantTime == nil || d > lastMainAssistantTime! { lastMainAssistantTime = d }
        }

        switch type {
        case "assistant":       processAssistant(dict)
        case "user":            if !compacting { processUser(dict) }
        case "system":          processSystem(dict)
        case "queue-operation": processQueueOperation(dict)
        default:                break
        }
    }

    private func processAssistant(_ dict: [String: Any]) {
        compacting = false
        sawAssistant = true
        guard let message = dict["message"] as? [String: Any] else { return }
        let content = message["content"] as? [[String: Any]] ?? []

        if let m = message["model"] as? String, !m.isEmpty { model = m }
        if let usage = message["usage"] as? [String: Any] {
            let cacheRead = usage["cache_read_input_tokens"] as? Int ?? 0
            let cacheCreate = usage["cache_creation_input_tokens"] as? Int ?? 0
            let input = usage["input_tokens"] as? Int ?? 0
            let output = usage["output_tokens"] as? Int ?? 0
            // Point-in-time context window in use (last message wins). Deliberately
            // not summed across messages: a cumulative cost estimate couldn't be
            // reconciled with /status (Claude Code writes one message as several
            // lines, and its billing source differs from the transcript), so only
            // this gauge is surfaced.
            contextTokens = cacheRead + cacheCreate + input
            maxContextSinceBoundary = max(maxContextSinceBoundary, contextTokens ?? 0)
            // Weighted effective tokens → the relative burn index (a rate, not a
            // reconciled total). Keyed to the message timestamp so it can be made
            // into a recent per-minute rate; pruned to roughly the last 2h.
            let eff = Double(input) * Self.effWeightInput
                    + Double(cacheCreate) * Self.effWeightCacheWrite
                    + Double(cacheRead) * Self.effWeightCacheRead
                    + Double(output) * Self.effWeightOutput
            if let ts = (dict["timestamp"] as? String).flatMap(Self.parseDate) {
                burnSamples.append((ts, eff))
                let cutoff = ts.addingTimeInterval(-2 * 3600)
                burnSamples.removeAll { $0.at < cutoff }
                if burnSamples.count > 400 { burnSamples.removeFirst(burnSamples.count - 400) }

                // Context-size samples for the fill rate / compaction ETA. The
                // first sample after a compaction is this cycle's post-compact
                // baseline (how full context starts) — tracked across cycles to
                // detect a shrinking working room.
                let ctx = cacheRead + cacheCreate + input
                contextSamples.append((ts, ctx))
                contextSamples.removeAll { $0.at < cutoff }
                if contextSamples.count > 200 { contextSamples.removeFirst(contextSamples.count - 200) }
                if awaitingBaseline {
                    awaitingBaseline = false
                    postCompactBaselines.append((ts, ctx))
                    if postCompactBaselines.count > 10 { postCompactBaselines.removeFirst(postCompactBaselines.count - 10) }
                }
            }
        }

        // Record subagent spawns.
        for block in content where block["type"] as? String == "tool_use" {
            if block["name"] as? String == "Agent", let id = block["id"] as? String {
                activeAgents.insert(id)
            }
        }

        switch message["stop_reason"] as? String {
        case .some("tool_use"):
            if let last = content.reversed().first(where: { $0["type"] as? String == "tool_use" }) {
                let name = last["name"] as? String ?? ""
                if name == "AskUserQuestion" || name == "ExitPlanMode" {
                    state = .waiting; activity = "question"
                    pendingQuestionId = last["id"] as? String
                } else {
                    state = .active; activity = name
                }
            } else {
                state = .active; activity = ""
            }
        case .some("end_turn"):
            // A finished turn is idle — even if the text ends with a question.
            // Only a formal AskUserQuestion / ExitPlanMode (a tool_use, handled
            // above) counts as "waiting on you"; a conversational "want me to…?"
            // does not.
            if !activeAgents.isEmpty {
                state = .active; activity = "subagent"
            } else {
                state = .idle; activity = ""
            }
        case .some("stop_sequence"), .some("max_tokens"):
            state = .idle; activity = ""
        case .some(""), .none:
            state = .active; activity = ""      // streaming
        default:
            break
        }
    }

    private func processUser(_ dict: [String: Any]) {
        guard let message = dict["message"] as? [String: Any] else { return }
        let toolUseResult = dict["toolUseResult"] as? [String: Any]
        let isAsync = (toolUseResult?["isAsync"] as? Bool == true)
            || (toolUseResult?["status"] as? String == "async_launched")

        var hasText = false
        var hasToolResult = false

        if let content = message["content"] as? [[String: Any]] {
            for block in content {
                switch block["type"] as? String {
                case "tool_result":
                    hasToolResult = true
                    if let id = block["tool_use_id"] as? String {
                        // The answer to a pending question: stop waiting on the
                        // user and show the work that follows (usually thinking,
                        // which writes nothing to the transcript for a while).
                        if id == pendingQuestionId {
                            pendingQuestionId = nil
                            if state == .waiting { state = .active; activity = "thinking" }
                        }
                        if isAsync {
                            // Background agent: this result is the *launch*
                            // acknowledgement, not a completion. Keep it pinned
                            // until its completion notification arrives.
                            if activeAgents.contains(id) { asyncAgents.insert(id) }
                        } else {
                            activeAgents.remove(id)   // sync agent finished
                        }
                    }
                case "text":
                    if let s = block["text"] as? String, !s.isEmpty,
                       !Self.isLocalCommandEcho(s) { hasText = true }
                case "image":
                    hasText = true
                default:
                    break
                }
            }
        } else if let s = message["content"] as? String, !s.isEmpty,
                  !Self.isLocalCommandEcho(s) {
            hasText = true
        }

        // A fresh real prompt (not a tool_result) starts a new turn.
        let isRealPrompt = dict["promptId"] != nil
        if hasText && !hasToolResult && isRealPrompt {
            activeAgents.removeAll(); asyncAgents.removeAll()
            state = .active; activity = "thinking"
        }
    }

    /// Synthetic `user` messages that carry a promptId but are NOT prompts to
    /// Claude, and have no assistant turn following them — treated as prompts they
    /// strand a session in "thinking" forever. Covers the `!`-bash feature
    /// (`<bash-input>`/`<bash-stdout>`/`<bash-stderr>`), slash commands
    /// (`<command-name>`…), local-command notices (`<local-command-…>`), and
    /// async-agent completion notices (`<task-notification>`) delivered as a
    /// dequeued user message after the turn already ended.
    private static func isLocalCommandEcho(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let markers = ["<bash-input>", "<bash-stdout>", "<bash-stderr>",
                       "<local-command-", "<command-name>", "<command-message>",
                       "<command-args>", "<command-contents>", "<task-notification>"]
        return markers.contains { t.hasPrefix($0) }
    }

    private func processSystem(_ dict: [String: Any]) {
        switch dict["subtype"] as? String {
        case .some("compact_boundary"):
            compacting = true; state = .compacting; activity = "compacting"
            // The real auto-compact threshold: the context size at which Code fired
            // this compaction. Only "auto" trigger reflects the configured limit;
            // a manual /compact can fire anywhere and must not be learned as the cap.
            if let cm = dict["compactMetadata"] as? [String: Any],
               cm["trigger"] as? String == "auto",
               let pre = cm["preTokens"] as? Int, pre > 0 {
                observedThreshold = pre
                if let m = model {
                    let at = (dict["timestamp"] as? String).flatMap(Self.parseDate) ?? Date()
                    CompactThresholdStore.shared.record(model: m, preTokens: pre, at: at)
                }
            }
            // A new cycle begins: the next assistant message is this cycle's
            // post-compact baseline, and the fill history restarts (context dropped).
            awaitingBaseline = true
            contextSamples.removeAll()
            maxContextSinceBoundary = 0
        case .some("turn_duration"):
            // The orchestrator's turn ended. Sync agents cannot outlive it, so
            // dropping them is a safety net against a missed tool_result — but
            // background agents *do* outlive it and keep the session working.
            activeAgents.formIntersection(asyncAgents)
            if !activeAgents.isEmpty {
                state = .active; activity = "subagent"
            } else if state == .active || state == .compacting {
                compacting = false
                state = .idle; activity = ""
            }
        default:
            break
        }
    }

    /// Async subagent completion arrives as a task-notification enqueued into the
    /// session. Its `<tool-use-id>` matches the launch's `Agent` tool_use id.
    private func processQueueOperation(_ dict: [String: Any]) {
        guard dict["operation"] as? String == "enqueue",
              let content = dict["content"] as? String,
              let toolUseId = tag("tool-use-id", in: content) else { return }
        switch tag("status", in: content) {
        case .some("completed"), .some("killed"), .some("failed"):
            activeAgents.remove(toolUseId)
            asyncAgents.remove(toolUseId)
            // If the orchestrator had already ended its turn and was only kept
            // `active` by this now-finished background agent, settle to idle.
            if activeAgents.isEmpty, state == .active, activity == "subagent" {
                state = .idle; activity = ""
            }
        default:
            break
        }
    }

    // MARK: - Helpers

    private func tag(_ name: String, in s: String) -> String? {
        guard let open = s.range(of: "<\(name)>"),
              let close = s.range(of: "</\(name)>"),
              open.upperBound <= close.lowerBound else { return nil }
        return String(s[open.upperBound..<close.lowerBound])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
