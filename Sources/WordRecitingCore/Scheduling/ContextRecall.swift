import Foundation
import GRDB
import CryptoKit

/// A previous, explicitly interacted-with generated article. UI does not receive
/// the target answer until the attempt is completed or the user requests it.
public struct ContextRecallPrompt: Sendable, Equatable, Identifiable {
    public let id: EntityID
    public let articleID: EntityID
    public let lemmaId: EntityID
    public let maskedSentence: String
    let expectedSurface: String
    let regionID: EntityID
}

public enum ContextRecallResponse: Sendable {
    case answer(String)
    case reveal
    case skip
}

public struct ContextRecallResult: Sendable, Codable, Equatable {
    public enum Outcome: String, Sendable, Codable {
        case exactMatch, notVerified, revealed, skipped
    }
    public let outcome: Outcome
    /// Original article spelling, never the user's unverified input.
    public let answer: String?
    public let recordedAt: Date
    // Optional for decoding the first draft's disposition records safely.
    let lemmaId: EntityID?
    let articleID: EntityID?
}

public enum ContextRecallError: LocalizedError {
    case stalePrompt, emptyAnswer, missingResult
    public var errorDescription: String? {
        switch self {
        case .stalePrompt: return "这条旧语境已不适合继续回忆，请重新选择"
        case .emptyAnswer: return "请输入一个词或短语"
        case .missingResult: return "无法读取回忆结果"
        }
    }
}

/// Voluntary, delayed, cued retrieval. No new cards, no automatic quiz on reading,
/// no model call, and no scoring synonyms/senses by guess. Only a matching literal
/// word/phrase from the original target span is accepted; other inputs are neutral.
/// Dispositions are durable custom-data records, not learning events, so revealing
/// an answer and reopening cannot turn it into a second successful recall.
public enum ContextRecall {
    public static let minimumDelay: TimeInterval = 20 * 60
    public static let sameLemmaCooldown: TimeInterval = 24 * 3600

    public static func nextPrompt(world: World, excludingArticleID: EntityID? = nil,
                                  now: Date = Date()) throws -> ContextRecallPrompt? {
        try world.database.dbWriter.read { db in
            try eligiblePrompts(db, excludingArticleID: excludingArticleID, now: now).first
        }
    }

    public static func respond(to prompt: ContextRecallPrompt, with response: ContextRecallResponse,
                               world: World, excludingArticleID: EntityID? = nil,
                               now: Date = Date()) throws -> ContextRecallResult {
        try world.run(ContextRecallSystem(), context: .init(
            prompt: prompt, response: response, excludingArticleID: excludingArticleID, now: now))
        return try world.database.dbWriter.read { db in
            guard let result = try storedResult(db, id: prompt.id) else {
                throw ContextRecallError.missingResult
            }
            return result
        }
    }

    static func storedResult(_ db: Database, id: EntityID) throws -> ContextRecallResult? {
        guard let json = try String.fetchOne(db, sql: """
            SELECT payload_json FROM comp_custom_data WHERE entity_id = ?
            """, arguments: [id]) else { return nil }
        return try JSONDecoder().decode(ContextRecallResult.self, from: Data(json.utf8))
    }

    /// Source identity is the actual saved article ID, not body text or mutable UI selection.
    static func promptID(articleID: EntityID, lemmaId: EntityID) -> EntityID {
        let key = "\(articleID.utf8.count):\(articleID)\(lemmaId)"
        let hash = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return "context-recall-\(hash)"
    }

