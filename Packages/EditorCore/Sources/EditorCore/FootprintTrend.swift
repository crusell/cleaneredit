/// Soak-test verdict (PLAN 7 "Soak test", 9 "Memory creep"): is the footprint flat over a long run?
///
/// Samples taken during warm-up (caches filling) are ignored. The rest are judged two ways, both against the same
/// tolerance: the growth between the median of the first and the last quarter of the samples, and the least-squares
/// slope projected over the judged span. Either alone is fooled: medians by a slow ramp that ends in a plateau
/// of noise, the slope by one late spike.
public struct FootprintTrend: Sendable, Equatable {
    /// Seconds since the start of the run, and footprint in MB, of the judged samples (after warm-up).
    public let times: [Double]
    public let megabytes: [Double]

    public init(times: [Double], megabytes: [Double], warmup: Double) {
        precondition(times.count == megabytes.count)
        let kept = zip(times, megabytes).filter { $0.0 >= warmup }
        self.times = kept.map(\.0)
        self.megabytes = kept.map(\.1)
    }

    /// Least-squares slope in MB per hour (0 with fewer than two samples).
    public var slopeMBPerHour: Double {
        let n = Double(times.count)
        guard times.count >= 2 else { return 0 }
        let mt = times.reduce(0, +) / n, mm = megabytes.reduce(0, +) / n
        var num = 0.0, den = 0.0
        for (t, m) in zip(times, megabytes) { num += (t - mt) * (m - mm); den += (t - mt) * (t - mt) }
        return den == 0 ? 0 : num / den * 3600
    }

    /// Median of the last quarter minus median of the first quarter (at least one sample each).
    public var growthMB: Double {
        guard !megabytes.isEmpty else { return 0 }
        let q = max(1, megabytes.count / 4)
        return Self.median(megabytes.suffix(q)) - Self.median(megabytes.prefix(q))
    }

    /// Growth the slope predicts over the judged span.
    public var projectedGrowthMB: Double {
        guard let first = times.first, let last = times.last else { return 0 }
        return slopeMBPerHour * (last - first) / 3600
    }

    /// Flat: at least four judged samples, and neither measure of growth exceeds `toleranceMB`.
    public func isFlat(toleranceMB: Double) -> Bool {
        megabytes.count >= 4 && growthMB <= toleranceMB && projectedGrowthMB <= toleranceMB
    }

    static func median(_ v: some Collection<Double>) -> Double {
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}
