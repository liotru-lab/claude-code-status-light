import Foundation

/// Where Claude Code *actually* auto-compacts, learned from the transcript rather
/// than guessed.
///
/// Every `compact_boundary` system line with `trigger: "auto"` carries the context
/// size at which Code fired the compaction (`compactMetadata.preTokens`) — the
/// real threshold. It is **not** a fixed constant: it's user-configurable (Code
/// prompts to change it, and we've seen one session move between ~400k and ~1M),
/// and it also differs per model. So we keep the **most recent** observation per
/// model — recency beats smoothing, because the point is to track the current
/// setting, not average over old ones.
///
/// Shared across sessions (keyed by model) so a brand-new chat can borrow the
/// threshold observed in another chat on the same model, instead of showing
/// nothing until its own first compaction. File-backed in our own Application
/// Support dir (`compact-thresholds.json`) so a clean uninstall removes it.
final class CompactThresholdStore {
    static let shared = CompactThresholdStore()

    private struct Entry: Codable { var preTokens: Int; var at: Double } // at = epoch seconds
    private var byModel: [String: Entry] = [:]
    private let lock = NSLock()
    private let url: URL
    private var loaded = false

    init(url: URL? = nil) {
        self.url = url ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("CCStatusLight/compact-thresholds.json")
    }

    private func loadIfNeeded() {
        guard !loaded else { return }
        loaded = true
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            byModel = decoded
        }
    }

    /// Record an observed auto-compaction point for a model. Most-recent wins; an
    /// out-of-order (older) observation is ignored.
    func record(model: String, preTokens: Int, at: Date = Date()) {
        guard preTokens > 0, !model.isEmpty else { return }
        let ts = at.timeIntervalSince1970
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        if let existing = byModel[model], existing.at > ts { return }
        byModel[model] = Entry(preTokens: preTokens, at: ts)
        save()
    }

    /// The most-recently observed auto-compact threshold for a model, if any.
    func threshold(for model: String?) -> Int? {
        guard let model, !model.isEmpty else { return nil }
        lock.lock(); defer { lock.unlock() }
        loadIfNeeded()
        return byModel[model]?.preTokens
    }

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(byModel) {
            try? data.write(to: url, options: .atomic)
        }
    }
}

/// Read-only peek at Claude Code's own `~/.claude/settings.json`. We only read it,
/// never write it (an anti-pattern for this app). Currently just `autoCompactEnabled`,
/// which decides whether the context readout is framed as "to auto-compact" or
/// plainly "of context window". Cached for the process lifetime — the toggle is
/// rare, and an app restart re-reads it.
enum ClaudeSettings {
    private static var cachedAutoCompact: Bool?

    static func autoCompactEnabled() -> Bool {
        if let cached = cachedAutoCompact { return cached }
        var value = true // Code auto-compacts unless explicitly turned off.
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/settings.json")
        if let data = try? Data(contentsOf: url),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let flag = obj["autoCompactEnabled"] as? Bool {
            value = flag
        }
        cachedAutoCompact = value
        return value
    }
}
