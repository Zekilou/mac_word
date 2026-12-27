import XCTest
import GRDB
@testable import WordRecitingCore

final class PersistentWorldLoaderTests: XCTestCase {
    func testCorruptPersistentFileThrowsWithoutReplacingIt() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("db.sqlite")
        let sentinel = Data("not a SQLite database".utf8)
        try sentinel.write(to: file)
        XCTAssertThrowsError(try PersistentWorldLoader.open(directory: directory))
        XCTAssertEqual(try Data(contentsOf: file), sentinel)
    }

    func testPersistentWorldSurvivesReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            let world = try PersistentWorldLoader.open(directory: directory)
            XCTAssertEqual(world.database.fileURL?.path,
                           directory.appendingPathComponent("db.sqlite").standardizedFileURL.path)
            try world.database.dbWriter.write { db in
                try db.execute(sql: "INSERT INTO nodes (id, kind, created_at) VALUES ('persistent','lemma',?)",
                               arguments: [Date()])
            }
        }
        let reopened = try PersistentWorldLoader.open(directory: directory)
        XCTAssertEqual(try reopened.database.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM nodes WHERE id = 'persistent'")
        }, 1)
    }
}
