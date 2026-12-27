import XCTest
@testable import WordRecitingCore
@testable import WordRecitingUI

final class MasterySystemTests: XCTestCase {
    private var appDB: AppDatabase!
    private var world: World!

    override func setUpWithError() throws {
        appDB = try AppDatabase.inMemory()
        world = World(database: appDB)
    }

    private func makeLemma(_ id: String, _ text: String) throws {
        try world.registry.insertNode(id: id, kind: .lemma, createdAt: Date())
        try world.registry.upsertComponent(TextComponent(
            entityId: id, textA: text, textB: nil, language: nil))
    }

    private func record(_ lemmaIds: [EntityID], _ region: RegionRef, _ kind: WordEventKind,
                        trust: Double? = nil) throws {
        try world.run(RegionSystem(), context: .record(
            lemmaIds: lemmaIds, region: region, kind: kind, trust: trust, detail: nil))
    }

    private func belief(_ lemmaId: String) throws -> MasteryBeliefComponent? {
        try world.registry.fetchComponents(for: lemmaId, table: "comp_mastery_belief")
    }

    func testNoEventsWritesNoComponent() throws {
        try makeLemma("L1", "abandon")
        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))
        XCTAssertNil(try belief("L1"))
    }

    func testRecomputeFromEventStream() throws {
        try makeLemma("L1", "abandon")
        try record(["L1"], .dictionary(), .markUnknown, trust: 1.0)
        try record(["L1"], .dictionary(), .markUnknown, trust: 1.0)

        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))

        let result = try XCTUnwrap(try belief("L1"))
        XCTAssertLessThan(result.belief, 0.30)
        XCTAssertEqual(result.opportunities, 2)
        XCTAssertEqual(result.paramsVersion, BKTParameters.default.version)
        XCTAssertNotNil(result.lastEventAt)
    }

    func testMarkKnownRaisesAbovePrior() throws {
        try makeLemma("L1", "abandon")
        try record(["L1"], .dictionary(), .markKnown, trust: 1.0)

        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))

        let result = try XCTUnwrap(try belief("L1"))
        XCTAssertGreaterThan(result.belief, BKTParameters.default.fallbackPrior)
    }

    func testRecomputeIsIdempotent() throws {
        try makeLemma("L1", "abandon")
        try record(["L1"], .dictionary(), .markUnknown, trust: 1.0)
        try record(["L1"], .dictionary(), .markKnown, trust: 1.0)

        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))
        let first = try XCTUnwrap(try belief("L1")).belief
        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))
        let second = try XCTUnwrap(try belief("L1")).belief

        XCTAssertEqual(first, second, accuracy: 0.0001)
        let count = try appDB.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM comp_mastery_belief")
        }
        XCTAssertEqual(count, 1)
    }

    func testFrequencyBandShiftsPrior() throws {
        try makeLemma("L1", "the")
        try makeLemma("L2", "abandon")
        try world.registry.upsertComponent(LemmaFrequencyComponent(
            entityId: "L1", band: 1, freqRank: 1, source: "test"))
        try world.registry.upsertComponent(LemmaFrequencyComponent(
            entityId: "L2", band: 25, freqRank: 25000, source: "test"))
        try record(["L1", "L2"], .dictionary(), .lookup, trust: 1)

        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1", "L2"]))

        let high = try XCTUnwrap(try belief("L1")).belief
        let low = try XCTUnwrap(try belief("L2")).belief
        XCTAssertGreaterThan(high, low)
    }

    func testContextDiversityIncreasesBelief() throws {
        try makeLemma("L1", "abandon")
        try makeLemma("L2", "ability")
        for _ in 0..<5 {
            try record(["L1"], .rss(articleId: "A1", title: nil), .markKnown, trust: 1)
        }
        for index in 0..<5 {
            try record(["L2"], .rss(articleId: "A\(index)", title: nil), .markKnown, trust: 1)
        }

        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1", "L2"]))

        let same = try XCTUnwrap(try belief("L1")).belief
        let diverse = try XCTUnwrap(try belief("L2")).belief
        XCTAssertGreaterThan(diverse, same)
    }

    func testRecomputeAllOnlyProcessesLemmas() throws {
        try makeLemma("L1", "abandon")
        try world.registry.insertNode(id: "C1", kind: .card, createdAt: Date())
        try world.registry.upsertComponent(TextComponent(
            entityId: "C1", textA: "abandon", textB: nil, language: nil))
        try record(["L1"], .dictionary(), .markKnown, trust: 1.0)

        try world.run(MasterySystem(), context: .recomputeAll)

        XCTAssertNotNil(try belief("L1"))
        XCTAssertNil(try belief("C1"))
        let count = try appDB.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM comp_mastery_belief")
        }
        XCTAssertEqual(count, 1)
    }


    /// Legacy bkt-1 falsely inferred knowledge from 12 opens of the same article.
    /// Preserve historical activity and explicit overrides, but remove derived
    /// posterior when there is no informative learner evidence.
    func testLegacyPassiveOnlyHistoryDoesNotSuppressReview() throws {
        try makeLemma("L1", "trade-off")
        try world.registry.insertNode(id: "C1", kind: .card, createdAt: Date())
        try world.registry.insertEdge(id: "inst-C1", srcId: "C1", dstId: "L1",
                                      rel: .instantiates, createdAt: Date())
        let region = RegionRef.rss(articleId: "A1", title: nil)
        for _ in 0..<12 { try record(["L1"], region, .seen, trust: 0) }
        let legacy = BKTModel.replay(events: Array(repeating: (.seen, 0.0), count: 12),
                                     prior: 0.30, distinctRegions: 1)
        XCTAssertGreaterThanOrEqual(legacy, 0.90) // Historical threshold, no longer a queue gate.
        try world.registry.upsertComponent(MasteryBeliefComponent(
            entityId: "L1", belief: legacy, opportunities: 12, lastEventAt: Date(),
            updatedAt: Date(), paramsVersion: "bkt-1"))
        XCTAssertEqual(try world.graph.dueCards().map(\.cardId), ["C1"],
                       "Even stale cached confidence cannot suppress an enrolled card")

        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))
        XCTAssertNil(try belief("L1"))
        XCTAssertEqual(try world.graph.wordEventCount(lemmaId: "L1"), 12)
        XCTAssertEqual(try world.graph.dueCards().map(\.cardId), ["C1"])
        XCTAssertEqual(try world.graph.studyStats().dueCount, 1)
        XCTAssertEqual(try world.graph.queueDueDates().count, 1)
    }

    func testPassiveContextsCannotRetroactivelyBoostActiveEvidence() throws {
        try makeLemma("L1", "trade-off")
        try record(["L1"], .study(cardId: "C1"), .quizCorrect, trust: 1)
        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))
        let before = try XCTUnwrap(try belief("L1"))

        for n in 0..<10 {
            try record(["L1"], .rss(articleId: "A\(n)", title: nil), .seen, trust: 0)
        }
        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))
        let after = try XCTUnwrap(try belief("L1"))
        XCTAssertEqual(after.belief, before.belief, accuracy: 0.0001)
        XCTAssertEqual(after.opportunities, 1)
        XCTAssertEqual(after.lastEventAt, before.lastEventAt)

        try record(["L1"], .study(cardId: "C1"), .quizCorrect, trust: 1)
        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))
        XCTAssertGreaterThan(try XCTUnwrap(try belief("L1")).belief, after.belief)
        XCTAssertEqual(try XCTUnwrap(try belief("L1")).opportunities, 2)
    }

    func testUnknownEventKindIsSkipped() throws {
        try makeLemma("L1", "abandon")
        try world.registry.insertNode(id: "E1", kind: .event, createdAt: Date())
        try world.registry.upsertComponent(WordEventComponent(
            entityId: "E1", lemmaId: "L1", regionId: "region-dictionary",
            eventKind: "legacy_unknown_kind", trust: 1.0,
            occurredAt: Date(), detailJson: nil))

        try world.run(MasterySystem(), context: .recompute(lemmaIds: ["L1"]))

        XCTAssertNil(try belief("L1"), "Unknown event types are not evidence")
    }
}
