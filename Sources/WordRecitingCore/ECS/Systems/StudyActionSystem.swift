import Foundation
import GRDB

/// A single user-initiated flashcard score. The card's answer has already been
/// shown; this is self-report, not an independently scored recall test.
public struct StudyAction: Sendable, Codable, Equatable {
    public let id: UUID
    public let cardId: EntityID
    public let rating: Rating
    public let reviewedAt: Date
    public let policyID: SchedulerID

    public init(id: UUID = UUID(), cardId: EntityID, rating: Rating,
                reviewedAt: Date = Date(), policyID: SchedulerID = .sm2) {
        self.id = id
        self.cardId = cardId
        self.rating = rating
        self.reviewedAt = reviewedAt
        self.policyID = policyID
    }
}

public enum StudyActionError: Error, LocalizedError, Sendable {
    case invalidCard, missingAction, reusedID, alreadyUndone, changedSinceRating, corruptAction

    public var errorDescription: String? {
        switch self {
        case .invalidCard: return "卡片或对应词元不存在"
        case .missingAction: return "找不到该评分记录"
        case .reusedID: return "评分操作标识已被其他评分使用"
        case .alreadyUndone: return "该评分已撤销，请重新评分"
        case .changedSinceRating: return "评分后该卡已有其他修改，不能安全撤销"
        case .corruptAction: return "评分审计记录不完整"
        }
    }
}

/// The active review and word-event projections keep existing query contracts.
/// A separate, immutable-identity audit node preserves the entire original
/// review, word event and before/after schedule, even after corrections.
/// Uses existing comp_custom_data; no schema migration or inferred legacy undo.
struct StudyActionAudit: Sendable, Codable {
    let action: StudyAction
    let before: ScheduleStateComponent?
    let after: ScheduleStateComponent
    let review: ReviewEventComponent
    let evidence: WordEventComponent?
    var undoneAt: Date?
}

public struct StudyActionSystem: System {
    public init() {}
    public static let requiresAll: [ComponentID] = []

    public enum Context: Sendable {
        case rate(StudyAction)
        case undo(actionID: UUID, at: Date)
    }

    public func execute(world: World, db: Database, entities: [EntityID],
                        context: Context) throws {
        switch context {
        case .rate(let action):
            try rate(world: world, db: db, action: action)
        case .undo(let id, let date):
            try undo(world: world, db: db, id: id, date: date)
        }
    }

    static func auditID(_ id: UUID) -> EntityID { "study-action-\(id.uuidString)" }
    static func reviewID(_ id: UUID) -> EntityID { "review-\(id.uuidString)" }
    static func evidenceID(_ id: UUID) -> EntityID { "word-event-study-\(id.uuidString)" }

    private func loadAudit(world: World, db: Database, id: UUID) throws -> StudyActionAudit? {
        let nodeId = Self.auditID(id)
        guard let component: CustomDataComponent = try world.registry.fetchComponents(
            db, for: nodeId, table: CustomDataComponent.databaseTableName) else {
            if try world.registry.fetchNode(db, id: nodeId) != nil {
                throw StudyActionError.corruptAction
            }
            return nil
        }
        guard let json = component.payloadJson else { throw StudyActionError.corruptAction }
        let audit = try JSONDecoder().decode(StudyActionAudit.self, from: Data(json.utf8))
        guard audit.action.id == id else { throw StudyActionError.corruptAction }
        return audit
    }

    private func saveAudit(world: World, db: Database, audit: StudyActionAudit) throws {
        let data = try JSONEncoder().encode(audit)
        try world.registry.upsertComponent(db, CustomDataComponent(
            entityId: Self.auditID(audit.action.id), payloadJson: String(decoding: data, as: UTF8.self)))
    }

