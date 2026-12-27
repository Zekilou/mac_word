import XCTest
@testable import WordRecitingCore
@testable import WordRecitingUI

final class VocabularyProfileBuilderTests: XCTestCase {

    /// 小样本不外推，只统计已观测词族。
    func testSmallSampleBandIsNotExtrapolated() {
        let profile = VocabularyProfileBuilder.build(
            bandStats: [BandStat(band: 1, observedCount: 2, sumBelief: 1.8)],
            bandFamilyCounts: [1: 10])

        let band1 = profile.bands[0]
        XCTAssertEqual(band1.totalFamilies, 10)
        XCTAssertEqual(band1.observedFamilies, 2)
        XCTAssertEqual(band1.meanBelief, 0.9, accuracy: 0.0001)
        XCTAssertEqual(band1.estimatedKnownFamilies, 1.8, accuracy: 0.0001)
        XCTAssertEqual(profile.estimatedKnownTotal, 1.8, accuracy: 0.0001)
        XCTAssertEqual(profile.totalFamilies, 10)
    }

    func testBandsAreSortedAscending() {
        let profile = VocabularyProfileBuilder.build(
            bandStats: [BandStat(band: 3, observedCount: 1, sumBelief: 0.5)],
            bandFamilyCounts: [1: 5, 3: 5])
        XCTAssertEqual(profile.bands.map(\.band), [1, 3])
    }

    func testBandWithoutFrequencyTableStillAppears() {
        let profile = VocabularyProfileBuilder.build(
            bandStats: [BandStat(band: 2, observedCount: 1, sumBelief: 0.4)],
            bandFamilyCounts: [:])
        XCTAssertEqual(profile.bands.count, 1)
        XCTAssertEqual(profile.bands[0].totalFamilies, 0)
        XCTAssertEqual(profile.bands[0].estimatedKnownFamilies, 0.4, accuracy: 0.0001)
        XCTAssertNil(profile.bands[0].coverage)
    }

    func testEmptyInput() {
        let profile = VocabularyProfileBuilder.build(bandStats: [], bandFamilyCounts: [:])
        XCTAssertTrue(profile.bands.isEmpty)
        XCTAssertEqual(profile.estimatedKnownTotal, 0, accuracy: 0.0001)
    }

    /// Larger self-selected samples are not representative either.
    func testNeverExtrapolatesSelfSelectedObservations() {
        let profile = VocabularyProfileBuilder.build(
            bandStats: [BandStat(band: 1, observedCount: 100, sumBelief: 50)],
            bandFamilyCounts: [1: 200])

        XCTAssertEqual(profile.observedSignalTotal, 50, accuracy: 0.0001)
        XCTAssertEqual(profile.observedFamilies, 100)
        XCTAssertEqual(profile.bands[0].sampleCoverage ?? -1, 0.5, accuracy: 0.0001)
    }

    /// 没有观测的带不贡献任何词汇量（哪怕词表里有 1000 个词族）。
    func testUnobservedBandContributesNothing() throws {
        let profile = VocabularyProfileBuilder.build(
            bandStats: [BandStat(band: 1, observedCount: 1, sumBelief: 0.9)],
            bandFamilyCounts: [1: 10, 2: 1000])

        let band2 = try XCTUnwrap(profile.bands.first { $0.band == 2 })
        XCTAssertEqual(band2.estimatedKnownFamilies, 0, accuracy: 0.0001)
        XCTAssertEqual(profile.estimatedKnownTotal, 0.9, accuracy: 0.0001)
    }
    func testThirtySelfSelectedKnownWordsDoNotClaimRemaining970Families() {
        let profile = VocabularyProfileBuilder.build(
            bandStats: [BandStat(band: 1, observedCount: 30, sumBelief: 30)],
            bandFamilyCounts: [1: 1000])
        XCTAssertEqual(profile.observedSignalTotal, 30)
        XCTAssertEqual(profile.observedFamilies, 30)
        XCTAssertEqual(profile.bands[0].sampleCoverage ?? 0, 0.03, accuracy: 0.0001)
    }

    func testFamilyIdentityDedupAndReferenceSourceFiltering() throws {
        let frequencies: [EntityID: GraphQueries.LemmaFrequencyRow] = [
            "a": .init(band: 1, freqRank: 25, source: "fixture"),
            "b": .init(band: 1, freqRank: 25, source: "fixture"),
            "c": .init(band: 1, freqRank: 42, source: "fixture"),
            "other": .init(band: 1, freqRank: 43, source: "other-corpus"),
            "rankless": .init(band: 1, freqRank: 0, source: "fixture"),
            "no-evidence": .init(band: 2, freqRank: 2001, source: "fixture"),
        ]
        let stats = VocabularyProfileBuilder.bandStats(
            beliefs: ["a": 0.9, "b": 0.1, "c": 1, "other": 1, "rankless": 1, "oov": 1],
            frequencies: frequencies, source: "fixture")
        XCTAssertEqual(stats.count, 1)
        let band = try XCTUnwrap(stats.first)
        XCTAssertEqual(band.observedCount, 2)
        XCTAssertEqual(band.sumBelief, 1.5, accuracy: 0.0001)
        XCTAssertTrue(VocabularyProfileBuilder.bandStats(
            beliefs: ["a": 0.9], frequencies: frequencies, source: nil).isEmpty)
    }
}
