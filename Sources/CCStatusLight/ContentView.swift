import SwiftUI
import AppKit

extension SessionState {
    /// Status colour. ready=blue, working=yellow, notification=red, idle=green, ended=gray.
    var color: Color {
        switch self {
        case .ready:        return .blue
        case .working:      return .yellow
        case .notification: return .red
        case .idle:         return .green
        case .ended:        return .gray
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var store: SessionStore
    @EnvironmentObject var environment: EnvironmentStore
    @EnvironmentObject var windowState: WindowState
    @EnvironmentObject var updates: UpdateChecker
    @EnvironmentObject var updater: SelfUpdater
    @EnvironmentObject var usage: UsageStore
    @State private var showUsage = false
    @State private var showUsageIntro = false
    @State private var showLegend = false
    @State private var showEnvironment = false
    @State private var expanded: Set<String> = []

    var body: some View {
        VStack(spacing: 0) {
            if store.sessions.isEmpty {
                emptyState
            } else {
                List(store.sessions) { session in
                    SessionRow(session: session,
                               isExpanded: expandedBinding(session.id),
                               shareOfActive: burnShare(session),
                               onRefresh: { store.refresh() })
                        .contextMenu {
                            Button("Remove from List") { store.remove(session.id) }
                        }
                }
                .listStyle(.inset)
            }
            if store.hooksStale {
                Divider()
                hookStaleBanner
            }
            if updates.shouldNotify, let latest = updates.latestVersion {
                Divider()
                updateBanner(latest)
            }
            Divider()
            footer
        }
        .frame(minWidth: 200, minHeight: 200)
    }

    /// The staged hook is older than the one this build ships. That silently
    /// breaks any fix spanning app + hook, so it's worth saying loudly — and it's
    /// one click to fix, since settings.json already points at the staged path.
    private var hookStaleBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 1) {
                Text("Hooks are out of date")
                    .font(.caption.weight(.medium))
                Text("Session states may be wrong until you refresh them.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Refresh") {
                HookStatus.refreshStagedHook()
                store.refresh()
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// Quiet, dismissible notice — informational, never a modal interruption.
    private func updateBanner(_ latest: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down.circle.fill")
                .foregroundStyle(.blue)

            if case .working(let status) = updater.phase {
                Text(status).font(.caption.weight(.medium))
                ProgressView().controlSize(.small)
            } else if let failure = updater.failure {
                Text(failure)
                    .font(.caption).foregroundStyle(.orange)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Dismiss") { updater.reset() }
                    .buttonStyle(.borderless).font(.caption)
            } else {
                Text("Version \(latest) available")
                    .font(.caption.weight(.medium))
                if let asset = updates.latestAssetURL {
                    Button("Update Now") { updater.update(from: asset) }
                        .controlSize(.small)
                }
                Link("Release notes", destination: UpdateChecker.releasesPage)
                    .font(.caption)
                Spacer()
                Button {
                    updates.dismissCurrent()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .help("Dismiss until the next version")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    /// Footer gauge colour. Resting reads in the primary label colour (not the
    /// muted secondary), so usage is legible at a glance; colour is reserved for
    /// something that actually wants attention.
    private var usageTint: Color {
        if usage.needsAttention { return .orange }
        switch usage.worstSeverity {
        case .warning:  return .orange
        case .critical: return .red
        default:        return .primary
        }
    }

    private func expandedBinding(_ id: String) -> Binding<Bool> {
        Binding(
            get: { expanded.contains(id) },
            set: { on in if on { expanded.insert(id) } else { expanded.remove(id) } }
        )
    }

    /// This session's share of the combined burn across all live sessions — nil
    /// when it (or the pool) isn't burning. Relative to *listed* CC sessions only;
    /// desktop/web usage is invisible here (surfaced as a residual in Stage B).
    private func burnShare(_ s: Session) -> Double? {
        guard let b = s.detail?.burnPerMin, b > 0 else { return nil }
        let total = store.sessions.filter { $0.live }
            .compactMap { $0.detail?.burnPerMin }.reduce(0, +)
        return total > 0 ? b / total : nil
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 8) {
            if store.hooksInstalled {
                Image(systemName: "moon.zzz")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text("No active sessions")
                    .font(.headline)
                Text("Start a Claude Code session and it'll appear here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            } else {
                Image(systemName: "link.badge.plus")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text("Hooks not installed")
                    .font(.headline)
                Text("Wire up Claude Code so it reports its sessions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button("Install Hooks…") {
                    NSApp.sendAction(#selector(AppDelegate.installHooks(_:)), to: nil, from: nil)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var footer: some View {
        HStack(spacing: 8) {
            Toggle("All Spaces", isOn: $windowState.showOnAllSpaces)
                .toggleStyle(.checkbox)
                .lineLimit(1)
                .fixedSize()
                .help("Show the window on all Spaces")
            Spacer(minLength: 6)
            Text(store.sessions.count == 1 ? "1 session" : "\(store.sessions.count) sessions")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .fixedSize()
            // The gauge is always present. When usage is on it opens the panel;
            // when off it's a quiet on-switch — a click explains what enabling
            // does (keychain + network) before anything happens. Turning it back
            // off lives in Settings.
            Button {
                if usage.enabled {
                    // Opening just shows the last numbers the background timer
                    // already fetched — no network call, so checking usage often
                    // never adds to the rate-limit load. The ↻ in the panel is the
                    // only on-demand refresh. (environment.refresh is a local read
                    // for the plan label — no network.)
                    if !showUsage { environment.refresh() }
                    showUsage.toggle()
                } else {
                    showUsageIntro.toggle()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "gauge.with.dots.needle.50percent")
                    if usage.enabled {
                        if usage.needsAttention {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                        } else if let p = usage.sessionPercent {
                            Text("\(p)%").font(.caption2.weight(.medium))
                        }
                    }
                }
                // On: legible at rest (primary), orange/red as a limit nears,
                // orange alert when it needs you (login expired / denied).
                // Off: muted, inviting a click without implying live data.
                .foregroundStyle(usage.enabled ? usageTint : Color.secondary)
                // Dim only for a quiet activity-pause; an alert stays full-strength.
                .opacity(usage.isPaused && !usage.needsAttention ? 0.5 : 1)
            }
            .buttonStyle(.borderless)
            .help(usage.enabled ? "Plan usage (session & weekly limits)" : "Show plan usage")
            .popover(isPresented: $showUsage, arrowEdge: .bottom) {
                UsageView(usage: usage, plan: environment.status.planLabel)
            }
            .popover(isPresented: $showUsageIntro, arrowEdge: .bottom) {
                UsageIntroView {
                    usage.enabled = true
                    showUsageIntro = false
                    showUsage = true
                }
            }
            Button {
                if !showEnvironment { environment.refresh() }
                showEnvironment.toggle()
            } label: {
                Image(systemName: "person.crop.circle")
            }
            .buttonStyle(.borderless)
            .help("Claude Code account & lifetime usage")
            .popover(isPresented: $showEnvironment, arrowEdge: .bottom) {
                EnvironmentView(status: environment.status)
            }
            Button {
                showLegend.toggle()
            } label: {
                Image(systemName: "questionmark.circle")
            }
            .buttonStyle(.borderless)
            .help("What the statuses mean")
            .popover(isPresented: $showLegend, arrowEdge: .bottom) {
                LegendView()
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

extension UsageLimit.Severity {
    /// At-a-glance colour: green until it's worth noticing, then amber, then red.
    var tint: Color {
        switch self {
        case .normal, .unknown: return .secondary
        case .warning:          return .orange
        case .critical:         return .red
        }
    }
    /// Bar fill (distinct from the icon tint, which stays subtle when normal).
    var barColor: Color {
        switch self {
        case .normal, .unknown: return .accentColor
        case .warning:          return .orange
        case .critical:         return .red
        }
    }
}

/// Plan-usage popover: the session and weekly bars from Claude's Settings ▸ Usage.
struct UsageView: View {
    @ObservedObject var usage: UsageStore
    /// The account's plan (Pro / Max 5× / Team …), read locally; nil if unknown.
    var plan: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Plan usage").font(.headline)
                if let plan {
                    Text(plan)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 7).padding(.vertical, 2)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                }
                Spacer()
                Button { usage.refresh(interactive: true) } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .disabled(usage.isLoading)
                    .help("Refresh")
            }

            // A problem shows as a notice on top — it never hides the stored
            // numbers below, so a rate-limit or a dropped connection still leaves
            // you looking at the last known usage (with its timestamp).
            if let err = usage.lastError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: usage.needsReauth ? "person.badge.key" : "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange).font(.caption)
                    // Message in the primary label colour so it's legible on the
                    // popover grey; orange stays as the icon + banner tint.
                    Text(err).font(.caption).foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button(usage.needsReauth ? "Reconnect" : "Try again") { usage.reconnect() }
                        .controlSize(.small)
                        .disabled(usage.isLoading)
                    Button { usage.dismissError() } label: { Image(systemName: "xmark") }
                        .buttonStyle(.borderless)
                        .help("Dismiss")
                }
                .padding(8)
                .background(Color.orange.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.orange.opacity(0.35)))
            }

            if !usage.snapshot.limits.isEmpty {
                ForEach(usage.snapshot.limits) { limit in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(limit.title).font(.subheadline)
                            Spacer()
                            Text("\(limit.percent)%")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(limit.severity.barColor)
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.secondary.opacity(0.2))
                                Capsule().fill(limit.severity.barColor)
                                    .frame(width: geo.size.width * min(1, Double(limit.percent) / 100))
                            }
                        }
                        .frame(height: 6)
                        if let reset = limit.resetsAt {
                            Text("Resets \(reset, format: resetFormat(reset))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        if limit.group == "session" {
                            BurnRateLine(outlook: usage.burnOutlook, offList: usage.offList)
                        }
                    }
                }
                HStack(spacing: 4) {
                    // Activity-pause note only; a deny/error is already explained
                    // by the notice above.
                    if usage.isPaused, usage.lastError == nil {
                        Image(systemName: "pause.circle").font(.caption2)
                        Text("Paused — no recent activity.").font(.caption2)
                    }
                    if let at = usage.snapshot.fetchedAt {
                        Text("Updated \(at, style: .relative) ago").font(.caption2)
                    }
                }
                .foregroundStyle(.tertiary)
            } else if usage.lastError == nil {
                Text(usage.isLoading ? "Loading…" : "No usage data.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    /// Show a time-of-day for a same-day reset, else weekday + time.
    private func resetFormat(_ date: Date) -> Date.FormatStyle {
        let sameDay = Calendar.current.isDate(date, inSameDayAs: Date())
        return sameDay
            ? .dateTime.hour().minute()
            : .dateTime.weekday(.abbreviated).hour().minute()
    }
}

/// The recent-rate projection under the session bar: how fast you're burning the
/// window *now* and whether, at that rate, you'd hit the cap before it resets.
struct BurnRateLine: View {
    let outlook: BurnOutlook
    /// Off-list split of the account burn; its residual is shown inline as a
    /// parenthetical on the rate — but only when it's a meaningful amount.
    var offList: OffListEstimate? = nil

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption2)
            Text(text).font(.caption2)
        }
        .foregroundStyle(tint)
        .help(helpText)
    }

    private static func rate(_ r: Double) -> String {
        r < 1 ? "<1%/h" : "\(Int(r.rounded()))%/h"
    }
    private static func dur(_ t: TimeInterval) -> String {
        let m = Int((t / 60).rounded())
        if m < 60 { return "\(m)m" }
        let h = m / 60, rem = m % 60
        return rem == 0 ? "\(h)h" : "\(h)h\(rem)m"
    }

    /// " (3%/h off-list)" appended to the total rate — only when the residual is
    /// effective (≥ 0.5%/h). The rate itself is the whole account pool, so this
    /// says how much of it isn't the listed Code sessions.
    private var offListSuffix: String {
        guard let off = offList, off.residualPerHour >= 0.5 else { return "" }
        return " (\(Self.rate(off.residualPerHour)) off-list)"
    }

    private var helpText: String {
        guard let off = offList, off.residualPerHour >= 0.5 else { return "" }
        return String(format: "Of the account's ~%@ burn, listed Code sessions explain ~%@; the rest (~%@) is estimated to be other surfaces (desktop, web) this app can't see.",
                      Self.rate(off.accountPerHour), Self.rate(off.explainedPerHour),
                      Self.rate(off.residualPerHour))
    }

    private var text: String {
        switch outlook {
        case .measuring:
            return "Burn rate: measuring…"
        case .steady:
            return "Steady — lasts past reset"
        case .safe(let r, let proj):
            return "\(Self.rate(r))\(offListSuffix) · ~\(proj)% by reset"
        case .warning(let r, let emptyAt, let before):
            let t = emptyAt.formatted(.dateTime.hour().minute())
            return "\(Self.rate(r))\(offListSuffix) · empty ~\(t) (\(Self.dur(before)) before reset)"
        case .exhausted:
            return "Limit reached"
        }
    }

    private var icon: String {
        switch outlook {
        case .measuring:  return "hourglass"
        case .steady:     return "equal.circle"
        case .safe:       return "arrow.up.right.circle"
        case .warning:    return "exclamationmark.triangle.fill"
        case .exhausted:  return "xmark.octagon.fill"
        }
    }

    private var tint: Color {
        switch outlook {
        case .warning, .exhausted: return .orange
        default:                   return .secondary
        }
    }
}

/// Shown when the gauge is tapped while usage is off — an honest heads-up about
/// what enabling does (keychain read + one network host) before it happens.
struct UsageIntroView: View {
    let onEnable: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Plan usage").font(.headline)
            Text("Show your plan's session and weekly limits in the footer — the same numbers as Claude's Settings ▸ Usage.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                Label {
                    Text("Reads your Claude Code login from the **keychain** — macOS asks the first time (choose *Always Allow*).")
                } icon: { Image(systemName: "key.fill") }
                Label {
                    Text("Fetches usage from **api.anthropic.com** — read-only; nothing about you is sent.")
                } icon: { Image(systemName: "network") }
                Label {
                    Text("Requires being signed in to Claude Code.")
                } icon: { Image(systemName: "person.crop.circle") }
            }
            .font(.caption)
            .labelStyle(.titleAndIcon)
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("Not now") { dismiss() }
                Button("Enable") { onEnable() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 2)

            Text("You can turn this off again in Settings.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(16)
        .frame(width: 320)
    }
}

/// A small popover explaining the five statuses.
struct LegendView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Statuses")
                .font(.headline)
            ForEach(SessionState.legendOrder, id: \.self) { state in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: state.symbolName)
                        .foregroundStyle(state.color)
                        .font(.system(size: 11))
                        .frame(width: 14)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(state.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(state.color)
                        Text(state.legend)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Divider()
            Label("Number of running subagents", systemImage: "person.2.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(width: 300)
    }
}

/// Account identity + lifetime usage (from ~/.claude.json + stats-cache.json).
/// The live rate-limit bars from `/status` aren't shown — that data isn't
/// stored locally (see `EnvironmentStatus`).
struct EnvironmentView: View {
    let status: EnvironmentStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !status.hasAny {
                Text("No account data").font(.headline)
                Text("Sign in to Claude Code so `~/.claude.json` is populated.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                account
                Divider()
                lifetime
                if !status.models.isEmpty {
                    Divider()
                    byModel
                }
                Text("Live rate-limit usage isn't shown — Claude Code fetches it from Anthropic and it isn't stored on disk.")
                    .font(.caption2).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private var account: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(status.displayName ?? status.email ?? "Account").font(.headline)
            if status.displayName != nil, let e = status.email {
                Text(e).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let o = status.organization { row("Organization", o) }
            if let r = status.role { row("Role", r.capitalized) }
            if let p = status.planLabel { row("Plan", p) }
        }
    }

    private var lifetime: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Lifetime").font(.subheadline.weight(.semibold))
            if let s = status.totalSessions { row("Sessions", "\(s)") }
            if let m = status.totalMessages { row("Messages", SessionDetailView.fmt(m)) }
            if let d = status.memberSince { row("Since", Self.month.string(from: d)) }
            if let l = status.longestSessionMessages { row("Longest", "\(l) messages") }
        }
    }

    private var byModel: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Tokens by model").font(.subheadline.weight(.semibold))
            ForEach(status.models.prefix(5)) { m in
                row(SessionDetailView.friendlyModel(m.model), SessionDetailView.fmt(m.totalTokens))
            }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label).font(.caption).foregroundStyle(.secondary)
                .frame(width: 96, alignment: .leading)
            Text(value).font(.caption)
            Spacer(minLength: 0)
        }
    }

    static let month: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "MMM yyyy"; return f
    }()
}

