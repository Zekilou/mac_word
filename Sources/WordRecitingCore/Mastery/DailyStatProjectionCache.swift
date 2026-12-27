import Foundation
import GRDB

/// Daily history is derived, not a source of truth. Keep the current replay
/// only while both SQLite connection revision counters and calendar agree.
/// total_changes() includes writes issued by this writer (also rolled-back
/// writes: conservative invalidation); data_version catches commits by other
/// connections. Other DB writes may trigger an unnecessary replay, but a
/// deletion, correction, backdated event, or equal-count replacement never
/// silently reuses yesterday's snapshot.
final class DailyStatProjectionCache: @unchecked Sendable {
    struct Revision: Equatable, Sendable {
        let localChanges: Int64
        let dataVersion: Int64
        let calendar: Calendar
        let day: String

        static func read(_ db: Database, now: Date, calendar: Calendar) throws -> Self {
            let changes = try Int64.fetchOne(db, sql: "SELECT total_changes()") ?? 0
            let version = try Int64.fetchOne(db, sql: "PRAGMA data_version") ?? 0
            return Self(localChanges: changes, dataVersion: version, calendar: calendar,
                        day: DayKey.string(from: now, calendar: calendar))
        }
    }

    private let lock = NSLock()
    private var entry: (revision: Revision, stats: [DailyStat])?

    func get(_ revision: Revision) -> [DailyStat]? {
        lock.withLock {
            guard let entry, entry.revision == revision else { return nil }
            return entry.stats
        }
    }

    func store(_ stats: [DailyStat], revision: Revision) {
        lock.withLock { entry = (revision, stats) }
    }

    func invalidate() {
        lock.withLock { entry = nil }
    }
}

extension DailyStatRecorder {
    /// Read a current projection for user-facing analytics. First access after
    /// opening the DB replays raw facts, regardless of the persisted cache's
    /// (possibly older) model version. Subsequent reads with no change do not
    /// re-run the full aggregation. No full daily replay on every flashcard.
    /// The raw loadAll API remains for storage diagnostics and fixtures.
    public static func loadFresh(world: World, now: Date = Date(),
                                 calendar: Calendar = .current) throws -> [DailyStat] {
        do {
            return try world.database.dbWriter.write { db in
                let revision = try DailyStatProjectionCache.Revision.read(
                    db, now: now, calendar: calendar)
                if let current = world.dailyStatProjection.get(revision) { return current }

                let stats = try rebuild(world: world, db: db, now: now, calendar: calendar)
                // The derived rows are writes as well. Store the post-rebuild
                // fingerprint, otherwise every subsequent read would be dirty.
                let after = try DailyStatProjectionCache.Revision.read(
                    db, now: now, calendar: calendar)
                world.dailyStatProjection.store(stats, revision: after)
                return stats
            }
        } catch {
            // Covers replay failure and transaction commit failure. Never return
            // the old persisted snapshot as if it represented current evidence.
            world.dailyStatProjection.invalidate()
            throw error
        }
    }
}