    private func rate(world: World, db: Database, action: StudyAction) throws {
        if let existing = try loadAudit(world: world, db: db, id: action.id) {
            guard existing.action == action else { throw StudyActionError.reusedID }
            guard existing.undoneAt == nil else { throw StudyActionError.alreadyUndone }
            // Retrying the very same committed command must not score twice.
            return
        }
        guard try world.registry.fetchNode(db, id: action.cardId)?.kind == .card else {
            throw StudyActionError.invalidCard
        }
        let lemmaId = try world.graph.lemmaIdForCard(db, cardId: action.cardId)
        if let lemmaId, try world.registry.fetchNode(db, id: lemmaId)?.kind != .lemma {
            throw StudyActionError.invalidCard
        }
        // Legacy unlinked cards are intentionally still due-eligible. A score
        // without a verified lemma link changes only card schedule/review, not
        // a guessed word identity or fabricated learning evidence.
        let before: ScheduleStateComponent? = try world.registry.fetchComponents(
            db, for: action.cardId, table: ScheduleStateComponent.databaseTableName)
        try StudySystem().execute(world: world, db: db, entities: [], context: .init(
            cardId: action.cardId, rating: action.rating, reviewedAt: action.reviewedAt,
            policyID: action.policyID, operationID: action.id))

        var evidence: WordEventComponent? = nil
        if let lemmaId {
            let region = RegionRef.study(cardId: action.cardId)
            try RegionSystem().execute(world: world, db: db, entities: [], context: .ensure(region))
            // Four-button rating is a guided self-report after revealing the answer.
            // Again/Good/Easy convey directional information at reduced trust, not
            // a verified recall outcome. Hard is ambiguous: retain it in the review
            // history and an observed event, but don't manufacture a negative belief.
            let kind: WordEventKind
            let trust: Double
            switch action.rating {
            case .again: kind = .markUnknown; trust = 0.6
            case .hard: kind = .seen; trust = 0
            case .good, .easy: kind = .markKnown; trust = 0.6
            }
            let eventId = Self.evidenceID(action.id)
            let detail = "{\"source\":\"flashcard_self_report\",\"answer_revealed\":true,\"rating\":\(action.rating.rawValue)}"
            try world.registry.insertNode(db, id: eventId, kind: .event, createdAt: action.reviewedAt)
            try world.registry.upsertComponent(db, WordEventComponent(
                entityId: eventId, lemmaId: lemmaId, regionId: region.id,
                eventKind: kind.rawValue, trust: trust, occurredAt: action.reviewedAt,
                detailJson: detail))
            try world.registry.insertEdge(db, id: "we-lemma-\(eventId)", srcId: lemmaId,
                                          dstId: eventId, rel: .produces, createdAt: action.reviewedAt)
            try world.registry.insertEdge(db, id: "we-region-\(eventId)", srcId: region.id,
                                          dstId: eventId, rel: .contains, createdAt: action.reviewedAt)
            try MasterySystem().execute(world: world, db: db, entities: [], context: .recompute(
                lemmaIds: [lemmaId]))

            guard let saved: WordEventComponent = try world.registry.fetchComponents(
                db, for: eventId, table: WordEventComponent.databaseTableName) else {
                throw StudyActionError.corruptAction
            }
            evidence = saved
        }

        guard let after: ScheduleStateComponent = try world.registry.fetchComponents(
                db, for: action.cardId, table: ScheduleStateComponent.databaseTableName),
              let review: ReviewEventComponent = try world.registry.fetchComponents(
                db, for: Self.reviewID(action.id), table: ReviewEventComponent.databaseTableName) else {
            throw StudyActionError.corruptAction
        }
        try world.registry.insertNode(db, id: Self.auditID(action.id), kind: .event,
                                      createdAt: action.reviewedAt)
        try saveAudit(world: world, db: db, audit: StudyActionAudit(
            action: action, before: before, after: after, review: review,
            evidence: evidence, undoneAt: nil))
    }

    private func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    private func undo(world: World, db: Database, id: UUID, date: Date) throws {
        guard var audit = try loadAudit(world: world, db: db, id: id) else {
            throw StudyActionError.missingAction
        }
        if audit.undoneAt != nil { return }
        let cardId = audit.action.cardId
        guard try world.registry.fetchNode(db, id: cardId)?.kind == .card,
              try world.graph.lemmaIdForCard(db, cardId: cardId) == audit.evidence?.lemmaId,
              let current: ScheduleStateComponent = try world.registry.fetchComponents(
                db, for: cardId, table: ScheduleStateComponent.databaseTableName),
              let review: ReviewEventComponent = try world.registry.fetchComponents(
                db, for: Self.reviewID(id), table: ReviewEventComponent.databaseTableName),
              try encoded(current) == encoded(audit.after),
              try encoded(review) == encoded(audit.review) else {
            throw StudyActionError.changedSinceRating
        }
        let evidence: WordEventComponent? = try world.registry.fetchComponents(
            db, for: Self.evidenceID(id), table: WordEventComponent.databaseTableName)
        guard try encoded(evidence) == encoded(audit.evidence) else {
            throw StudyActionError.changedSinceRating
        }
        // Reject later active scores (including same timestamp or a backdated score).
        // The actual schedule snapshot check also catches non-review schedule edits.
        let newer = try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM comp_review_event
            WHERE target_card_id = ? AND rowid >
              (SELECT rowid FROM comp_review_event WHERE entity_id = ?)
            """, arguments: [cardId, Self.reviewID(id)]) ?? 0
        guard newer == 0 else { throw StudyActionError.changedSinceRating }

        // Preserve the complete raw originals in the audit record, then remove
        // only their active projections so existing queries/replays cannot count
        // a corrected score as a second learning opportunity.
        audit.undoneAt = date
        try saveAudit(world: world, db: db, audit: audit)
        try world.registry.deleteNode(db, id: Self.reviewID(id))
        if audit.evidence != nil { try world.registry.deleteNode(db, id: Self.evidenceID(id)) }
        if let before = audit.before {
            try world.registry.upsertComponent(db, before)
        } else {
            try world.registry.deleteComponent(db, entityId: cardId, component: .scheduleState)
        }
        // Other evidence may have arrived in the meantime; replay, never restore
        // a stale posterior snapshot or affect unrelated word events.
        if let evidence = audit.evidence {
            try MasterySystem().execute(world: world, db: db, entities: [], context: .recompute(
                lemmaIds: [evidence.lemmaId]))
        }
    }
}
