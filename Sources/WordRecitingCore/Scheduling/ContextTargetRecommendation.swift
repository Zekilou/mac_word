import Foundation
import GRDB

public struct ContextTargetRecommendation: Sendable, Equatable, Identifiable {
    public enum Reason: String, Sendable, Equatable {
        case pinned = "已 Pin"
        case due = "已到期"
        case newCard = "未开始的卡片"
        case markedUnknown = "曾明确标记不会"
        case weakReview = "复习曾答不出"
        case uncertainEvidence = "已有证据但仍不熟悉"
        case fewRecentContexts = "近期主动语境较少"
    }

    public var id: EntityID { lemmaId }
    public let lemmaId: EntityID
    public let surface: String
    public let reasons: [Reason]
}

/// A bounded, read-only selection heuristic. No model calls, no writes, no guessed
/// inflection/sense identity. Recommendations are suggestions, not automatically
/// accepted generation targets or evidence that a learner has attended to a word.
public extension GraphQueries {
    func recommendContextTargets(limit: Int = 8, excluding selected: Set<EntityID> = [],
                                 now: Date = Date()) throws -> [ContextTargetRecommendation] {
        let limit = min(max(limit, 0), 12)
        guard limit > 0 else { return [] }
        let pins = try pinnedWords(limit: 120)
        let due = try dueCards(limit: 80, now: now)
        let recorded = try recordedLemmas(limit: 160)
        let weak = try weakLemmaDetails(limit: 40).filter { $0.againCount > 0 }
        let pinnedIDs = Set(pins.map(\.lemmaId))
        let dueIDs = Set(due.map(\.lemmaId))
        let reviewedDueIDs = Set(due.filter { ($0.reps ?? 0) > 0 || $0.word.schedule?.lastReviewedAt != nil }.map(\.lemmaId))
        let recordedUnknown = Set(recorded.filter { $0.mastery >= 1 && $0.mastery < 1.5 }.map(\.lemmaID))
        let weakByID = Dictionary(uniqueKeysWithValues: weak.map { ($0.lemmaId, $0.smoothedFailureRate) })

        // Skip the immediately preceding generation request (including omitted targets).
        // A manual selection remains possible; recommendations must not force repetition.
        let recent = try recentArticles(mode: .generate, limit: 1)
        var excluded = selected
        if let article = recent.first {
            if let manifest = try generationManifest(articleId: article.id) {
                excluded.formUnion(manifest.targets.map(\.lemmaId))
            } else if let previous = try loadArticle(id: article.id) {
                excluded.formUnion(previous.spans.filter(\.isTarget).compactMap(\.lemmaId))
            }
        }

        let candidates = pinnedIDs.union(dueIDs).union(recorded.map(\.lemmaID))
            .union(weakByID.keys).subtracting(excluded).sorted()
        guard !candidates.isEmpty else { return [] }
        // Candidates capped at 400; the feature query rejects legacy card IDs
        // without a lemma node instead of treating them as target words.
        let features = try wordFeatures(lemmaIds: candidates)
        let surfaces = try lemmaSurfaces(for: candidates)
        let counts = try recentActiveReadingContexts(
            lemmaIds: candidates, start: now.addingTimeInterval(-14 * 86_400), end: now)
        var scored: [(Double, ContextTargetRecommendation)] = []
        for id in candidates {
            guard let feature = features[id], let surface = surfaces[id],
                  WordNormalizer.surfaceKey(surface).contains(where: { $0.isLetter }) else { continue }
            var score = 0.0
            var reasons: [ContextTargetRecommendation.Reason] = []
            if pinnedIDs.contains(id) { score += 60; reasons.append(.pinned) }
            if reviewedDueIDs.contains(id) { score += 45; reasons.append(.due) }
            else if dueIDs.contains(id) { score += 20; reasons.append(.newCard) }
            if recordedUnknown.contains(id) { score += 45; reasons.append(.markedUnknown) }
            if let weak = weakByID[id] { score += 20 + 20 * weak; reasons.append(.weakReview) }
            if let belief = feature.belief, belief.isFinite, belief < 0.65 {
                score += 15 * (1 - max(0, belief))
                reasons.append(.uncertainEvidence)
            }
            // Passive-only exposure is not enough to infer need or mastery.
            // Context scarcity is a diversification tie-breaker, not a reason to
            // invent targets for words with no demonstrated learning intent.
            guard !reasons.isEmpty else { continue }
            if (counts[id] ?? 0) < 2 {
                score += 8
                reasons.append(.fewRecentContexts)
            }
            if let last = feature.lastEventAt, now.timeIntervalSince(last) >= 0,
               now.timeIntervalSince(last) < 2 * 3600 { score -= 5 }
            scored.append((score, ContextTargetRecommendation(lemmaId: id, surface: surface,
                                                               reasons: reasons)))
        }
        return scored.sorted {
            $0.0 != $1.0 ? $0.0 > $1.0 : $0.1.lemmaId < $1.1.lemmaId
        }.prefix(limit).map { $0.1 }
    }

    private func recentActiveReadingContexts(lemmaIds: [EntityID], start: Date,
                                             end: Date) throws -> [EntityID: Int] {
        guard !lemmaIds.isEmpty else { return [:] }
        let placeholders = Array(repeating: "?", count: lemmaIds.count).joined(separator: ",")
        return try database.dbWriter.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT e.lemma_id, COUNT(DISTINCT e.region_id) AS contexts
                FROM comp_word_event e JOIN comp_region r ON r.entity_id = e.region_id
                WHERE e.lemma_id IN (\(placeholders))
                  AND e.occurred_at >= ? AND e.occurred_at <= ?
                  AND r.kind IN ('rss', 'generate')
                  AND e.trust > 0 AND e.event_kind IN ('mark_known','mark_unknown','context_recall_correct')
                GROUP BY e.lemma_id
                """, arguments: StatementArguments(lemmaIds) + [start, end])
            return Dictionary(uniqueKeysWithValues: rows.map { row in
                (row["lemma_id"] as EntityID, row["contexts"] as Int)
            })
        }
    }
}
