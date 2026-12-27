import GRDB
import Foundation

/// GraphQueries 扩展：背诵复习相关查询（到期队列 + 统计）。
/// @ai: 业务代码禁止手写 SQL，必须走 GraphQueries 的命名方法。
extension GraphQueries {

    /// 按 lemma 反查其卡片（Card 节点，instantiates 指向该 lemma）。
    /// 阅读区点击目标词评分时需要 cardId；未建卡返回 nil。
    public func cardForLemma(_ lemmaId: EntityID) throws -> CardListItem? {
        try database.dbWriter.read { db in
            let row = try Row.fetchOne(db, sql: """
            SELECT
                c.id            AS card_id,
                t.entity_id     AS lemma_id,
                t.text_a        AS text,
                t.text_b        AS definition,
                ss.due_at       AS due_at,
                ss.interval_days AS interval_days,
                ss.reps         AS reps,
                uk.mastery      AS mastery,
                uk.seen_count   AS seen_count,
                mb.belief       AS belief
            FROM nodes c
            JOIN edges inst_edge ON inst_edge.src_id = c.id AND inst_edge.rel_type = 'instantiates'
            JOIN comp_text t ON t.entity_id = inst_edge.dst_id
            LEFT JOIN comp_schedule_state ss ON ss.entity_id = c.id
            LEFT JOIN comp_user_known uk ON uk.entity_id = t.entity_id
            LEFT JOIN comp_mastery_belief mb ON mb.entity_id = t.entity_id
            WHERE c.kind = 'card' AND inst_edge.dst_id = ?
            ORDER BY c.created_at ASC
            LIMIT 1
            """, arguments: [lemmaId])
            guard let row else { return nil }
            return CardListItem(
                cardId: row["card_id"],
                lemmaId: row["lemma_id"],
                text: TextSanitizer.clean(row["text"], preserveLineBreaks: false) ?? "",
                definition: TextSanitizer.clean(row["definition"], preserveLineBreaks: true),
                dueAt: row["due_at"],
                intervalDays: row["interval_days"],
                reps: row["reps"],
                mastery: row["mastery"],
                seenCount: row["seen_count"] ?? 0,
                belief: row["belief"])
        }
    }

    /// Review is governed by the card's schedule, not BKT confidence or self-assessed
    /// mastery. BKT estimates past acquisition evidence; it is not a time-dependent
    /// retention model. Only a deliberate persisted suspension removes an enrolled card.
    /// A lemma without any card remains outside this queue regardless of its knowledge state.
    public func dueCards(limit: Int = 100, now: Date = Date()) throws -> [CardListItem] {
        guard limit > 0 else { return [] }
        return try database.dbWriter.read { db in
            let sql = """
            SELECT \(Self.wordCoreColumnsByCard)
            \(Self.wordCoreFromByCard)
              \(Self.reviewEligibility)
              \(Self.reviewDuePredicate)
            ORDER BY
                CASE
                    WHEN ss.due_at IS NOT NULL AND
                         (COALESCE(ss.queue, '') <> 'new' OR COALESCE(ss.reps, 0) > 0
                          OR ss.last_reviewed_at IS NOT NULL) THEN 0
                    WHEN COALESCE(ss.reps, 0) > 0 OR ss.last_reviewed_at IS NOT NULL
                         OR ss.queue IN ('review', 'learning') THEN 1
                    ELSE 2
                END,
                ss.due_at ASC, c.id ASC
            LIMIT ?
            """
            let rows = try Row.fetchAll(db, sql: sql, arguments: [now, limit])
            return rows.map { row in
                CardListItem(cardId: row["card_id"], word: Self.makeWordCore(row))
            }
        }
    }

    /// Shared eligibility: use the same aliases and lemma/card fallback as WordCore.
    /// Avoid the global event aggregation in count and load-forecast queries.
    static let dueQueueFrom = """
    FROM nodes c
    LEFT JOIN edges inst_edge ON inst_edge.src_id = c.id AND inst_edge.rel_type = 'instantiates'
    LEFT JOIN nodes n ON n.id = COALESCE(inst_edge.dst_id, c.id)
    LEFT JOIN comp_text t ON t.entity_id = n.id
    LEFT JOIN comp_text ct ON ct.entity_id = c.id
    LEFT JOIN comp_schedule_state ss ON ss.entity_id = c.id
    WHERE c.kind = 'card'
    """

    /// Imported Anki suspension is an actual pause, even when due_at is NULL.
    /// Unknown/missing queue state is not a suspension; preserve legacy cards.
    static let reviewEligibility = """
    AND COALESCE(ss.queue, '') <> 'suspended'
    AND NULLIF(TRIM(COALESCE(t.text_a, ct.text_a)), '') IS NOT NULL
    """

    static let reviewDuePredicate = "AND (ss.due_at IS NULL OR ss.due_at <= ?)"