    /// Only Unicode canonical composition, case and whitespace are equivalent.
    /// Never apply the storage headword parser to typed retrieval responses:
    /// "physics [arbitrary]" and "physics (n.)" are not exact answers.
    static func canonicalAnswer(_ value: String) -> String {
        value.precomposedStringWithCanonicalMapping.lowercased()
            .precomposedStringWithCanonicalMapping
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    static func eligiblePrompts(_ db: Database, excludingArticleID: EntityID?,
                                now: Date, required: ContextRecallPrompt? = nil,
                                neutralDismissal: Bool = false) throws -> [ContextRecallPrompt] {
        // A dismissal records only a neutral terminal disposition for the
        // originally displayed source. Still validate its exact persisted span
        // and prior mark, but don't require current scoring eligibility.
        let cutoff = neutralDismissal ? Date.distantFuture : now.addingTimeInterval(-minimumDelay)
        let cooldown = neutralDismissal ? Date.distantFuture : now.addingTimeInterval(-sameLemmaCooldown)
        let excludedArticle = neutralDismissal ? nil : excludingArticleID
        let currentBody: String?
        let currentTargets: Set<EntityID>
        if let excludingArticleID = excludedArticle {
            currentBody = try String.fetchOne(db, sql: """
                SELECT text_a FROM comp_text WHERE entity_id = ?
                """, arguments: [excludingArticleID])
            currentTargets = Set(try String.fetchAll(db, sql: """
                SELECT e.src_id FROM edges e JOIN comp_edge_span s ON s.entity_id = e.id
                WHERE e.dst_id = ? AND e.rel_type = 'highlighted_in' AND s.is_target = 1
                """, arguments: [excludingArticleID]))
        } else {
            currentBody = nil
            currentTargets = []
        }
        // Filter known consumed dispositions before the LIMIT. Audit payloads
        // use JSONEncoder's default Date reference-epoch seconds. For a legacy
        // answer-exposing disposition missing the lemma, conservatively wait
        // the cooldown for all candidates; it must never become a fresh success.
        var prompts: [ContextRecallPrompt] = []
        var added = Set<EntityID>()
        let requiredArticle = required?.articleID ?? ""
        let requiredLemma = required?.lemmaId ?? ""
        let pageSize = 96
        // Invalid spans or legacy records may still be found after the SQL
        // filter. Scan bounded additional pages instead of permanently starving
        // every eligible candidate behind the first 96.
        for page in 0..<4 {
            let rows = try Row.fetchAll(db, sql: """
            WITH dispositions AS (
                SELECT
                    CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.articleID') END AS article_id,
                    CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.lemmaId') END AS lemma_id,
                    CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.outcome') END AS outcome,
                    CASE WHEN json_valid(payload_json) THEN json_extract(payload_json, '$.recordedAt') END AS recorded_at
                FROM comp_custom_data
                WHERE entity_id LIKE 'context-recall-%'
            ), marked AS (
                SELECT ev.lemma_id, r.source_id AS article_id, r.entity_id AS region_id,
                       MAX(ev.occurred_at) AS last_mark
                FROM comp_word_event ev JOIN comp_region r ON r.entity_id = ev.region_id
                JOIN nodes a ON a.id = r.source_id AND a.kind = 'article'
                JOIN comp_generation_meta gm ON gm.entity_id = a.id AND gm.mode = 'generate'
                WHERE r.kind = 'generate'
                  AND r.entity_id = 'region-generate-' || a.id
                  AND ev.event_kind IN ('mark_known', 'mark_unknown') AND ev.trust > 0
                  AND a.id <> ? AND a.created_at <= ? AND r.created_at <= ?
                GROUP BY ev.lemma_id, r.source_id, r.entity_id
                HAVING MAX(ev.occurred_at) <= ?
            )
            SELECT marked.lemma_id, marked.article_id, marked.region_id,
                   body.text_a AS body, lemma.text_a AS headword,
                   span.start, span.end, span.surface_form, manifest.manifest_json
            FROM marked
            JOIN comp_text body ON body.entity_id = marked.article_id
            JOIN nodes n ON n.id = marked.lemma_id AND n.kind = 'lemma'
            JOIN comp_text lemma ON lemma.entity_id = n.id
            JOIN comp_generation_manifest manifest ON manifest.entity_id = marked.article_id
            JOIN edges e ON e.src_id = n.id AND e.dst_id = marked.article_id AND e.rel_type = 'highlighted_in'
            JOIN comp_edge_span span ON span.entity_id = e.id AND span.is_target = 1
            WHERE (? = '' OR marked.article_id = ?)
              AND (? = '' OR marked.lemma_id = ?)
              AND NOT EXISTS (
                SELECT 1 FROM dispositions done
                WHERE done.article_id = marked.article_id AND done.lemma_id = marked.lemma_id
            )
              AND NOT EXISTS (
                SELECT 1 FROM dispositions exposed
                WHERE exposed.outcome IN ('revealed','notVerified')
                  AND exposed.recorded_at > ?
                  AND (exposed.lemma_id = marked.lemma_id OR exposed.lemma_id IS NULL)
            )
              AND NOT EXISTS (
                SELECT 1 FROM comp_word_event recent
                WHERE recent.lemma_id = marked.lemma_id
                  AND recent.event_kind = 'context_recall_correct'
                  AND recent.occurred_at > ?
            )
            ORDER BY marked.last_mark DESC, marked.article_id, marked.lemma_id, span.start, e.id
            LIMIT ? OFFSET ?
            """, arguments: [excludedArticle ?? "", cutoff, cutoff, cutoff,
                              requiredArticle, requiredArticle, requiredLemma, requiredLemma,
                              cooldown.timeIntervalSinceReferenceDate, cooldown,
                              pageSize, page * pageSize])

            for row in rows {
                let articleID: EntityID = row["article_id"]
                let lemmaId: EntityID = row["lemma_id"]
                let regionID: EntityID = row["region_id"]
                let id = promptID(articleID: articleID, lemmaId: lemmaId)
                guard !added.contains(id), try storedResult(db, id: id) == nil,
                      let body: String = row["body"],
                      let surface: String = row["surface_form"],
                      let headword: String = row["headword"],
                      let start: Int = row["start"], let end: Int = row["end"],
                      let json: String = row["manifest_json"],
                      let manifest = try? JSONDecoder().decode(GenerationManifest.self, from: Data(json.utf8)),
                      manifest.targets.contains(where: { $0.lemmaId == lemmaId && $0.occurrences > 0 }),
                      // No guessed inflected form or inferred sense as a correct answer.
                      canonicalAnswer(headword) == canonicalAnswer(surface),
                      let masked = maskedSentence(body: body, start: start, end: end, surface: surface)
                else { continue }
                // Do not present a cloze whose answer is visible in the current article.
                if currentTargets.contains(lemmaId) { continue }
                if let currentBody, canonicalAnswer(currentBody).contains(canonicalAnswer(surface)) { continue }
                let prompt = ContextRecallPrompt(id: id, articleID: articleID, lemmaId: lemmaId,
                                                  maskedSentence: masked, expectedSurface: surface,
                                                  regionID: regionID)
                // A required presentation may be a later valid occurrence of this
                // lemma. Don't suppress it merely because an earlier span exists.
                if let required, required != prompt { continue }
                added.insert(id)
                prompts.append(prompt)
            }
            if !prompts.isEmpty || rows.count < pageSize { break }
        }
        return prompts
    }

    static func maskedSentence(body: String, start: Int, end: Int, surface: String) -> String? {
        let chars = Array(body)
        let span = SpanInfo(start: start, end: end, isTarget: true, lemmaId: nil,
                            surfaceForm: surface, replacedFrom: nil)
        guard span.hasLiteralWordBoundaries(in: chars),
              String(chars[start..<end]) == surface else { return nil }
        let boundaries: Set<Character> = [".", "!", "?", "\n", "\r", "。", "！", "？"]
        var lower = start
        var upper = end
        while lower > 0 && !boundaries.contains(chars[lower - 1]) { lower -= 1 }
        while upper < chars.count && !boundaries.contains(chars[upper]) { upper += 1 }
        if upper < chars.count && !chars[upper].isNewline { upper += 1 }
        guard upper - lower <= 360 else { return nil }
        let masked = (String(chars[lower..<start]) + "____" + String(chars[end..<upper]))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // If the answer appears elsewhere in this sentence, don't claim it was hidden.
        guard !canonicalAnswer(masked).contains(canonicalAnswer(surface)),
              masked.filter(\.isLetter).count >= 6 else { return nil }
        return masked
    }
}

private struct ContextRecallSystem: System {
    static let requiresAll: [ComponentID] = []
    struct Context: Sendable {
        let prompt: ContextRecallPrompt
        let response: ContextRecallResponse
        let excludingArticleID: EntityID?
        let now: Date
    }

