import Foundation
import GRDB
import XCTest
@testable import WordRecitingCore
@testable import WordRecitingUI

final class WordPinTests: XCTestCase {
    func testUnknownWordPinSurvivesRestartAndDoesNotCreateLearningEvidence() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("fixture.sqlite").path
        do {
            let world = World(database: try AppDatabase.file(path))
            try world.setWordPinned("Trade-off", pinned: true, definition: "权衡")
            XCTAssertTrue(try world.graph.isWordPinned("trade-off"))
            let original = try XCTUnwrap(world.graph.pinnedWords().first)
            let timestamp = try pinTime(world, lemmaId: original.lemmaId)
            try world.setWordPinned(" trade-off ", pinned: true)
            XCTAssertEqual(try pinTime(world, lemmaId: original.lemmaId), timestamp)
            XCTAssertEqual(try world.graph.pinnedWords(), [original])
            XCTAssertNil(original.mastery)
            XCTAssertNil(original.belief)
            XCTAssertNil(original.schedule)
            XCTAssertEqual(original.seenCount, 0)
            XCTAssertEqual(original.eventCount, 0)
            XCTAssertEqual(try world.graph.studyStats().dueCount, 0)
            XCTAssertTrue(try world.graph.recordedLemmas().isEmpty)
            for table in ["comp_user_known", "comp_mastery_belief", "comp_word_event",
                          "comp_review_event", "comp_schedule_state"] {
                let count = try world.database.dbWriter.read { db in
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)")
                }
                XCTAssertEqual(count, 0, table)
            }
        }
        let world = World(database: try AppDatabase.file(path))
        let saved = try XCTUnwrap(world.graph.pinnedWords().first)
        XCTAssertEqual(saved.text, "trade-off")
        XCTAssertEqual(saved.definition, "权衡")
        try world.setLemmaPinned(saved.lemmaId, pinned: false)
        try world.setWordPinned("trade-off", pinned: false)
        XCTAssertTrue(try world.graph.pinnedWords().isEmpty)
        XCTAssertFalse(try world.graph.isWordPinned("trade-off"))
        XCTAssertEqual(try world.graph.wordCore(lemmaId: saved.lemmaId), saved)
        XCTAssertEqual(try world.graph.studyStats().dueCount, 0)
    }

    func testExistingLemmaEvidenceAndCardScheduleAreUnchangedByPinAndUnpin() throws {
        let world = World(database: try AppDatabase.inMemory())
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        try world.registry.insertNode(id: "custom-L", kind: .lemma, createdAt: now)
        try world.registry.upsertComponent(TextComponent(
            entityId: "custom-L", textA: "battle", textB: "战斗", language: "en"))
        try world.registry.upsertComponent(UserKnownComponent(
            entityId: "custom-L", mastery: 1.2, seenCount: 3, source: "fixture", updatedAt: now))
        try world.registry.upsertComponent(MasteryBeliefComponent(
            entityId: "custom-L", belief: 0.60, opportunities: 1, lastEventAt: now,
            updatedAt: now, paramsVersion: "fixture"))
        try world.registry.insertNode(id: "card-1", kind: .card, createdAt: now)
        try world.registry.insertEdge(id: "edge-1", srcId: "card-1", dstId: "custom-L",
                                      rel: .instantiates, createdAt: now)
        try world.registry.upsertComponent(ScheduleStateComponent(
            entityId: "card-1", stability: 0, difficulty: 0, dueAt: now,
            intervalDays: 2, reps: 3, lapses: 1, lastRating: nil,
            lastReviewedAt: nil, schedulerId: nil, queue: "new", customDataJson: nil))
        try world.database.dbWriter.write { db in
            try db.execute(sql: "INSERT INTO nodes (id, kind, created_at) VALUES (?, ?, ?)",
                           arguments: ["fixture-region", "region", now])
            try db.execute(sql: "INSERT INTO comp_region (entity_id, kind, trust, created_at) VALUES (?, ?, ?, ?)",
                           arguments: ["fixture-region", "dictionary", 0.5, now])
            try db.execute(sql: "INSERT INTO nodes (id, kind, created_at) VALUES (?, ?, ?)",
                           arguments: ["fixture-event", "event", now])
            try db.execute(sql: "INSERT INTO comp_word_event (entity_id, lemma_id, region_id, event_kind, trust, occurred_at) VALUES (?, ?, ?, ?, ?, ?)",
                           arguments: ["fixture-event", "custom-L", "fixture-region", "seen", 0.0, now])
        }
        let before = try XCTUnwrap(world.graph.wordCore(lemmaId: "custom-L"))
        XCTAssertEqual(before.eventCount, 1)
        let dueBefore = try world.graph.dueCards().map(\.cardId)
        try world.setWordPinned("battle", pinned: true, definition: "不能覆盖原释义")
        XCTAssertTrue(try world.graph.isLemmaPinned("custom-L"))
        XCTAssertEqual(try world.graph.pinnedWords(), [before])
        XCTAssertEqual(try world.graph.dueCards().map(\.cardId), dueBefore)
        try world.setLemmaPinned("custom-L", pinned: false)
        XCTAssertEqual(try world.graph.wordCore(lemmaId: "custom-L"), before)
        XCTAssertEqual(try world.graph.dueCards().map(\.cardId), dueBefore)
        XCTAssertTrue(try world.graph.pinnedWords().isEmpty)
    }

    func testPinLiteralVariantsDoNotAliasGuessedStem() throws {
        let world = World(database: try AppDatabase.inMemory())
        try world.setWordPinned("battle", pinned: true)
        XCTAssertFalse(try world.graph.isWordPinned("battles"))
        try world.setWordPinned("battles", pinned: true)
        let singular = try XCTUnwrap(world.graph.findLemmaId(byTextA: "battle"))
        let plural = try XCTUnwrap(world.graph.findLemmaId(byTextA: "battles"))
        XCTAssertNotEqual(singular, plural)
        XCTAssertTrue(try world.graph.isLemmaPinned(singular))
        XCTAssertTrue(try world.graph.isLemmaPinned(plural))
        try world.setWordPinned("battles", pinned: false)
        XCTAssertTrue(try world.graph.isLemmaPinned(singular))
        XCTAssertFalse(try world.graph.isLemmaPinned(plural))
    }

    func testNoopUnpinAndFailedInsertCreateNoLemmas() throws {
        let world = World(database: try AppDatabase.inMemory())
        try world.setWordPinned("not-created", pinned: false)
        XCTAssertNil(try world.graph.findLemmaId(byTextA: "not-created"))
        XCTAssertThrowsError(try world.setWordPinned("   ", pinned: true))
        try world.database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_pin BEFORE INSERT ON comp_word_pin
                BEGIN SELECT RAISE(ABORT, 'synthetic pin failure'); END
                """)
        }
        XCTAssertThrowsError(try world.setWordPinned("trade-off", pinned: true))
        XCTAssertNil(try world.graph.findLemmaId(byTextA: "trade-off"))
        XCTAssertTrue(try world.graph.pinnedWords().isEmpty)
    }

    func testMigrationIsIdempotentAndLemmaDeletionCascadesPin() throws {
        let world = World(database: try AppDatabase.inMemory())
        try world.setWordPinned("trade-off", pinned: true)
        let id = try XCTUnwrap(world.graph.findLemmaId(byTextA: "trade-off"))
        try world.database.runMigrations()
        XCTAssertTrue(try world.graph.isLemmaPinned(id))
        // Exercise the existing entity deletion policy; pin must not become orphaned.
        try world.registry.deleteNode(id: id)
        XCTAssertFalse(try world.graph.isLemmaPinned(id))
        XCTAssertTrue(try world.graph.pinnedWords().isEmpty)
    }

    @MainActor
    func testVocabularyListExposesAndUnpinsUnrecordedWords() throws {
        let world = World(database: try AppDatabase.inMemory())
        try world.setWordPinned("trade-off", pinned: true)
        let vm = VocabularyListViewModel(world: world)
        XCTAssertTrue(vm.visibleEntries.isEmpty)
        vm.pinnedOnly = true
        let entry = try XCTUnwrap(vm.visibleEntries.first)
        XCTAssertEqual(entry.text, "trade-off")
        XCTAssertTrue(vm.isPinned(entry))
        vm.togglePin(entry)
        XCTAssertNil(vm.errorMessage)
        XCTAssertTrue(vm.visibleEntries.isEmpty)
        XCTAssertFalse(try world.graph.isLemmaPinned(entry.lemmaID))
        XCTAssertNotNil(try world.graph.wordCore(lemmaId: entry.lemmaID))
    }

    private func pinTime(_ world: World, lemmaId: EntityID) throws -> Date? {
        try world.database.dbWriter.read { db in
            try Date.fetchOne(db, sql: "SELECT pinned_at FROM comp_word_pin WHERE entity_id = ?",
                              arguments: [lemmaId])
        }
    }
}
