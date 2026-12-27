import Foundation
import XCTest
import GRDB
@testable import WordRecitingCore

final class MaintenanceProjectionTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    private func seedLemma(_ world: World) throws {
        try world.registry.insertNode(id: "L", kind: .lemma, createdAt: now)
        try world.registry.upsertComponent(TextComponent(
            entityId: "L", textA: "abandon", textB: nil, language: "en"))
    }

    private func seedRating(_ id: String, rating: Rating, world: World) throws {
        let date = now
        try world.database.dbWriter.write { db in
            try world.registry.insertNode(db, id: id, kind: .event, createdAt: date)
            try db.execute(sql: """
                INSERT INTO comp_review_event (entity_id, rated_at, rating)
                VALUES (?, ?, ?)
                """, arguments: [id, date, rating.rawValue])
        }
    }

    private func totalChanges(_ world: World) throws -> Int64 {
        try world.database.dbWriter.read { db in
            try Int64.fetchOne(db, sql: "SELECT total_changes()") ?? -1
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    func testStartupGateRollsBackFrequencyAndBeliefOnReplayFailure() throws {
        let world = World(database: try AppDatabase.inMemory())
        try seedLemma(world)
        try world.run(RegionSystem(), context: .record(
            lemmaIds: ["L"], region: .dictionary(), kind: .markKnown, trust: 1, detail: nil))
        let provider = try BundledWordFrequencyProvider(data: Data("""
            {"source":"test","families":[{"rank":1,"band":1,"members":["abandon"]}]}
            """.utf8))
        try world.database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_replay BEFORE INSERT ON comp_mastery_belief
                BEGIN SELECT RAISE(ABORT, 'mock replay failure'); END
                """)
        }
        XCTAssertThrowsError(try VocabularyMaintenance.prepareLearningState(
            world: world, provider: provider))
        XCTAssertNil(try world.graph.lemmaFrequency(lemmaId: "L"))
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: "L"))

        try world.database.dbWriter.write { db in
            try db.execute(sql: "DROP TRIGGER reject_replay")
        }
        try VocabularyMaintenance.prepareLearningState(world: world, provider: provider)
        XCTAssertEqual(try world.graph.lemmaFrequency(lemmaId: "L")?.band, 1)
        XCTAssertNotNil(try world.graph.masteryBelief(lemmaId: "L"))
    }

    func testPersistentStartupRefusesToExposeWorldWithFailedReplay() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("db.sqlite").path
        do {
            let seed = World(database: try AppDatabase.file(path))
            try seedLemma(seed)
            try seed.run(RegionSystem(), context: .record(
                lemmaIds: ["L"], region: .dictionary(), kind: .markKnown, trust: 1, detail: nil))
            try seed.database.dbWriter.write { db in
                try db.execute(sql: """
                    CREATE TRIGGER reject_replay BEFORE INSERT ON comp_mastery_belief
                    BEGIN SELECT RAISE(ABORT, 'mock replay failure'); END
                    """)
            }
        }

        XCTAssertThrowsError(try PersistentWorldLoader.open(directory: directory))
        let existing = World(database: try AppDatabase.file(path))
        XCTAssertNotNil(try existing.registry.fetchNode(id: "L"))
        XCTAssertNil(try existing.graph.masteryBelief(lemmaId: "L"))
        try existing.database.dbWriter.write { db in
            try db.execute(sql: "DROP TRIGGER reject_replay")
        }
        let reopened = try PersistentWorldLoader.open(directory: directory)
        XCTAssertNotNil(try reopened.graph.masteryBelief(lemmaId: "L"))
    }

    func testFreshProjectionReusesCleanCacheThenRefreshesAfterCorrection() throws {
        let world = World(database: try AppDatabase.inMemory())
        try seedRating("r1", rating: .again, world: world)
        let first = try DailyStatRecorder.loadFresh(world: world, now: now)
        XCTAssertEqual(first.last?.reviews, 1)
        let before = try totalChanges(world)
        XCTAssertEqual(try DailyStatRecorder.loadFresh(world: world, now: now), first)
        XCTAssertEqual(try totalChanges(world), before, "clean read must not rebuild")

        // Same count, different identity/rating: count-only cache keys are unsafe.
        try world.registry.deleteNode(id: "r1")
        try seedRating("r2", rating: .good, world: world)
        let refreshed = try DailyStatRecorder.loadFresh(world: world, now: now)
        XCTAssertEqual(refreshed.last?.reviews, 1)
        XCTAssertEqual(refreshed.last?.retention, 1)
        XCTAssertNotEqual(first, refreshed)
    }

    func testFreshProjectionRefreshesOnNewDayWithoutWrite() throws {
        let world = World(database: try AppDatabase.inMemory())
        try seedRating("r1", rating: .good, world: world)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let first = try DailyStatRecorder.loadFresh(world: world, now: now, calendar: calendar)
        let tomorrow = now.addingTimeInterval(86_400)
        let later = try DailyStatRecorder.loadFresh(world: world, now: tomorrow, calendar: calendar)
        XCTAssertNotEqual(first.last?.date, later.last?.date)
        XCTAssertEqual(later.last?.date, DayKey.string(from: tomorrow, calendar: calendar))
        XCTAssertEqual(later.last?.reviews, 0)
    }

    func testFailedRefreshThrowsRatherThanReturningStaleSnapshot() throws {
        let world = World(database: try AppDatabase.inMemory())
        try seedRating("r1", rating: .again, world: world)
        let original = try DailyStatRecorder.loadFresh(world: world, now: now)
        try seedRating("r2", rating: .good, world: world)
        try world.database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_snapshot BEFORE INSERT ON comp_analytics_cache
                BEGIN SELECT RAISE(ABORT, 'mock snapshot failure'); END
                """)
        }
        XCTAssertThrowsError(try DailyStatRecorder.loadFresh(world: world, now: now))
        // Raw diagnostic cache remains intact after failure, but user-facing
        // freshness path has no success value until a new replay commits.
        XCTAssertEqual(try DailyStatRecorder.loadAll(world: world), original)
        try world.database.dbWriter.write { db in
            try db.execute(sql: "DROP TRIGGER reject_snapshot")
        }
        let refreshed = try DailyStatRecorder.loadFresh(world: world, now: now)
        XCTAssertEqual(refreshed.last?.reviews, 2)
    }

    func testFreshProjectionDetectsSecondWriterWithoutLocalChangeCount() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("db.sqlite").path
        let first = World(database: try AppDatabase.file(path))
        let second = World(database: try AppDatabase.file(path))
        try seedRating("r1", rating: .again, world: first)
        XCTAssertEqual(try DailyStatRecorder.loadFresh(world: first, now: now).last?.reviews, 1)
        let changes = try totalChanges(first)
        try seedRating("r2", rating: .good, world: second)
        XCTAssertEqual(try totalChanges(first), changes)
        XCTAssertEqual(try DailyStatRecorder.loadFresh(world: first, now: now).last?.reviews, 2)
    }
}