    func execute(world: World, db: Database, entities: [EntityID], context: Context) throws {
        if try ContextRecall.storedResult(db, id: context.prompt.id) != nil { return }
        let neutralDismissal: Bool
        if case .skip = context.response { neutralDismissal = true }
        else { neutralDismissal = false }
        guard let prompt = try ContextRecall.eligiblePrompts(
            db, excludingArticleID: context.excludingArticleID, now: context.now,
            required: context.prompt, neutralDismissal: neutralDismissal).first
        else { throw ContextRecallError.stalePrompt }

        let outcome: ContextRecallResult.Outcome
        switch context.response {
        case .skip: outcome = .skipped
        case .reveal: outcome = .revealed
        case .answer(let answer):
            let key = ContextRecall.canonicalAnswer(answer)
            guard !key.isEmpty else { throw ContextRecallError.emptyAnswer }
            outcome = key == ContextRecall.canonicalAnswer(prompt.expectedSurface) ? .exactMatch : .notVerified
        }
        let result = ContextRecallResult(outcome: outcome,
            answer: outcome == .skipped ? nil : prompt.expectedSurface, recordedAt: context.now,
            lemmaId: prompt.lemmaId, articleID: prompt.articleID)
        // Disposition audit + optional positive evidence + posterior share one transaction.
        // No raw learner input, no review/card rows, and no changes to explicit mastery.
        try world.registry.insertNode(db, id: prompt.id, kind: .event, createdAt: context.now)
        try world.registry.upsertComponent(db, CustomDataComponent(
            entityId: prompt.id, payloadJson: String(decoding: try JSONEncoder().encode(result), as: UTF8.self)))
        if outcome == .exactMatch {
            let eventId = prompt.id + "-evidence"
            try world.registry.insertNode(db, id: eventId, kind: .event, createdAt: context.now)
            try world.registry.upsertComponent(db, WordEventComponent(
                entityId: eventId, lemmaId: prompt.lemmaId, regionId: prompt.regionID,
                eventKind: WordEventKind.contextRecallCorrect.rawValue, trust: 0.75,
                occurredAt: context.now, detailJson: "{\"source\":\"delayed_context_cloze\",\"cued\":true}"))
            try world.registry.insertEdge(db, id: "we-lemma-\(eventId)", srcId: prompt.lemmaId,
                                          dstId: eventId, rel: .produces, createdAt: context.now)
            try world.registry.insertEdge(db, id: "we-region-\(eventId)", srcId: prompt.regionID,
                                          dstId: eventId, rel: .contains, createdAt: context.now)
            try MasterySystem().execute(world: world, db: db, entities: [], context: .recompute(
                lemmaIds: [prompt.lemmaId]))
        }
    }
}
