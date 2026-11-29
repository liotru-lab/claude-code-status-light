import Foundation

/// How much of the account burn is NOT explained by listed Claude Code sessions —
/// i.e. the invisible desktop / web / other usage, as a residual. All in %/h of
/// the session window. An **estimate** (see OffListCalibrator), never exact.
struct OffListEstimate: Equatable {
    var accountPerHour: Double     // account session-%/h (from BurnRateTracker)
    var explainedPerHour: Double   // k × Σ eff-tokens/min of listed sessions
    var residualPerHour: Double    // max(0, account − explained) → off-list
}

/// Calibrates the conversion `k` (%/h of the session window per eff-token/min of
/// listed CC burn) from observed pairs, then splits the account burn into an
/// explained part (listed sessions) and a residual (off-list).
///
/// Uses the **lower envelope** so concurrent desktop/web usage isn't absorbed into
/// `k`: at any moment `account%/h = k·Σeff + offlist%/h ≥ k·Σeff`, so the smallest
/// `account%/h ÷ Σeff` ratios are the desktop-leanest and best approximate the
/// pure-CC conversion. Deliberately conservative — if desktop is *always* on at
/// some baseline, `k` is slightly high and the residual slightly low (documented).
struct OffListCalibrator {
    struct Pair: Codable { let eff: Double; let pph: Double }  // Σeff/min, account %/h

    private(set) var pairs: [Pair] = []
    private let fileURL: URL
    private let maxPairs = 400
    private let minPairs = 8
    /// Near-idle samples make the ratio explode (tiny Σeff), so ignore them.
    private let effFloor = 500.0
    /// Low percentile of the ratios — the lower envelope, but not the lone min
    /// (which could be a timing fluke where Σeff spiked before account%/h caught up).
    private let envelopePercentile = 0.15

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first!
        return base
            .appendingPathComponent("CCStatusLight", isDirectory: true)
            .appendingPathComponent("offlist-calibration.json")
    }

    init(fileURL: URL = OffListCalibrator.defaultURL) {
        self.fileURL = fileURL
        load()
    }

    /// Record one observed pair (ignored when near-idle or the account isn't burning).
    mutating func record(effPerMin: Double, accountPerHour: Double) {
        guard effPerMin >= effFloor, accountPerHour > 0 else { return }
        pairs.append(Pair(eff: effPerMin, pph: accountPerHour))
        if pairs.count > maxPairs { pairs.removeFirst(pairs.count - maxPairs) }
        save()
    }

    /// %/h per eff-token/min — a low percentile of per-pair ratios, or nil until
    /// there are enough pairs to trust it.
    var k: Double? {
        guard pairs.count >= minPairs else { return nil }
        let ratios = pairs.map { $0.pph / $0.eff }.sorted()
        let idx = max(0, min(ratios.count - 1,
                             Int((Double(ratios.count - 1) * envelopePercentile).rounded())))
        return ratios[idx]
    }

    /// Split the current account burn into explained (listed) + residual (off-list),
    /// or nil until calibrated / when the account isn't burning.
    func estimate(effPerMin: Double, accountPerHour: Double) -> OffListEstimate? {
        guard let k, accountPerHour > 0 else { return nil }
        let explained = min(accountPerHour, max(0, k * effPerMin))
        return OffListEstimate(accountPerHour: accountPerHour,
                               explainedPerHour: explained,
                               residualPerHour: max(0, accountPerHour - explained))
    }

    private mutating func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let p = try? JSONDecoder().decode([Pair].self, from: data) else { return }
        pairs = p
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(pairs) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
