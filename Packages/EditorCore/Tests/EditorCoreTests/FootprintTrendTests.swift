import Testing
@testable import EditorCore

@Suite struct FootprintTrendTests {
    /// One sample a minute for `minutes`, footprint from `f(minute)`.
    func trend(_ minutes: Int, warmup: Double = 0, _ f: (Double) -> Double) -> FootprintTrend {
        let t = (0..<minutes).map { Double($0) * 60 }
        return FootprintTrend(times: t, megabytes: t.map { f($0 / 60) }, warmup: warmup)
    }

    @Test func flatWithNoiseIsFlat() {
        let tr = trend(60) { m in 40 + (Int(m) % 3 == 0 ? 0.4 : -0.3) }
        #expect(abs(tr.slopeMBPerHour) < 0.5)
        #expect(tr.isFlat(toleranceMB: 2))
    }

    @Test func steadyLeakIsNotFlat() {
        let tr = trend(60) { m in 40 + m * 0.1 }      // 6 MB per hour
        #expect(abs(tr.slopeMBPerHour - 6) < 0.01)
        #expect(tr.growthMB > 4)
        #expect(!tr.isFlat(toleranceMB: 2))
    }

    @Test func warmupIsIgnored() {
        // Caches fill during the first 5 minutes, then nothing grows.
        let tr = trend(30, warmup: 300) { m in m < 5 ? 30 + m * 2 : 40 }
        #expect(tr.times.first == 300)
        #expect(tr.growthMB == 0)
        #expect(tr.isFlat(toleranceMB: 1))
        #expect(!trend(30) { m in m < 5 ? 30 + m * 2 : 40 }.isFlat(toleranceMB: 1))
    }

    @Test func lateRampCaughtByMedians() {
        // Flat, then a jump that stays: the slope alone is diluted, the last-quarter median is not.
        let tr = trend(40) { m in m < 30 ? 40 : 45 }
        #expect(tr.growthMB == 5)
        #expect(!tr.isFlat(toleranceMB: 2))
    }

    @Test func tooFewSamplesAreNotAVerdict() {
        let tr = FootprintTrend(times: [0, 60, 120], megabytes: [40, 40, 40], warmup: 0)
        #expect(!tr.isFlat(toleranceMB: 2))
        #expect(FootprintTrend(times: [], megabytes: [], warmup: 0).growthMB == 0)
    }
}
