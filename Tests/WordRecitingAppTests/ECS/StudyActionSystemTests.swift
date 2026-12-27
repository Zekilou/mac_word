import XCTest
import GRDB
@testable import WordRecitingCore

final class StudyActionSystemTests: XCTestCase {
    private var world: World!
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    override func setUpWithError() throws {
        world = World(database: try AppDatabase.inMemory())
        try world.registry.insertNode(id: "L", kind: .lemma, createdAt: now)
        try world.registry.insertNode(id: "C", kind: .card, createdAt: now)
        try world.registry.upsertComponent(TextComponent(
            entityId: "L", textA: "trade-off", textB: "平衡", language: "en"))
        try world.registry.insertEdge(id: "inst-C", srcId: "C", dstId: "L",
                                      rel: .instantiates, createdAt: now)
    }

    private func action(_ rating: Rating = .good, at: Date? = nil) -> StudyAction {
        StudyAction(cardId: "C", rating: rating, reviewedAt: at ?? now)
    }

    private func rate(_ value: StudyAction) throws {
        try world.run(StudyActionSystem(), context: .rate(value))
    }

    private func undo(_ value: StudyAction) throws {
        try world.run(StudyActionSystem(), context: .undo(actionID: value.id, at: now))
    }

    private func audit(_ value: StudyAction) throws -> StudyActionAudit {
        let row: CustomDataComponent? = try world.registry.fetchComponents(
            for: StudyActionSystem.auditID(value.id), table: CustomDataComponent.databaseTableName)
        let json = try XCTUnwrap(row?.payloadJson)
        return try JSONDecoder().decode(StudyActionAudit.self, from: Data(json.utf8))
    }

    private func schedule() throws -> ScheduleStateComponent? {
        try world.registry.fetchComponents(for: "C", table: ScheduleStateComponent.databaseTableName)
    }

