import Foundation

/// 某个词频带的已观测统计（数据库侧）。
public struct BandStat: Sendable, Equatable {
    /// 词频带：1 = 最高频 1k 带 … 25 = 25k 带；0 = 表外。
    public let band: Int
    /// 已观测且有后验的唯一词族数（不是 lemma 数）。
    public let observedCount: Int
    /// 已观测词族的成员平均后验之和；不是全词族掌握率。
    public let sumBelief: Double

    public init(band: Int, observedCount: Int, sumBelief: Double) {
        self.band = band
        self.observedCount = observedCount
        self.sumBelief = sumBelief
    }
}

/// 某个词频带的覆盖率（画像侧）。
public struct BandCoverage: Sendable, Equatable, Identifiable {
    public var id: Int { band }
    public let band: Int
    public let totalFamilies: Int
    public let observedFamilies: Int
    public let meanBelief: Double
    public let estimatedKnownFamilies: Double

    public init(band: Int, totalFamilies: Int, observedFamilies: Int,
                meanBelief: Double, estimatedKnownFamilies: Double) {
        self.band = band
        self.totalFamilies = totalFamilies
        self.observedFamilies = observedFamilies
        self.meanBelief = meanBelief
        self.estimatedKnownFamilies = estimatedKnownFamilies
    }

    /// Legacy name: observed posterior mass / reference size, not reading coverage.
    public var coverage: Double? {
        guard totalFamilies > 0 else { return nil }
        return min(1, max(0, estimatedKnownFamilies / Double(totalFamilies)))
    }

    /// Fraction of reference families with any learner evidence, not recognition accuracy.
    public var sampleCoverage: Double? {
        guard totalFamilies > 0 else { return nil }
        return min(1, Double(observedFamilies) / Double(totalFamilies))
    }
}

/// Observed vocabulary evidence, not a population vocabulary-size estimate.
public struct VocabularyProfile: Sendable, Equatable {
    public let bands: [BandCoverage]
    public let estimatedKnownTotal: Double
    public let totalFamilies: Int
    public var observedFamilies: Int { bands.reduce(0) { $0 + $1.observedFamilies } }
    /// Compatibility alias of estimatedKnownTotal; current meaning is observed signal only.
    public var observedSignalTotal: Double { estimatedKnownTotal }

    public init(bands: [BandCoverage], estimatedKnownTotal: Double, totalFamilies: Int) {
        self.bands = bands
        self.estimatedKnownTotal = estimatedKnownTotal
        self.totalFamilies = totalFamilies
    }
}

/// Reports only the supported observations. Self-selected reading, lookup and
/// study words are not a representative sample, regardless of the sample size.
/// Do not extrapolate these data to population vocabulary size, CEFR, or text coverage.
public enum VocabularyProfileBuilder {
    private struct FamilyKey: Hashable {
        let band: Int
        let rank: Int
    }

    /// Group observations by the actual reference family identity. A family with
    /// multiple observed member lemmas contributes once, with mean member belief.
    /// Mean member belief is a descriptive score, not a calibrated family mastery probability.
    /// Unmapped / rank-zero / other-source lemmas cannot be counted in this reference.
    static func bandStats(
        beliefs: [EntityID: Double],
        frequencies: [EntityID: GraphQueries.LemmaFrequencyRow],
        source: String?
    ) -> [BandStat] {
        guard let source else { return [] }
        var family: [FamilyKey: (count: Int, sum: Double)] = [:]
        for (lemmaId, belief) in beliefs {
            guard let frequency = frequencies[lemmaId],
                  frequency.source == source, frequency.band > 0, frequency.freqRank > 0,
                  belief.isFinite, (0...1).contains(belief) else { continue }
            let key = FamilyKey(band: frequency.band, rank: frequency.freqRank)
            var entry = family[key] ?? (count: 0, sum: 0)
            entry.count += 1
            entry.sum += belief
            family[key] = entry
        }
        var bands: [Int: (count: Int, sum: Double)] = [:]
        for (key, value) in family {
            var entry = bands[key.band] ?? (count: 0, sum: 0)
            entry.count += 1
            entry.sum += value.sum / Double(value.count)
            bands[key.band] = entry
        }
        return bands.keys.sorted().map { band in
            let entry = bands[band]!
            return BandStat(band: band, observedCount: entry.count, sumBelief: entry.sum)
        }
    }

    public static func build(bandStats: [BandStat],
                             bandFamilyCounts: [Int: Int]) -> VocabularyProfile {
        let observedByBand = Dictionary(
            uniqueKeysWithValues: bandStats.map { ($0.band, $0) })
        let allBands = Set(observedByBand.keys).union(bandFamilyCounts.keys).sorted()

        var coverage: [BandCoverage] = []
        var observedSignal = 0.0
        var totalFamilies = 0

        for band in allBands {
            let total = bandFamilyCounts[band] ?? 0
            let stat = observedByBand[band]
            let observed = stat?.observedCount ?? 0
            let sumBelief = stat?.sumBelief ?? 0
            let meanBelief = observed > 0 ? sumBelief / Double(observed) : 0

            coverage.append(BandCoverage(
                band: band,
                totalFamilies: total,
                observedFamilies: observed,
                meanBelief: meanBelief,
                estimatedKnownFamilies: sumBelief))
            observedSignal += sumBelief
            totalFamilies += total
        }

        return VocabularyProfile(bands: coverage,
                                 estimatedKnownTotal: observedSignal,
                                 totalFamilies: totalFamilies)
    }
}
