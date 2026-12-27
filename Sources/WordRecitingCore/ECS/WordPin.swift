import Foundation
import GRDB

/// 主动学习意图独立于学习证据。组件存在代表 Pin；删除组件只取消收藏。
/// 不创建卡片、不改变掌握度、不增加词事件或暴露计数。
struct WordPinComponent: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "comp_word_pin"
    let entityId: EntityID
    let pinnedAt: Date

    enum CodingKeys: String, CodingKey {
        case entityId = "entity_id"
        case pinnedAt = "pinned_at"
    }
}

public enum WordPinError: Error, Equatable, Sendable {
    case emptyWord
    case lemmaNotFound(EntityID)
}

/// Reuse the application's lemma identity rather than creating a second word list.
/// Exact known text wins; otherwise the existing normalization is the fallback.
private enum WordPinLookup {
    static func find(_ db: Database, graph: GraphQueries, word: String) throws -> EntityID? {
        let cleaned = WordNormalizer.clean(word.trimmingCharacters(in: .whitespacesAndNewlines))
        guard !cleaned.isEmpty else { return nil }
        if let exact = try graph.findLemmaId(db, byTextA: cleaned) { return exact }
        let normalized = WordNormalizer.normalize(cleaned)
        guard !normalized.isEmpty else { return nil }
        return try graph.findLemmaId(db, byTextA: normalized)
    }
}

struct WordPinSystem: System {
    static let requiresAll: [ComponentID] = []

    enum Context: Sendable {
        case word(String, pinned: Bool, definition: String?)
        case lemma(EntityID, pinned: Bool)
    }

    func execute(world: World, db: Database, entities: [EntityID], context: Context) throws {
        switch context {
        case .word(let word, let pinned, let definition):
            if let id = try WordPinLookup.find(db, graph: world.graph, word: word) {
                try Self.set(world: world, db: db, id: id, pinned: pinned)
            } else if pinned {
                let cleaned = WordNormalizer.clean(word.trimmingCharacters(in: .whitespacesAndNewlines))
                guard !WordNormalizer.normalize(cleaned).isEmpty else { throw WordPinError.emptyWord }
                let cleanDefinition = TextSanitizer.clean(definition, preserveLineBreaks: true)
                guard let id = try LemmaSystem.findOrCreateLemma(
                    world: world, db: db,
                    input: LemmaInput(textA: cleaned, textB: cleanDefinition,
                                      source: "pin", definition: cleanDefinition))
                else { throw WordPinError.emptyWord }
                try Self.set(world: world, db: db, id: id, pinned: true)
            }
        case .lemma(let id, let pinned):
            try Self.set(world: world, db: db, id: id, pinned: pinned)
        }
    }

    private static func set(world: World, db: Database, id: EntityID, pinned: Bool) throws {
        guard try world.registry.fetchNode(db, id: id)?.kind == .lemma else {
            if pinned { throw WordPinError.lemmaNotFound(id) }
            return
        }
        if pinned {
            // Repeated Pin preserves original order and timestamp.
            let existing: WordPinComponent? = try world.registry.fetchComponents(
                db, for: id, table: WordPinComponent.databaseTableName)
            guard existing == nil else { return }
            try world.registry.upsertComponent(db, WordPinComponent(entityId: id, pinnedAt: Date()))
        } else {
            // Delete only the pin component, never the lemma or associated learning data.
            try db.execute(sql: "DELETE FROM comp_word_pin WHERE entity_id = ?", arguments: [id])
        }
    }
}

public extension World {
    /// Set explicit intent for a word typed or selected by the user.
    /// May create a bare lemma, but cannot create evidence, mastery or a card.
    func setWordPinned(_ word: String, pinned: Bool, definition: String? = nil) throws {
        try run(WordPinSystem(), context: .word(word, pinned: pinned, definition: definition))
    }

    /// Prefer this API when a reading/list already resolved the lemma identity.
    func setLemmaPinned(_ lemmaId: EntityID, pinned: Bool) throws {
        try run(WordPinSystem(), context: .lemma(lemmaId, pinned: pinned))
    }
}

public extension GraphQueries {
    func isWordPinned(_ word: String) throws -> Bool {
        try database.dbWriter.read { db in
            guard let id = try WordPinLookup.find(db, graph: self, word: word) else { return false }
            return try Self.isLemmaPinned(db, lemmaId: id)
        }
    }

    func isLemmaPinned(_ lemmaId: EntityID) throws -> Bool {
        try database.dbWriter.read { db in try Self.isLemmaPinned(db, lemmaId: lemmaId) }
    }

    private static func isLemmaPinned(_ db: Database, lemmaId: EntityID) throws -> Bool {
        try Int.fetchOne(db, sql: """
            SELECT 1 FROM comp_word_pin WHERE entity_id = ?
            """, arguments: [lemmaId]) != nil
    }

    /// Ordered collection of actual pinned lemmas, including those with no card or prior evidence.
    /// Reading/generation callers may offer these as explicit targets; this query never marks them
    /// due and never creates or adjusts a review schedule.
    func pinnedWords() throws -> [WordCore] {
        try database.dbWriter.read { db in
            try Row.fetchAll(db, sql: """
                SELECT \(Self.wordCoreColumnsByLemma)
                \(Self.wordCoreFromByLemma)
                  AND n.id IN (SELECT entity_id FROM comp_word_pin)
                ORDER BY (SELECT pinned_at FROM comp_word_pin WHERE entity_id = n.id) DESC, n.id
                """).map(Self.makeWordCore)
        }
    }
}