struct SessionRow: View {
    let session: Session
    @Binding var isExpanded: Bool
    /// This session's share of combined live-session burn (nil if not burning).
    var shareOfActive: Double? = nil
    /// Force an immediate re-parse when tapped — a manual escape hatch when a row
    /// looks stuck between the 1s poll ticks. Works on any row, not just expandable.
    var onRefresh: () -> Void = {}

    /// Whether there's detail worth expanding to.
    private var expandable: Bool { session.detail?.hasAny == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // State icon and chevron are outer siblings so they centre vertically
            // across the whole row; the text block in the middle carries the two
            // lines (name/status, then directory/vitals).
            HStack(spacing: 10) {
                Image(systemName: session.state.symbolName)
                    .foregroundStyle(session.state.color)
                    .font(.system(size: 12))

                VStack(alignment: .leading, spacing: 1) {
                    // Top line: name (left) · (subagents) · status (right).
                    HStack(spacing: 8) {
                        Text(session.displayName)
                            .font(.body)
                            .lineLimit(1)

                        Spacer(minLength: 8)

                        if session.subagentCount > 0 {
                            Label("\(session.subagentCount)", systemImage: "person.2.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .labelStyle(.titleAndIcon)
                                .help("\(session.subagentCount) subagent(s) running")
                        }

                        Text(statusLabel)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(session.state.color)
                    }

                    // Bottom line: directory (left) and the vitals (right) share one
                    // baseline, so the numbers align with the path rather than float.
                    if showBottomLine {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            if let sub = subtitle {
                                Text(sub)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            vitalsLine
                        }
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .opacity(expandable ? 1 : 0)
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .onTapGesture {
                onRefresh()
                if expandable { withAnimation(.easeInOut(duration: 0.15)) { isExpanded.toggle() } }
            }

            if isExpanded, let detail = session.detail {
                SessionDetailView(detail: detail, shareOfActive: shareOfActive)
                    .padding(.leading, 22)
                    .padding(.top, 4)
                    .padding(.bottom, 2)
            }
        }
        .opacity(session.state == .ended ? 0.6 : 1)
    }

    /// Whether the second row (directory + vitals) has anything to show.
    private var showBottomLine: Bool {
        subtitle != nil || (shareOfActive ?? 0) > 0 || session.detail?.contextPercent != nil
    }

    /// The combined "vitals" line under the name: this chat's burn share (🔥) and
    /// how full its context is toward auto-compact (gauge) — grouped so the heavy,
    /// nearly-full session is obvious without expanding. Readout only.
    @ViewBuilder private var vitalsLine: some View {
        let share = shareOfActive ?? 0
        let pct = session.detail?.contextPercent
        if share > 0 || pct != nil {
            HStack(spacing: 10) {
                if share > 0 {
                    HStack(spacing: 2) {
                        Image(systemName: "flame.fill").font(.system(size: 8))
                        Text("\(Int((share * 100).rounded()))%")
                    }
                    .foregroundStyle(Self.burnTint(share))
                    .help("Burning \(Int((share * 100).rounded()))% of recent activity across sessions")
                }
                if let pct {
                    HStack(spacing: 2) {
                        Image(systemName: Self.contextIcon(pct)).font(.system(size: 9))
                        Text("\(Int((pct * 100).rounded()))%")
                    }
                    .foregroundStyle(Self.contextTint(pct))
                    .help(contextHelp)
                }
            }
            .font(.system(size: 9, weight: .medium))
        }
    }

    private var contextHelp: String {
        guard let d = session.detail, let c = d.contextTokens else { return "" }
        guard let t = d.compactThreshold else { return "Context ~\(SessionDetailView.fmt(c)) in use" }
        let verb = d.autoCompactEnabled ? "before auto-compact" : "of the context window"
        return "Context ~\(SessionDetailView.fmt(c)) of ~\(SessionDetailView.fmt(t)) \(verb)"
    }

    /// Warm tint scaled by share so the heaviest burner reads hottest. A flame,
    /// not a warning — it signals intensity, not an error, so it stays distinct
    /// from the orange the usage burn-warning uses.
    static func burnTint(_ share: Double) -> Color {
        .orange.opacity(0.45 + 0.55 * min(1, share))
    }

    /// Calm until the context is genuinely close to the auto-compact point, then
    /// orange — a nudge that a compaction is near, not an error.
    static func contextTint(_ pct: Double) -> Color {
        pct >= 0.85 ? .orange : .secondary
    }

    /// Two arrows squeezing toward a line — the *compaction* metaphor. The percent
    /// and the orange tint carry the level, so the glyph just names what it is.
    static func contextIcon(_ pct: Double) -> String {
        "arrow.down.and.line.horizontal.and.arrow.up"
    }

    /// The status text on the right: a friendly activity phrase when working,
    /// else the state label.
    private var statusLabel: String {
        if session.state == .working, !session.activity.isEmpty {
            return Self.friendly(session.activity)
        }
        return session.state.label
    }

    /// Map a raw activity (tool name or internal marker) to a human phrase.
    static func friendly(_ activity: String) -> String {
        switch activity {
        case "subagent":                  return "Subagents"
        case "thinking":                  return "Thinking"
        case "compacting":                return "Compacting"
        case "Bash":                      return "Running command"
        case "Edit", "MultiEdit", "NotebookEdit": return "Editing"
        case "Write":                     return "Writing"
        case "Read":                      return "Reading"
        case "Grep", "Glob":              return "Searching"
        case "WebFetch", "WebSearch":     return "Browsing the web"
        case "ToolSearch":                return "Finding tools"
        case "Task", "Agent":             return "Subagents"
        case "TodoWrite":                 return "Planning"
        case "AskUserQuestion", "ExitPlanMode": return "Asking"
        default:
            // MCP tools look like "mcp__server__tool"; anything else is a tool
            // name we didn't map — fall back to a calm generic.
            return "Working"
        }
    }

    /// Second line: the working directory, home-abbreviated.
    private var subtitle: String? {
        guard let cwd = session.cwd, !cwd.isEmpty else { return nil }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return cwd.hasPrefix(home) ? "~" + cwd.dropFirst(home.count) : cwd
    }
}

/// The expandable per-session `/status`-style detail: model, CC version, branch,
/// context/output tokens, permission mode. Only rows with a value are shown.
struct SessionDetailView: View {
    let detail: SessionDetail
    /// This session's share of combined live-session burn (nil if not burning).
    var shareOfActive: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let m = detail.model { field("Model", Self.friendlyModel(m)) }
            if let v = detail.ccVersion { field("Claude Code", v) }
            if let b = detail.gitBranch { field("Branch", Self.friendlyBranch(b)) }
            if let pm = detail.permissionMode { field("Mode", Self.friendlyMode(pm)) }
            if detail.contextTokens != nil { field("Context", Self.contextText(detail)) }
            if let eta = detail.etaToNextCompactSec { field("Next compact", "~\(Self.durMin(eta))") }
            if let room = detail.compactionRoom {
                field("Compaction", Self.compactionText(detail, room: room),
                      tint: detail.compactionCyclesLeft != nil ? .orange : .primary)
            }
            if let burn = detail.burnPerMin, burn > 0 { field("Burn", Self.burnText(burn, share: shareOfActive)) }
        }
        .font(.caption)
    }

    /// "~124k / ~1.0M · 62%" when the auto-compact threshold is known, else the
    /// plain "~124k in use". Notes when auto-compact is off (no threshold to near).
    static func contextText(_ d: SessionDetail) -> String {
        guard let c = d.contextTokens else { return "" }
        guard let t = d.compactThreshold, let p = d.contextPercent else { return "~\(fmt(c)) in use" }
        // "est." when the threshold is borrowed from another chat of the same model
        // (this chat hasn't compacted yet) — the % is an estimate, and when the chat
        // has already run past the borrowed value the threshold shown is its own
        // demonstrated floor, not a measured limit.
        var suffix = ""
        if d.thresholdProvisional { suffix += " · est." }
        if !d.autoCompactEnabled { suffix += " · auto-compact off" }
        return "~\(fmt(c)) / ~\(fmt(t)) · \(Int((p * 100).rounded()))%\(suffix)"
    }

    /// Working room per compaction cycle, or a warning when that room is shrinking
    /// toward the threshold across cycles (the chat approaching its practical limit).
    static func compactionText(_ d: SessionDetail, room: Int) -> String {
        if let cyc = d.compactionCyclesLeft {
            let n = cyc < 1 ? "<1" : "\(Int(cyc.rounded()))"
            return "⚠︎ room shrinking · ~\(n) cycle\(cyc.rounded() == 1 ? "" : "s") left"
        }
        return "~\(fmt(room)) room/cycle · stable"
    }

    /// Seconds → "18 min" / "1h20m".
    static func durMin(_ sec: Double) -> String {
        let m = max(0, Int((sec / 60).rounded()))
        if m < 60 { return "\(m) min" }
        let h = m / 60, r = m % 60
        return r == 0 ? "\(h)h" : "\(h)h\(r)m"
    }

    /// "79% of active · ~4.2k/min" — a relative throughput index (weighted
    /// effective tokens), never a plan-% or cost. Leads with the share (the
    /// meaningful cross-session signal); the rate is supporting detail. `share`
    /// is of *listed* CC sessions only — desktop/web burn is invisible here.
    static func burnText(_ perMin: Double, share: Double?) -> String {
        let rate = "~\(fmt(Int(perMin.rounded())))/min"
        guard let share, share > 0 else { return rate }
        return "\(Int((share * 100).rounded()))% of active · \(rate)"
    }

    private func field(_ label: String, _ value: String, tint: Color = .primary) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .foregroundStyle(.secondary)
                .frame(width: 80, alignment: .leading)
            Text(value)
                .foregroundStyle(tint)
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
    }

