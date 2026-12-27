import Foundation
import GRDB

/// 词汇数据维护：启动时的一次性回填（幂等）。
/// Legacy best-effort maintenance entry points remain available for diagnostics.
/// Normal persistent startup uses the throwing gate below.
public enum VocabularyMaintenance {

    /// The app must not expose the due queue or beliefs before historical
    /// evidence replay succeeds. Frequency stamps and posterior replay share
    /// one transaction so a failure cannot leave them on different versions.
    public static func prepareLearningState(
        world: World,
        provider: (any WordFrequencyProvider)? = WordFrequency.bundled,
        parameters: BKTParameters = .default
    ) throws {
        do {
            try world.database.dbWriter.write { db in
                if let provider {
                    let ids = try world.registry.filterEntityIDs(db, requiringAll: [.text])
                    try LemmaFrequencySystem(provider: provider).execute(
                        world: world, db: db, entities: ids, context: .stampAll)
                }
                try MasterySystem(parameters: parameters).execute(
                    world: world, db: db, entities: [], context: .recomputeAll)
            }
        } catch {
            throw StartupMaintenanceError.learningProjectionFailed(error.localizedDescription)
        }
    }

    /// 为全部 Lemma 回填词频坐标（已打标的会幂等覆盖）。
    public static func backfillLemmaFrequency(
        world: World,
        provider: (any WordFrequencyProvider)? = WordFrequency.bundled
    ) {
        guard let provider else { return }
        try? world.run(LemmaFrequencySystem(provider: provider), context: .stampAll)
    }

    /// 为全部 Lemma 重算 BKT 后验（幂等，启动时调用一次）。
    public static func backfillMastery(world: World, parameters: BKTParameters = .default) {
        try? world.run(MasterySystem(parameters: parameters), context: .recomputeAll)
    }

    /// 重建每日统计快照（幂等，启动时调用一次）。
    /// @ai: 单遍重放词事件流，与 backfillMastery 同口径；分析页/首页的趋势数据源。
    public static func backfillDailyStats(world: World) {
        _ = try? DailyStatRecorder.rebuild(world: world)
    }
}

public enum StartupMaintenanceError: Error, LocalizedError, Sendable {
    case learningProjectionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .learningProjectionFailed(let underlying):
            return "学习记录重算失败。原有数据库不会被替换，复习功能尚未启动。\(underlying)"
        }
    }
}