    private func count(_ table: String) throws -> Int {
        try world.database.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
        }
    }

    func testDuplicateCommandCountsOnceAndRejectsReusedID() throws {
        let value = action()
        try rate(value)
        try rate(value)
        XCTAssertEqual(try schedule()?.reps, 1)
        XCTAssertEqual(try count("comp_review_event"), 1)
        XCTAssertEqual(try count("comp_word_event"), 1)
        XCTAssertEqual(try count("comp_custom_data"), 1)

        let changed = StudyAction(id: value.id, cardId: "C", rating: .again, reviewedAt: now)
        XCTAssertThrowsError(try rate(changed))
        XCTAssertEqual(try count("comp_review_event"), 1)
    }

    func testAtomicRatingRollsBackIfPosteriorWriteFails() throws {
        try world.database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_belief BEFORE INSERT ON comp_mastery_belief
                BEGIN SELECT RAISE(ABORT, 'mock belief failure'); END
                """)
        }
        let value = action()
        XCTAssertThrowsError(try rate(value))
        XCTAssertNil(try schedule())
        XCTAssertEqual(try count("comp_review_event"), 0)
        XCTAssertEqual(try count("comp_word_event"), 0)
        XCTAssertEqual(try count("comp_custom_data"), 0)

        try world.database.dbWriter.write { db in
            try db.execute(sql: "DROP TRIGGER reject_belief")
        }
        try rate(value)
        XCTAssertEqual(try schedule()?.reps, 1)
    }

    func testHardIsNotWrongAndSelfReportIsNotQuiz() throws {
        let hard = action(.hard)
        try rate(hard)
        let a = try audit(hard)
        XCTAssertEqual(a.review.rating, Rating.hard.rawValue)
        XCTAssertEqual(a.evidence?.eventKind, WordEventKind.seen.rawValue)
        XCTAssertEqual(a.evidence?.trust, 0)
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: "L"))

        let good = action(.good, at: now.addingTimeInterval(1))
        try rate(good)
        let b = try audit(good)
        XCTAssertEqual(b.evidence?.eventKind, WordEventKind.markKnown.rawValue)
        XCTAssertLessThan(try XCTUnwrap(b.evidence?.trust), 1)
        XCTAssertTrue(b.evidence?.detailJson?.contains("answer_revealed") ?? false)
    }

    func testUndoRestoresNoScheduleAndRetainsAuditWithOriginalRawEvents() throws {
        let value = action()
        try rate(value)
        XCTAssertNotNil(try world.graph.masteryBelief(lemmaId: "L"))
        try undo(value)
        try undo(value)
        XCTAssertNil(try schedule())
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: "L"))
        XCTAssertEqual(try count("comp_review_event"), 0)
        XCTAssertEqual(try count("comp_word_event"), 0)
        let saved = try audit(value)
        XCTAssertNotNil(saved.undoneAt)
        XCTAssertEqual(saved.review.rating, Rating.good.rawValue)
        XCTAssertEqual(saved.evidence?.eventKind, WordEventKind.markKnown.rawValue)
        XCTAssertThrowsError(try rate(value))

        try rate(action(.again))
        XCTAssertEqual(try schedule()?.reps, 1)
        XCTAssertEqual(try count("comp_review_event"), 1)
    }

    func testUndoPreservesLaterIndependentLemmaEvidenceAndPreviousSchedule() throws {
        let first = action(.good)
        try rate(first)
        let before = try XCTUnwrap(schedule())
        let second = action(.again, at: now.addingTimeInterval(2))
        try rate(second)
        try RegionRecorder(world: world).recordRSSMark(
            lemmaId: "L", known: true, region: .rss(articleId: "news", title: nil))
        try undo(second)
        let restored = try XCTUnwrap(schedule())
        XCTAssertEqual(restored.reps, before.reps)
        XCTAssertEqual(restored.dueAt, before.dueAt)
        XCTAssertEqual(restored.lastRating, before.lastRating)
        XCTAssertEqual(try count("comp_review_event"), 1)
        XCTAssertEqual(try count("comp_word_event"), 2)
        XCTAssertNotNil(try world.graph.masteryBelief(lemmaId: "L"))
    }

    func testUndoRefusesOverwritingLaterScore() throws {
        let first = action(.good)
        try rate(first)
        let second = action(.hard, at: now)
        try rate(second)
        XCTAssertThrowsError(try undo(first))
        XCTAssertEqual(try schedule()?.reps, 2)
        XCTAssertEqual(try count("comp_review_event"), 2)
        XCTAssertNil(try audit(first).undoneAt)
    }

    func testUndoFailureRollsBackCorrectionAndRestoration() throws {
        let value = action()
        try rate(value)
        try world.database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_belief_delete BEFORE DELETE ON comp_mastery_belief
                BEGIN SELECT RAISE(ABORT, 'mock undo failure'); END
                """)
        }
        XCTAssertThrowsError(try undo(value))
        XCTAssertEqual(try schedule()?.reps, 1)
        XCTAssertEqual(try count("comp_review_event"), 1)
        XCTAssertEqual(try count("comp_word_event"), 1)
        XCTAssertNil(try audit(value).undoneAt)
    }
    func testLegacyUnlinkedCardCanReviewWithoutInventingLemmaEvidence() throws {
        try world.registry.insertNode(id: "legacy", kind: .card, createdAt: now)
        try world.registry.upsertComponent(TextComponent(
            entityId: "legacy", textA: "legacy word", textB: "definition", language: "en"))
        let action = StudyAction(cardId: "legacy", rating: .good, reviewedAt: now)
        XCTAssertTrue(try world.graph.dueCards(now: now).contains { $0.cardId == "legacy" })
        try rate(action)
        XCTAssertEqual(try count("comp_review_event"), 1)
        XCTAssertEqual(try count("comp_word_event"), 0)
        XCTAssertNil(try audit(action).evidence)
        XCTAssertNil(try world.graph.findLemmaId(byTextA: "legacy word"))
        try undo(action)
        XCTAssertEqual(try count("comp_review_event"), 0)
        XCTAssertTrue(try world.graph.dueCards(now: now).contains { $0.cardId == "legacy" })
    }

}