    /// 193591 → "194k", 2859 → "2.9k", 640 → "640", 1_200_000 → "1.2M".
    static func fmt(_ n: Int) -> String {
        if n < 1000 { return "\(n)" }
        if n < 1_000_000 {
            let k = Double(n) / 1000
            return k < 10 ? String(format: "%.1fk", k) : "\(Int(k.rounded()))k"
        }
        if n < 1_000_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        return String(format: "%.1fB", Double(n) / 1_000_000_000)
    }

    /// "claude-opus-4-8" → "Opus 4.8"; falls back to a title-cased id.
    static func friendlyModel(_ id: String) -> String {
        var s = id
        if s.hasPrefix("claude-") { s.removeFirst("claude-".count) }
        // Drop trailing date stamps like "20251001".
        let comps: [String] = s.split(separator: "-").map(String.init)
            .filter { !($0.count == 8 && $0.allSatisfy(\.isNumber)) }
        guard let family = comps.first else { return id }
        let version = comps.dropFirst().joined(separator: ".")
        let name = family.prefix(1).uppercased() + family.dropFirst()
        return version.isEmpty ? name : "\(name) \(version)"
    }

    static func friendlyBranch(_ b: String) -> String {
        // Git emits the literal "HEAD" both for a genuinely detached HEAD and
        // when the session isn't rooted in a git repo (Claude Code's fallback
        // string). The transcript can't tell the two apart, so don't assert
        // "detached HEAD" — show a neutral placeholder instead.
        b == "HEAD" ? "-" : b
    }

    static func friendlyMode(_ m: String) -> String {
        switch m {
        case "default":           return "Default"
        case "acceptEdits":       return "Accept edits"
        case "plan":              return "Plan mode"
        case "bypassPermissions": return "Bypass permissions"
        default:                  return m
        }
    }
}
