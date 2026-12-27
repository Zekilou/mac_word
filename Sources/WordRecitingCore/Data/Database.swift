import GRDB
import Foundation

/// GRDB 数据库包装。提供 in-memory 与 file 两种工厂方法，启动时自动跑迁移。
public final class AppDatabase: Sendable {
    public let dbWriter: any DatabaseWriter
    /// The location actually opened by this store, nil for explicit test/in-memory stores.
    public let fileURL: URL?

    public static func inMemory() throws -> AppDatabase {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        let queue = try DatabaseQueue(configuration: config)
        let db = AppDatabase(dbWriter: queue)
        try db.runMigrations()
        return db
    }

    public static func file(_ path: String) throws -> AppDatabase {
        var config = Configuration()
        config.prepareDatabase { db in
            try db.execute(sql: "PRAGMA journal_mode = WAL")
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        let queue = try DatabaseQueue(path: path, configuration: config)
        let db = AppDatabase(dbWriter: queue, fileURL: URL(fileURLWithPath: path).standardizedFileURL)
        try db.runMigrations()
        return db
    }

    init(dbWriter: any DatabaseWriter, fileURL: URL? = nil) {
        self.dbWriter = dbWriter
        self.fileURL = fileURL
    }

    func runMigrations() throws {
        try SchemaMigrator.migrate(dbWriter)
    }
}

/** The normal application entry point always uses a persistent store.
    Errors propagate to the startup UI instead of silently switching to memory. */
public enum PersistentWorldLoader {
    public static func open(directory: URL) throws -> World {
        let database = try AppDatabase.file(directory.appendingPathComponent("db.sqlite").path)
        let world = World(database: database)
        // Do not expose an inconsistent posterior to the due queue.
        // Daily analytics is derived separately, lazily on first use.
        try VocabularyMaintenance.prepareLearningState(world: world)
        return world
    }
}
