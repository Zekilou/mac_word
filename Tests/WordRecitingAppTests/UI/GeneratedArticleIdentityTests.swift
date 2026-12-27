import XCTest
@testable import WordRecitingCore
@testable import WordRecitingUI

@MainActor
final class GeneratedArticleIdentityTests: XCTestCase {
    private var world: World!
    private var settings: AppSettings!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let body = "A resilient person."

    override func setUpWithError() throws {
        world = World(database: try AppDatabase.inMemory())
        suiteName = "GeneratedArticleIdentity-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        settings = AppSettings(defaults: defaults)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func save() throws -> ContentGenContext {
        let article = GeneratedArticle(body: body, spans: [], generatorId: "identity-test", tier: .fast)
        let context = ContentGenContext(article: article, targetLemmas: [],
                                        sourceText: nil, topic: nil, mode: .generate)
        try world.run(ContentGenSystem(), context: context)
        return context
    }

    private func token() throws -> ArticleWordToken {
        try XCTUnwrap(GenerateViewModel.makeArticleWords(body: body, spans: [])
            .first { $0.lemma == "resilient" })
    }

    func testPreallocatedIdentityMatchesCommittedArticleAndIsUnique() throws {
        let a = try save()
        let b = try save()
        XCTAssertNotEqual(a.articleID, b.articleID)
        XCTAssertEqual(try world.graph.loadArticle(id: a.articleID)?.body, body)
        XCTAssertEqual(try world.graph.loadArticle(id: b.articleID)?.body, body)
        XCTAssertEqual(try world.graph.recentArticles(mode: .generate, limit: 20).count, 2)
        // Reuse of the same identity cannot manufacture a second article.
        XCTAssertThrowsError(try world.run(ContentGenSystem(), context: a))
        XCTAssertEqual(try world.graph.recentArticles(mode: .generate, limit: 20).count, 2)
    }

    func testIdenticalBodiesHaveIndependentContextsAndStaleSelectionCannotMark() throws {
        let a = try save()
        let b = try save()
        let vm = GenerateViewModel(world: world, settings: settings)
        let word = try token()

        vm.selectHistory(a.articleID)
        XCTAssertEqual(vm.readingArticleID, a.articleID)
        let selectionA = vm.readingSelectionID
        vm.ensureArticleWords(body: body, spans: [])
        try vm.recordArticleReadingMark(word, body: body, articleID: a.articleID,
                                        selectionID: selectionA, known: true)
        let lemma = try XCTUnwrap(world.graph.findLemmaId(byTextA: word.lemma))

        vm.selectHistory(b.articleID)
        vm.ensureArticleWords(body: body, spans: [])
        XCTAssertEqual(vm.readingArticleID, b.articleID)
        XCTAssertThrowsError(try vm.recordArticleReadingMark(
            word, body: body, articleID: a.articleID, selectionID: selectionA, known: false))
        XCTAssertEqual(try world.graph.wordEvents(lemmaId: lemma).count, 1)

        try vm.recordArticleReadingMark(word, body: body, articleID: b.articleID,
                                        selectionID: vm.readingSelectionID, known: false)
        let regions = Set(try world.graph.wordEvents(lemmaId: lemma).map(\.regionId))
        XCTAssertEqual(regions, [
            RegionRef.generate(articleId: a.articleID, title: nil).id,
            RegionRef.generate(articleId: b.articleID, title: nil).id])
        XCTAssertTrue(regions.allSatisfy { !$0.contains(body) })

        vm.selectHistory(a.articleID)
        // Returning to the same persisted article is a new presentation, but
        // not a new source identity. An old popup from its previous open dies.
        XCTAssertThrowsError(try vm.recordArticleReadingMark(
            word, body: body, articleID: a.articleID, selectionID: selectionA, known: false))
        XCTAssertEqual(try world.graph.wordEvents(lemmaId: lemma).count, 2)
    }

    func testUnsavedReadingPopupCannotManufactureArticleEvidence() throws {
        let vm = GenerateViewModel(world: world, settings: settings)
        let word = try token()
        XCTAssertThrowsError(try vm.recordArticleReadingMark(
            word, body: body, articleID: nil, selectionID: vm.readingSelectionID, known: true))
        XCTAssertNil(try world.graph.findLemmaId(byTextA: word.lemma))
    }

    func testLegacySessionContextDoesNotShareBodyOrGlobalSessionID() throws {
        let first = GenerateViewModel(world: world, settings: settings)
        let second = GenerateViewModel(world: world, settings: settings)
        let word = try token()
        first.setArticleWordExtreme(word, known: false)
        second.setArticleWordExtreme(word, known: true)
        let lemma = try XCTUnwrap(world.graph.findLemmaId(byTextA: word.lemma))
        let regions = Set(try world.graph.wordEvents(lemmaId: lemma).map(\.regionId))
        XCTAssertEqual(regions.count, 2)
        XCTAssertTrue(regions.allSatisfy { $0.hasPrefix("region-generate-reading-session-") })
    }
}
