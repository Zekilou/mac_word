import XCTest
import Foundation
import GRDB
@testable import WordRecitingCore

final class GenerationManifestTests: XCTestCase {
    private func setupWorld() throws -> (World, EntityID, EntityID) {
        let world = World(database: try AppDatabase.inMemory())
        try world.setWordPinned("oak", pinned: true)
        try world.setWordPinned("birch", pinned: true)
        let oak = try XCTUnwrap(world.graph.findLemmaId(byTextA: "oak"))
        let birch = try XCTUnwrap(world.graph.findLemmaId(byTextA: "birch"))
        return (world, oak, birch)
    }

    func testFinalCoverageReconcilesStaleSkippedAndInvalidSpans() throws {
        let (world, oak, birch) = try setupWorld()
        let body = "🌳 Oak, oak."
        let first = SpanInfo(start: 2, end: 5, isTarget: true, lemmaId: oak, surfaceForm: "Oak", replacedFrom: nil)
        let second = SpanInfo(start: 7, end: 10, isTarget: true, lemmaId: oak, surfaceForm: "oak", replacedFrom: nil)
        let invalid = SpanInfo(start: 7, end: 10, isTarget: true, lemmaId: birch, surfaceForm: "birch", replacedFrom: nil)
        let article = GeneratedArticle(body: body, spans: [first, first, second, invalid],
            generatorId: "rule-based", tier: .fast,
            skippedWords: [SkippedWord(word: "oak", reason: "stale skip"),
                           SkippedWord(word: "birch", reason: "not natural")])
        try world.run(ContentGenSystem(), context: ContentGenContext(
            article: article, targetLemmas: [oak, birch, oak],
            sourceText: "Forest", topic: nil, mode: .rewrite))
        let id = try XCTUnwrap(world.graph.recentArticles(mode: .rewrite, limit: 1).first?.id)
        let manifest = try XCTUnwrap(world.graph.generationManifest(articleId: id))
        XCTAssertEqual(manifest.targets.map(\.lemmaId), [oak, birch])
        XCTAssertEqual(manifest.targets.map(\.occurrences), [2, 0])
        XCTAssertNil(manifest.targets[0].omissionReason)
        XCTAssertEqual(manifest.targets[1].omissionReason, "not natural")
        XCTAssertEqual(manifest.invalidTargetSpanCount, 1)
        XCTAssertEqual(try world.graph.loadArticle(id: id)?.spans.count, 2)
        XCTAssertEqual(manifest.terminalStatus, "completed")
        XCTAssertEqual(manifest.semanticQuality, "notRecorded")
        XCTAssertEqual(manifest.bodySHA256, GenerationManifest.hash(body))
        XCTAssertEqual(manifest.sourceInputSHA256, GenerationManifest.hash("Forest"))
        XCTAssertTrue(try world.graph.wordEvents(lemmaId: oak).isEmpty)
        XCTAssertNil(try world.graph.cardForLemma(oak))
    }

    func testPartialTargetCannotCountInManifestOrPersistedHistory() throws {
        let (world, oak, _) = try setupWorld()
        let body = "A cloak."
        let partial = SpanInfo(start: 4, end: 7, isTarget: true, lemmaId: oak,
                               surfaceForm: "oak", replacedFrom: nil)
        let article = GeneratedArticle(body: body, spans: [partial], generatorId: "rule-based", tier: .fast)
        let context = ContentGenContext(article: article, targetLemmas: [oak],
                                        sourceText: nil, topic: nil, mode: .generate)
        try world.run(ContentGenSystem(), context: context)
        let manifest = try XCTUnwrap(world.graph.generationManifest(articleId: context.articleID))
        XCTAssertEqual(manifest.targets.first?.occurrences, 0)
        XCTAssertEqual(manifest.invalidTargetSpanCount, 1)
        XCTAssertEqual(try world.graph.loadArticle(id: context.articleID)?.spans.count, 0)
    }

    func testWrongLiteralWithRequestedIDCannotCountOrBecomeReadingEvidence() throws {
        let (world, oak, _) = try setupWorld()
        let span = SpanInfo(start: 0, end: 5, isTarget: true, lemmaId: oak,
                            surfaceForm: "Birch", replacedFrom: nil)
        let article = GeneratedArticle(body: "Birch stands here.", spans: [span],
            generatorId: "rule-based", tier: .fast, plan: "fixture")
        let context = ContentGenContext(article: article, targetLemmas: [oak],
                                        sourceText: nil, topic: nil, mode: .generate)
        try world.run(ContentGenSystem(), context: context)
        let manifest = try XCTUnwrap(world.graph.generationManifest(articleId: context.articleID))
        XCTAssertEqual(manifest.targets.first?.occurrences, 0)
        XCTAssertEqual(manifest.invalidTargetSpanCount, 1)
        XCTAssertEqual(try world.graph.loadArticle(id: context.articleID)?.spans.count, 0)
        let readable = GenerationManifest.validatedForReading(article, manifest: manifest)
        XCTAssertTrue(readable.spans.isEmpty)
        XCTAssertEqual(readable.plan, "fixture")
    }

    func testManifestWriteFailureRollsBackArticle() throws {
        let (world, oak, _) = try setupWorld()
        try world.database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_generation_manifest BEFORE INSERT ON comp_generation_manifest
                BEGIN SELECT RAISE(ABORT, 'test manifest failure'); END
                """)
        }
        let article = GeneratedArticle(body: "Oak stands here.", spans: [],
            generatorId: "rule-based", tier: .fast)
        XCTAssertThrowsError(try world.run(ContentGenSystem(), context: ContentGenContext(
            article: article, targetLemmas: [oak], sourceText: nil, topic: nil)))
        XCTAssertTrue(try world.graph.recentArticles(mode: .rewrite, limit: 10).isEmpty)
        let count = try world.database.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM nodes WHERE kind = 'article'")
        }
        XCTAssertEqual(count, 0)
    }

    func testLegacyArticleUnknownManifestAndEmptyBodyNotSaved() throws {
        let world = World(database: try AppDatabase.inMemory())
        try world.database.dbWriter.write { db in
            try world.registry.insertNode(db, id: "legacy", kind: .article, createdAt: Date())
        }
        XCTAssertNil(try world.graph.generationManifest(articleId: "legacy"))
        let empty = GeneratedArticle(body: " ", spans: [], generatorId: "rule-based", tier: .fast)
        XCTAssertThrowsError(try world.run(ContentGenSystem(), context: ContentGenContext(
            article: empty, targetLemmas: [], sourceText: nil, topic: nil)))
        XCTAssertTrue(try world.graph.recentArticles(mode: .rewrite, limit: 10).isEmpty)
    }

    func testConfigurationAllowlistDoesNotRetainSecretsOrEndpoint() throws {
        let client = OpenAICompatibleClient(baseURL: "https://private-test.invalid/v1",
            apiKey: "test-secret-NOT-REAL", model: "mock-model")
        let generator = LocalLLMGenerator(client: client, temperature: 0.4, contextWindow: 4096)
        let config = try XCTUnwrap(GenerationModelConfiguration.capture(from: generator))
        let json = String(decoding: try JSONEncoder().encode(config), as: UTF8.self)
        XCTAssertEqual(config.model, "mock-model")
        XCTAssertEqual(config.contextWindow, 4096)
        XCTAssertFalse(json.contains("test-secret"))
        XCTAssertFalse(json.contains("private-test"))
    }
}
