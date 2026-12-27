import Foundation
import GRDB
import Darwin

/// 数据导出：数据库备份 + 词汇 CSV 导出。
public enum DataExportError: LocalizedError {
    case protectedDatabasePath
    case emptySnapshot

    public var errorDescription: String? {
        switch self {
        case .protectedDatabasePath: return "不能使用正在运行的学习数据库或其伴随文件作为备份目标。"
        case .emptySnapshot: return "数据库快照为空，原有备份未被覆盖。"
        }
    }
}

/// 完整 SQLite 快照与词表交换文件是不同的导出形式。
/// @ai: 用户数据只有这一个 sqlite 文件，且**没有任何导出入口**——一旦误删/换机就全没了。
///      备份用 `VACUUM INTO`（SQLite 3.27+）：生成一份**一致的**完整快照，
///      不像直接 copy 那样可能拷到 WAL 未合并的中间状态。
///      `VACUUM INTO` 不能在事务内执行，所以走 `writeWithoutTransaction`。
public enum DataExporter {

    // MARK: - 数据库备份

    /// 先创建同目录的独立快照，成功后才原子发布到目标路径。
    /// 拒绝活动数据库、WAL/SHM 及其路径别名；任何失败都保留原备份。
    @discardableResult
    public static func backupDatabase(world: World, to destination: URL) throws -> Int64 {
        try validateDestination(world: world, to: destination)
        return try publishSnapshot(to: destination) { staging in
            try world.database.dbWriter.writeWithoutTransaction { db in
                try db.execute(sql: "VACUUM INTO ?", arguments: [staging.path])
            }
        }
    }

    /// Applies to database and text exports so neither can overwrite an active store.
    public static func validateDestination(world: World, to destination: URL) throws {
        let activePath = try world.database.dbWriter.read { db in
            try String.fetchOne(db, sql: "SELECT file FROM pragma_database_list WHERE name = 'main'")
        }
        if let path = activePath, !path.isEmpty {
            for suffix in ["", "-wal", "-shm", "-journal"] {
                let active = URL(fileURLWithPath: path + suffix)
                guard !isSameFile(destination, active) else {
                    throw DataExportError.protectedDatabasePath
                }
            }
        }
    }

    /// Real paths prevent directory/symlink aliases; inode comparison prevents hard-link aliases.
    private static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        let a = lhs.standardizedFileURL.resolvingSymlinksInPath()
        let b = rhs.standardizedFileURL.resolvingSymlinksInPath()
        if a.path == b.path { return true }
        let fm = FileManager.default
        guard let first = try? fm.attributesOfItem(atPath: a.path),
              let second = try? fm.attributesOfItem(atPath: b.path),
              let firstDevice = first[.systemNumber] as? NSNumber,
              let secondDevice = second[.systemNumber] as? NSNumber,
              let firstInode = first[.systemFileNumber] as? NSNumber,
              let secondInode = second[.systemFileNumber] as? NSNumber else { return false }
        return firstDevice == secondDevice && firstInode == secondInode
    }

    /// The injected write closure permits failure tests without altering a real user's data.
    @discardableResult
    static func publishSnapshot(to destination: URL, write: (URL) throws -> Void) throws -> Int64 {
        let fm = FileManager.default
        let directory = destination.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(".wordincontxt-backup-\(UUID().uuidString).sqlite")
        defer { try? fm.removeItem(at: staging) }

        try write(staging)
        let values = try staging.resourceValues(forKeys: [.fileSizeKey])
        let bytes = Int64(values.fileSize ?? 0)
        guard bytes > 0 else { throw DataExportError.emptySnapshot }

        // Both files are in the same directory: POSIX rename atomically replaces the old
        // destination only after VACUUM INTO has finished, without deleting it first.
        let result = staging.path.withCString { from in
            destination.path.withCString { to in Darwin.rename(from, to) }
        }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return bytes
    }

    /// 默认备份文件名：`wordincontxt-backup-YYYYMMDD-HHmmss.sqlite`。
    public static func defaultBackupFileName(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        return "wordincontxt-backup-\(f.string(from: now)).sqlite"
    }

    // MARK: - 词汇 CSV

    /// 导出词形 / 释义和便于外部分析的掌握度、出现及事件计数。
    /// CSVImporter 只把词面和释义作为学习目标导入；这些汇总数字不是完整事件历史，
    /// 不用于恢复掌握度或调度状态。完整迁移使用 SQLite 快照。
    public static func exportVocabularyCSV(world: World) throws -> String {
        let lemmas = try world.graph.recordedLemmas()
        var lines = ["lemma,definition,mastery,seen_count,event_count"]
        for lemma in lemmas {
            let fields = [
                lemma.text,
                lemma.definition ?? "",
                String(lemma.mastery),
                String(lemma.seenCount),
                String(lemma.eventCount),
            ]
            lines.append(fields.map(csvEscape).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// 默认词汇 CSV 文件名：`wordincontxt-vocabulary-YYYYMMDD.csv`。
    public static func defaultVocabularyFileName(now: Date = Date()) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd"
        return "wordincontxt-vocabulary-\(f.string(from: now)).csv"
    }

    /// CSV 字段转义：含逗号/引号/换行时用双引号包裹，内部引号翻倍。
    public static func csvEscape(_ value: String) -> String {
        if value.contains(",") || value.contains("\"")
            || value.contains("\n") || value.contains("\r") {
            return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return value
    }
}