    /// 弱词排行：按 AGAIN 比例降序返回复习过的词（跨词库）。
    public func weakLemmaDetails(limit: Int = 10, minReviews: Int = 1) throws -> [WeakLemmaStat] {
        try database.dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT
                t.entity_id     AS lemma_id,
                t.text_a        AS text,
                t.text_b        AS definition,
                COUNT(*)        AS review_count,
                SUM(CASE WHEN rev.rating = 1 THEN 1 ELSE 0 END) AS again_count
            FROM edges prod_edge
            JOIN comp_review_event rev ON rev.entity_id = prod_edge.dst_id
            JOIN edges inst_edge
              ON inst_edge.src_id = prod_edge.src_id AND inst_edge.rel_type = 'instantiates'
            JOIN comp_text t ON t.entity_id = inst_edge.dst_id
            WHERE prod_edge.rel_type = 'produces'
            GROUP BY t.entity_id
            HAVING review_count >= ?
            ORDER BY (1.0 * again_count / review_count) DESC, review_count DESC
            LIMIT ?
            """, arguments: [minReviews, limit])
            return rows.map { row in
                WeakLemmaStat(
                    lemmaId: row["lemma_id"],
                    text: TextSanitizer.clean(row["text"], preserveLineBreaks: false) ?? "",
                    definition: TextSanitizer.clean(
                        row["definition"], preserveLineBreaks: true),
                    reviewCount: row["review_count"] ?? 0,
                    againCount: row["again_count"] ?? 0)
            }
        }
    }

    /// db 版本：全部复习评分明细（时间升序），供日快照 / 保留率 / 遗忘曲线 / 时段分布聚合。
    func allReviewRecords(_ db: Database) throws -> [ReviewRecord] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT rated_at, rating, elapsed_days, last_ivl, factor FROM comp_review_event
            WHERE rated_at IS NOT NULL AND rating IS NOT NULL
            ORDER BY rated_at ASC, entity_id ASC
            """)
        return rows.map {
            ReviewRecord(ratedAt: $0["rated_at"], rating: $0["rating"],
                         elapsedDays: $0["elapsed_days"],
                         lastInterval: $0["last_ivl"], factor: $0["factor"])
        }
    }

    /// 便捷版本：自开读事务。
    public func allReviewRecords() throws -> [ReviewRecord] {
        try database.dbWriter.read { db in try self.allReviewRecords(db) }
    }

    /// 复习队列内卡片的到期时间（nil = 未排期，视为立即可学习），供负载预测。
    /// Includes future scheduled cards, excludes suspended cards and missing word surfaces.
    public func queueDueDates() throws -> [Date?] {
        try database.dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
            SELECT ss.due_at \(Self.dueQueueFrom)
              \(Self.reviewEligibility)
            """)
            return rows.map { $0["due_at"] as Date? }
        }
    }

    /// 学习统计：总词数 / 已学 / 今日到期 / 今日已复习 / 总复习次数 / AGAIN 率。
    public func studyStats(now: Date = Date()) throws -> StudyStats {
        try database.dbWriter.read { db in
            let totalCards = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM nodes WHERE kind = 'card'
                """) ?? 0
            let studiedCards = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM comp_schedule_state WHERE reps > 0
                """) ?? 0
            let dueCount = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) \(Self.dueQueueFrom)
                  \(Self.reviewEligibility)
                  \(Self.reviewDuePredicate)
                """, arguments: [now]) ?? 0
            let todayStart = Calendar.current.startOfDay(for: now)
            let reviewedToday = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM comp_review_event WHERE rated_at >= ?
                """, arguments: [todayStart]) ?? 0
            let totalReviews = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM comp_review_event
                """) ?? 0
            let againCount = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM comp_review_event WHERE rating = 1
                """) ?? 0
            let againRatio = totalReviews > 0 ? Double(againCount) / Double(totalReviews) : 0
            return StudyStats(
                totalCards: totalCards,
                studiedCards: studiedCards,
                dueCount: dueCount,
                reviewedToday: reviewedToday,
                totalReviews: totalReviews,
                againRatio: againRatio)
        }
    }
}

/// 学习统计快照。
public struct StudyStats: Sendable, Equatable {
    public let totalCards: Int
    public let studiedCards: Int
    public let dueCount: Int
    public let reviewedToday: Int
    public let totalReviews: Int
    public let againRatio: Double

    public init(totalCards: Int, studiedCards: Int, dueCount: Int,
                reviewedToday: Int, totalReviews: Int, againRatio: Double) {
        self.totalCards = totalCards
        self.studiedCards = studiedCards
        self.dueCount = dueCount
        self.reviewedToday = reviewedToday
        self.totalReviews = totalReviews
        self.againRatio = againRatio
    }
}

/// 一次复习评分明细（保留率 / 评分分布 / 遗忘曲线 / 间隔与因子直方图 / 时段分布的输入）。
public struct ReviewRecord: Sendable, Equatable {
    public let ratedAt: Date
    public let rating: Int
    /// 距上次复习的天数（首次复习为 0）。
    public let elapsedDays: Double?
    /// 本次复习前卡片所处的间隔天数。
    public let lastInterval: Double?
    /// 调度因子（简化 SM-2 的 factor）。
    public let factor: Double?

    public init(ratedAt: Date, rating: Int, elapsedDays: Double?,
                lastInterval: Double?, factor: Double?) {
        self.ratedAt = ratedAt
        self.rating = rating
        self.elapsedDays = elapsedDays
        self.lastInterval = lastInterval
        self.factor = factor
    }
}

/// 弱词统计：一个词的学习表现。
public struct WeakLemmaStat: Sendable, Equatable, Identifiable {
    public var id: EntityID { lemmaId }
    public let lemmaId: EntityID
    public let text: String
    public let definition: String?
    public let reviewCount: Int
    public let againCount: Int
    /// AGAIN 比例（0~1）。
    public var againRatio: Double {
        reviewCount > 0 ? Double(againCount) / Double(reviewCount) : 0
    }

    public init(lemmaId: EntityID, text: String, definition: String?,
                reviewCount: Int, againCount: Int) {
        self.lemmaId = lemmaId
        self.text = text
        self.definition = definition
        self.reviewCount = reviewCount
        self.againCount = againCount
    }

    /// 平滑失败率 (again+1)/(reviews+2)：小样本不虚高，用于顽固词排序。
    public var smoothedFailureRate: Double {
        Double(againCount + 1) / Double(reviewCount + 2)
    }
}
