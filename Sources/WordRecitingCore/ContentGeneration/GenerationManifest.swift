import Foundation
import CryptoKit
import GRDB

/// Immutable provenance for a saved article. This records mapped final target spans,
/// not an independent human/semantic assessment and not evidence of learner mastery.
public struct GenerationManifest: Codable, Sendable, Equatable {
    public struct Target: Codable, Sendable, Equatable {
        public let lemmaId: EntityID
        public let surface: String?
        public let occurrences: Int
        public let omissionReason: String?
    }
    public struct Strategy: Codable, Sendable, Equatable {
        public let mode: String
        public let window: String
        public let fallback: String
    }
    public let schemaVersion: Int
    public let mode: String
    public let generatorId: String
    public let qualityTier: String
    public let terminalStatus: String
    /// No independent article-level semantic score exists at present.
    public let semanticQuality: String
    public let sourceInputSHA256: String?
    public let bodySHA256: String
    public let strategy: Strategy?
    public let requestedModel: GenerationModelConfiguration?
    public let targets: [Target]
    public let invalidTargetSpanCount: Int

    static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func build(db: Database, context: ContentGenContext) throws -> GenerationManifest {
        let article = context.article
        let chars = Array(article.body)
        var requested = Set<EntityID>()
        let targetIds = context.targetLemmas.filter { requested.insert($0).inserted }
        // Deduplicate identical mapped ranges; they are one occurrence, not multiple exposures.
        var occurrences: [EntityID: Set<Range<Int>>] = [:]
        var invalidTargetSpanCount = 0
        for span in article.spans where span.isTarget {
            guard let id = span.lemmaId, requested.contains(id),
                  span.start >= 0, span.end > span.start, span.end <= chars.count,
                  String(chars[span.start..<span.end]) == span.surfaceForm else {
                invalidTargetSpanCount += 1
                continue
            }
            occurrences[id, default: []].insert(span.start..<span.end)
        }

        var surfaces: [EntityID: String] = [:]
        // Batch within SQLite binding limits and the same save transaction.
        for offset in stride(from: 0, to: targetIds.count, by: 400) {
            let batch = Array(targetIds[offset..<min(offset + 400, targetIds.count)])
            let ph = Array(repeating: "?", count: batch.count).joined(separator: ",")
            let rows = try Row.fetchAll(db, sql: """
                SELECT t.entity_id, t.text_a FROM comp_text t JOIN nodes n ON n.id = t.entity_id
                WHERE t.entity_id IN (\(ph)) AND n.kind = 'lemma'
                """, arguments: StatementArguments(batch))
            for row in rows {
                guard let raw: String = row["text_a"] else { continue }
                let id: EntityID = row["entity_id"]
                surfaces[id] = TextSanitizer.clean(raw, preserveLineBreaks: false)
            }
        }
        let targets = targetIds.map { id -> Target in
            let surface = surfaces[id]
            let count = occurrences[id]?.count ?? 0
            let reason: String?
            if count > 0 {
                // A provider's stale skip report cannot override a valid final mapped occurrence.
                reason = nil
            } else if let surface, let skip = article.skippedWords.first(where: {
                $0.word.caseInsensitiveCompare(surface) == .orderedSame
            }) {
                reason = skip.reason
            } else {
                reason = "No mapped target span in final text"
            }
            return Target(lemmaId: id, surface: surface, occurrences: count, omissionReason: reason)
        }
        return GenerationManifest(
            schemaVersion: 1, mode: context.mode.rawValue,
            generatorId: article.generatorId, qualityTier: article.tier.rawValue,
            terminalStatus: "completed", semanticQuality: "notRecorded",
            sourceInputSHA256: context.sourceText.map(hash), bodySHA256: hash(article.body),
            strategy: article.strategy.map { Strategy(mode: $0.mode.rawValue,
                window: $0.window.rawValue, fallback: $0.fallback.rawValue) },
            // Sidecar fallback can change actual provider. Never attribute the requested configuration
            // to an article returned by a different generator.
            requestedModel: context.requestedModel?.generatorId == article.generatorId
                ? context.requestedModel : nil,
            targets: targets, invalidTargetSpanCount: invalidTargetSpanCount)
    }
}

/// Allowlisted request metadata only. No API keys, URLs, model file paths, prompts, or headers.
/// Configuration describes requested settings, not actual provider token consumption.
public struct GenerationModelConfiguration: Codable, Sendable, Equatable {
    public let generatorId: String
    public let provider: String
    public let model: String?
    public let temperature: Double?
    public let contextWindow: Int?
    public let outputTokenLimit: Int?
    public let thinking: Bool?

    public static func capture(from generator: any ContentGenerator) -> GenerationModelConfiguration? {
        guard let local = generator as? LocalLLMGenerator else { return nil }
        let provider: String
        let model: String?
        if let remote = local.client as? OpenAICompatibleClient {
            provider = OpenAICompatibleClient.identifier
            model = remote.model
        } else if local.client is LlamaCPPClient {
            provider = LlamaCPPClient.identifier
            model = nil // local model path is deliberately not persisted
        } else {
            return nil // unknown providers' metadata is not guessed
        }
        return GenerationModelConfiguration(generatorId: LocalLLMGenerator.identifier,
            provider: provider, model: model, temperature: local.temperature,
            contextWindow: local.contextWindow, outputTokenLimit: local.outputTokenLimit,
            thinking: local.isThinking)
    }
}

extension SchemaMigrator {
    static func registerGenerationManifest(_ migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v12_generation_manifest") { db in
            try db.execute(sql: """
                CREATE TABLE comp_generation_manifest (
                    entity_id TEXT PRIMARY KEY REFERENCES nodes(id) ON DELETE CASCADE,
                    manifest_json TEXT NOT NULL
                )
                """)
        }
    }
}

extension GraphQueries {
    /// Legacy articles have no manifest. nil means unavailable, not zero coverage.
    public func generationManifest(articleId: EntityID) throws -> GenerationManifest? {
        try database.dbWriter.read { db in
            guard let json = try String.fetchOne(db, sql: """
                SELECT manifest_json FROM comp_generation_manifest WHERE entity_id = ?
                """, arguments: [articleId]) else { return nil }
            return try JSONDecoder().decode(GenerationManifest.self, from: Data(json.utf8))
        }
    }
}
