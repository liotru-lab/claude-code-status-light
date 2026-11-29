import Foundation

/// One timestamped reading of the session-window usage percent.
struct UsageSample: Codable, Equatable {
    let at: Date
    let percent: Int
}

/// Persisted history for the session (5-hour) window: recent samples plus the
/// reset time they belong to. Small, lives in our own app-support dir.
struct BurnHistory: Codable {
    var samples: [UsageSample] = []
    var resetsAt: Date?
}

/// The projection for the current session window, derived from the **recent**
/// burn rate — deliberately not the window average, because usage ebbs and flows
/// within a 5-hour window (a burst must show up fast, and tapering must relax it
/// just as fast).
enum BurnOutlook: Equatable {
    /// Not enough recent signal yet to trust a slope.
    case measuring
    /// Recent rate ≈ 0 (idle) — won't run out before reset.
    case steady(ratePerHour: Double)
    /// At the recent rate, reaches reset with headroom to spare.
    case safe(ratePerHour: Double, projectedPercentAtReset: Int)
    /// At the recent rate, hits the cap before reset.
    case warning(ratePerHour: Double, emptyAt: Date, beforeReset: TimeInterval)
    /// Already at or over the cap.
    case exhausted
}

/// Keeps the session-usage sample history and derives a recent burn rate
/// (trailing-window least-squares slope, %/hour) and an exhaustion-vs-reset
/// projection. All in percent/time — the usage endpoint exposes only percent,
/// never raw token counts, which is all the "before/after reset" question needs.
struct BurnRateTracker {
    private(set) var history = BurnHistory()
    private let fileURL: URL

    /// Cap on retained samples (~8h at the 4-min default cadence) — enough to
    /// span a whole session window, cheap to persist.
    private let maxSamples = 120
    /// A trustworthy recent slope needs at least this many points spanning at
    /// least this long (guards against a single jump reading as a steep rate).
    private let minSamples = 3
    private let minSpan: TimeInterval = 8 * 60

    /// Trailing window the recent rate is measured over — user-configurable.
    static let windowKey = "burnRateWindowMinutes"
    static let windowChoices = [15, 30, 45, 60]
    static var windowMinutes: Int {
        let v = UserDefaults.standard.object(forKey: windowKey) as? Int
        return (v.map { windowChoices.contains($0) } ?? false) ? v! : 30
    }

    /// Default location: alongside the other app state, in our own dir.
    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first!
        return base
            .appendingPathComponent("CCStatusLight", isDirectory: true)
            .appendingPathComponent("usage-history.json")
    }

    var samples: [UsageSample] { history.samples }
    var resetsAt: Date? { history.resetsAt }

    init(fileURL: URL = BurnRateTracker.defaultURL) {
        self.fileURL = fileURL
        load()
    }

    /// Record a new session reading. A reset boundary — the percent dropping, or
    /// a new `resets_at` — segments the history so the rate never spans a reset
    /// (which would otherwise read as a large negative or a diluted slope).
    mutating func record(percent: Int, resetsAt: Date?, at now: Date = Date()) {
        let resetRolled: Bool = {
            guard let new = resetsAt, let old = history.resetsAt else { return false }
            return abs(new.timeIntervalSince(old)) > 60   // a different window
        }()
        if let last = history.samples.last, percent < last.percent - 1 || resetRolled {
            history.samples.removeAll()
        }
        history.resetsAt = resetsAt
        history.samples.append(UsageSample(at: now, percent: percent))
        if history.samples.count > maxSamples {
            history.samples.removeFirst(history.samples.count - maxSamples)
        }
        save()
    }

    /// Recent %/hour over the trailing window, or nil if there isn't enough yet.
    func recentRatePerHour(now: Date = Date()) -> Double? {
        let window = TimeInterval(Self.windowMinutes * 60)
        let recent = history.samples.filter { now.timeIntervalSince($0.at) <= window }
        guard recent.count >= minSamples,
              let first = recent.first, let last = recent.last,
              last.at.timeIntervalSince(first.at) >= minSpan else { return nil }

        // Least-squares slope of percent vs hours.
        let t0 = first.at.timeIntervalSince1970
        let xs = recent.map { ($0.at.timeIntervalSince1970 - t0) / 3600.0 }
        let ys = recent.map { Double($0.percent) }
        let n = Double(recent.count)
        let sx = xs.reduce(0, +), sy = ys.reduce(0, +)
        let sxx = zip(xs, xs).map(*).reduce(0, +)
        let sxy = zip(xs, ys).map(*).reduce(0, +)
        let denom = n * sxx - sx * sx
        guard abs(denom) > 1e-9 else { return nil }
        return (n * sxy - sx * sy) / denom
    }

    /// Project exhaustion against the reset for the given current reading.
    func outlook(currentPercent: Int, resetsAt: Date?, now: Date = Date()) -> BurnOutlook {
        if currentPercent >= 100 { return .exhausted }
        guard let rate = recentRatePerHour(now: now) else { return .measuring }
        if rate <= 0.5 { return .steady(ratePerHour: max(0, rate)) }

        let remaining = Double(100 - currentPercent)
        let emptyAt = now.addingTimeInterval(remaining / rate * 3600)

        guard let reset = resetsAt else {
            return .safe(ratePerHour: rate, projectedPercentAtReset: 100)
        }
        if emptyAt < reset {
            return .warning(ratePerHour: rate, emptyAt: emptyAt,
                            beforeReset: reset.timeIntervalSince(emptyAt))
        }
        let hoursToReset = max(0, reset.timeIntervalSince(now)) / 3600
        let projected = min(100, currentPercent + Int((rate * hoursToReset).rounded()))
        return .safe(ratePerHour: rate, projectedPercentAtReset: projected)
    }

    /// Convenience: outlook for the latest recorded sample (used by the harness).
    func currentOutlook(now: Date = Date()) -> BurnOutlook {
        guard let last = history.samples.last else { return .measuring }
        return outlook(currentPercent: last.percent, resetsAt: history.resetsAt, now: now)
    }

    private mutating func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        if let h = try? dec.decode(BurnHistory.self, from: data) { history = h }
    }

    private func save() {
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(history) else { return }
        try? FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: fileURL, options: .atomic)
    }
}
