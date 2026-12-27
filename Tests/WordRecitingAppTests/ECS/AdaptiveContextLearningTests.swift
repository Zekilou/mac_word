import Foundation
import GRDB
import XCTest
@testable import WordRecitingCore

final class AdaptiveContextLearningTests: XCTestCase {
    private func world() throws -> World { World(database: try AppDatabase.inMemory()) }

    private func lemma(_ word: String, in world: World) throws -> EntityID {
        try XCTUnwrap(try ManualTargetResolver.resolve([word], in: world).first)
    }

    private func saveArticle(_ body: String, word: String?, id: EntityID?,
                             world: World) throws -> EntityID {
        let spans: [SpanInfo]
        if let word, let id, let range = body.range(of: word) {
            spans = [SpanInfo(start: body.distance(from: body.startIndex, to: range.lowerBound),
                              end: body.distance(from: body.startIndex, to: range.upperBound),
                              isTarget: true, lemmaId: id, surfaceForm: word, replacedFrom: nil)]
        } else { spans = [] }
        let article = GeneratedArticle(body: body, spans: spans, generatorId: "fixture", tier: .fast)
        let context = ContentGenContext(article: article, targetLemmas: id.map { [$0] } ?? [],
                                        sourceText: nil, topic: nil, mode: .generate)
        try world.run(ContentGenSystem(), context: context)
        return context.articleID
    }

    private func seedPreviousMark(_ world: World) throws -> (EntityID, EntityID, Date) {
        let id = try lemma("resilient", in: world)
        let article = try saveArticle("The resilient team recovered after the storm.",
                                      word: "resilient", id: id, world: world)
        try RegionRecorder(world: world).recordReadingMark(
            surface: "resilient", lemmaId: id, known: false,
            region: .generate(articleId: article, title: nil))
        return (id, article, Date().addingTimeInterval(ContextRecall.minimumDelay + 60))
    }

    private func count(_ table: String, in world: World) throws -> Int {
        try world.database.dbWriter.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
        }
    }

    func testRecommendationsUsePinWeakAndDueButNotUnconfirmedPassiveExposure() throws {
        let world = try world()
        try world.setWordPinned("resilient", pinned: true)
        let pinID = try XCTUnwrap(world.graph.findLemmaId(byTextA: "resilient"))
        let weak = try lemma("trade-off", in: world)
        try RegionRecorder(world: world).recordReadingMark(
            surface: "trade-off", lemmaId: weak, known: false,
            region: .rss(articleId: "earlier", title: nil))

        let due = try lemma("abandon", in: world)
        try world.registry.insertNode(id: "card-due", kind: .card, createdAt: Date())
        try world.registry.insertEdge(id: "inst-card-due", srcId: "card-due", dstId: due,
                                      rel: .instantiates, createdAt: Date())
        let recorder = RegionRecorder(world: world)
        for _ in 0..<8 {
            try recorder.recordRSSSeen(surfaces: ["garden"], region: .rss(articleId: "same", title: nil))
        }
        let garden = try XCTUnwrap(world.graph.findLemmaId(byTextA: "garden"))
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: garden))
        let eventCount = try count("comp_word_event", in: world)

        let now = Date()
        let candidates = try world.graph.recommendContextTargets(now: now)
        XCTAssertEqual(candidates, try world.graph.recommendContextTargets(now: now))
        XCTAssertEqual(Set(candidates.map(\.lemmaId)), Set([pinID, weak, due]))
        XCTAssertTrue(try XCTUnwrap(candidates.first { $0.lemmaId == pinID }).reasons.contains(.pinned))
        XCTAssertTrue(try XCTUnwrap(candidates.first { $0.lemmaId == weak }).reasons.contains(.markedUnknown))
        XCTAssertTrue(try XCTUnwrap(candidates.first { $0.lemmaId == due }).reasons.contains(.newCard))
        XCTAssertEqual(try count("comp_word_event", in: world), eventCount)
        XCTAssertEqual(try count("comp_review_event", in: world), 0)
        XCTAssertEqual(try world.graph.pinnedWords().map(\.lemmaId), [pinID])
    }

    func testRecommendationAvoidsLastGenerationAndExplicitSelection() throws {
        let world = try world()
        try world.setWordPinned("resilient", pinned: true)
        try world.setWordPinned("abandon", pinned: true)
        let first = try XCTUnwrap(world.graph.findLemmaId(byTextA: "resilient"))
        let second = try XCTUnwrap(world.graph.findLemmaId(byTextA: "abandon"))
        _ = try saveArticle("The resilient team returned.", word: "resilient", id: first, world: world)
        let candidates = try world.graph.recommendContextTargets()
        XCTAssertEqual(candidates.map(\.lemmaId), [second])
        XCTAssertTrue(try world.graph.recommendContextTargets(excluding: [second]).isEmpty)
    }

    func testDistinctActualContextsNotRepeatedOpenDriveDiversificationReason() throws {
        let world = try world()
        let id = try lemma("resilient", in: world)
        let recorder = RegionRecorder(world: world)
        for _ in 0..<3 {
            try recorder.recordReadingMark(surface: "resilient", lemmaId: id, known: false,
                                           region: .rss(articleId: "one", title: nil))
        }
        try recorder.recordRSSSeen(surfaces: ["resilient"], region: .rss(articleId: "passive", title: nil))
        let one = try XCTUnwrap(world.graph.recommendContextTargets().first)
        XCTAssertTrue(one.reasons.contains(.fewRecentContexts))
        try recorder.recordReadingMark(surface: "resilient", lemmaId: id, known: false,
                                       region: .rss(articleId: "two", title: nil))
        let two = try XCTUnwrap(world.graph.recommendContextTargets().first)
        XCTAssertFalse(two.reasons.contains(.fewRecentContexts))
    }

    func testGeneratedAndRepeatedExposureAloneCannotBecomeRecall() throws {
        let world = try world()
        let id = try lemma("resilient", in: world)
        let article = try saveArticle("The resilient team returned.", word: "resilient", id: id, world: world)
        for _ in 0..<10 {
            RegionRecorder(world: world).ensure(.generate(articleId: article, title: nil))
        }
        XCTAssertNil(try ContextRecall.nextPrompt(world: world,
            now: Date().addingTimeInterval(ContextRecall.minimumDelay + 60)))
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: id))
        XCTAssertTrue(try world.graph.wordEvents(lemmaId: id).isEmpty)
    }

    func testDelayedExactClozeSharesArticleContextAndNoCardOrQuiz() throws {
        let world = try world()
        let (id, article, later) = try seedPreviousMark(world)
        XCTAssertNil(try ContextRecall.nextPrompt(world: world))
        XCTAssertNil(try ContextRecall.nextPrompt(world: world, excludingArticleID: article, now: later))
        let prompt = try XCTUnwrap(ContextRecall.nextPrompt(world: world, now: later))
        XCTAssertEqual(prompt.articleID, article)
        XCTAssertFalse(prompt.maskedSentence.localizedCaseInsensitiveContains("resilient"))
        XCTAssertTrue(prompt.maskedSentence.contains("____"))
        let oldCount = try world.graph.wordEventCount(lemmaId: id)
        let result = try ContextRecall.respond(to: prompt, with: .answer("RESILIENT"),
                                               world: world, now: later)
        XCTAssertEqual(result.outcome, .exactMatch)
        _ = try ContextRecall.respond(to: prompt, with: .answer("resilient"), world: world, now: later)
        let events = try world.graph.wordEvents(lemmaId: id)
        XCTAssertEqual(events.count, oldCount + 1)
        let recalled = try XCTUnwrap(events.first { $0.kind == WordEventKind.contextRecallCorrect.rawValue })
        XCTAssertEqual(recalled.regionId, RegionRef.generate(articleId: article, title: nil).id)
        XCTAssertLessThan(recalled.trust, 1)
        XCTAssertNil(try world.graph.cardForLemma(id))
        XCTAssertEqual(try count("comp_review_event", in: world), 0)
        XCTAssertEqual(try world.graph.lemmaMastery(lemmaId: id), 1)
        XCTAssertNil(try ContextRecall.nextPrompt(world: world, now: later))
    }

    func testSkipRevealAndAmbiguousInputNeverCountCorrectThenReopen() throws {
        let cases: [(ContextRecallResponse, ContextRecallResult.Outcome)] = [
            (.skip, .skipped), (.reveal, .revealed), (.answer("strong"), .notVerified)
        ]
        for (response, expected) in cases {
            let world = try world()
            let (id, _, later) = try seedPreviousMark(world)
            let before = try world.graph.masteryBelief(lemmaId: id)
            let count = try world.graph.wordEventCount(lemmaId: id)
            let prompt = try XCTUnwrap(ContextRecall.nextPrompt(world: world, now: later))
            let result = try ContextRecall.respond(to: prompt, with: response, world: world, now: later)
            XCTAssertEqual(result.outcome, expected)
            let retry = try ContextRecall.respond(to: prompt, with: .answer("resilient"),
                                                  world: world, now: later)
            XCTAssertEqual(retry.outcome, expected)
            XCTAssertEqual(try world.graph.wordEventCount(lemmaId: id), count)
            XCTAssertEqual(try world.graph.masteryBelief(lemmaId: id), before)
            XCTAssertNil(try ContextRecall.nextPrompt(world: world, now: later))
        }
    }

    func testVisibleAnswerAndRepeatedAnswerInSentenceAreExcluded() throws {
        let world = try world()
        let (_, _, later) = try seedPreviousMark(world)
        let visible = try saveArticle("Another resilient person.", word: nil, id: nil, world: world)
        XCTAssertNil(try ContextRecall.nextPrompt(world: world, excludingArticleID: visible, now: later))
        XCTAssertNotNil(try ContextRecall.nextPrompt(world: world, now: later))
        XCTAssertNil(ContextRecall.maskedSentence(body: "A resilient and resilient person.",
                                                  start: 2, end: 11, surface: "resilient"))
    }

    func testRecallEvidenceAndDispositionRollBackTogether() throws {
        let world = try world()
        let (id, _, later) = try seedPreviousMark(world)
        let prompt = try XCTUnwrap(ContextRecall.nextPrompt(world: world, now: later))
        let before = try world.graph.wordEventCount(lemmaId: id)
        try world.database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER reject_recall_belief BEFORE UPDATE ON comp_mastery_belief
                BEGIN SELECT RAISE(ABORT, 'synthetic recall posterior failure'); END
                """)
            try db.execute(sql: """
                CREATE TRIGGER reject_recall_insert BEFORE INSERT ON comp_mastery_belief
                BEGIN SELECT RAISE(ABORT, 'synthetic recall posterior failure'); END
                """)
        }
        XCTAssertThrowsError(try ContextRecall.respond(to: prompt, with: .answer("resilient"),
                                                        world: world, now: later))
        XCTAssertEqual(try world.graph.wordEventCount(lemmaId: id), before)
        XCTAssertEqual(try ContextRecall.nextPrompt(world: world, now: later), prompt)
        try world.database.dbWriter.write { db in
            try db.execute(sql: "DROP TRIGGER reject_recall_belief")
            try db.execute(sql: "DROP TRIGGER reject_recall_insert")
        }
        XCTAssertEqual(try ContextRecall.respond(to: prompt, with: .answer("resilient"),
                                                  world: world, now: later).outcome, .exactMatch)
    }
    func testRevealOrUnverifiedBlocksFreshSameLemmaFromSecondArticle() throws {
        for response in [ContextRecallResponse.reveal, .answer("strong")] {
            let world = try world()
            let (id, first, later) = try seedPreviousMark(world)
            let second = try saveArticle("The resilient crew repaired their boat.",
                                         word: "resilient", id: id, world: world)
            try RegionRecorder(world: world).recordReadingMark(
                surface: "resilient", lemmaId: id, known: false,
                region: .generate(articleId: second, title: nil))
            let prompt = try XCTUnwrap(ContextRecall.nextPrompt(world: world, now: later))
            let before = try world.graph.wordEventCount(lemmaId: id)
            let terminal = try ContextRecall.respond(to: prompt, with: response, world: world, now: later)
            XCTAssertNotEqual(terminal.outcome, .exactMatch)
            XCTAssertNil(try ContextRecall.nextPrompt(world: world, now: later.addingTimeInterval(1)))
            XCTAssertEqual(try world.graph.wordEventCount(lemmaId: id), before)
            let cooled = later.addingTimeInterval(ContextRecall.sameLemmaCooldown + 1)
            let other = try XCTUnwrap(ContextRecall.nextPrompt(world: world, now: cooled))
            XCTAssertEqual(other.articleID, prompt.articleID == first ? second : first)
            XCTAssertEqual(try ContextRecall.respond(to: other, with: .answer("resilient"),
                                                     world: world, now: cooled).outcome, .exactMatch)
        }
    }

    func testStrictAnswerComparatorPreservesAnnotationsAndCanonicalUnicodeWhitespace() throws {
        XCTAssertNotEqual(ContextRecall.canonicalAnswer("physics[garbage]"), ContextRecall.canonicalAnswer("physics"))
        XCTAssertNotEqual(ContextRecall.canonicalAnswer("physics (n.)"), ContextRecall.canonicalAnswer("physics"))
        XCTAssertEqual(ContextRecall.canonicalAnswer("  TAKE \n UP "), ContextRecall.canonicalAnswer("take up"))
        XCTAssertEqual(ContextRecall.canonicalAnswer("ÉCOLE"), ContextRecall.canonicalAnswer("e\u{301}cole"))
        XCTAssertNil(ContextRecall.maskedSentence(body: "We take up and take   up the task.",
            start: 3, end: 10, surface: "take up"))
        let world = try world()
        let (id, _, later) = try seedPreviousMark(world)
        let prompt = try XCTUnwrap(ContextRecall.nextPrompt(world: world, now: later))
        let before = try world.graph.wordEventCount(lemmaId: id)
        XCTAssertEqual(try ContextRecall.respond(to: prompt, with: .answer("resilient [garbage]"),
                                                  world: world, now: later).outcome, .notVerified)
        XCTAssertEqual(try world.graph.wordEventCount(lemmaId: id), before)
    }

    func testLegacyResultWithoutIdentityDecodesAndConservativelyBlocksRevealCooldown() throws {
        struct OldResult: Codable {
            let outcome: ContextRecallResult.Outcome
            let answer: String?
            let recordedAt: Date
        }
        let world = try world()
        let (_, _, later) = try seedPreviousMark(world)
        let old = OldResult(outcome: .revealed, answer: "resilient", recordedAt: later)
        try world.registry.insertNode(id: "context-recall-legacy", kind: .event, createdAt: later)
        try world.registry.upsertComponent(CustomDataComponent(
            entityId: "context-recall-legacy",
            payloadJson: String(decoding: try JSONEncoder().encode(old), as: UTF8.self)))
        let decoded = try JSONDecoder().decode(ContextRecallResult.self, from: JSONEncoder().encode(old))
        XCTAssertNil(decoded.lemmaId)
        XCTAssertNil(decoded.articleID)
        XCTAssertNil(try ContextRecall.nextPrompt(world: world, now: later))
        XCTAssertNotNil(try ContextRecall.nextPrompt(
            world: world, now: later.addingTimeInterval(ContextRecall.sameLemmaCooldown + 1)))
    }

    func testDismissalAfterSelectionChangedRemainsNeutralAndTerminal() throws {
        let world = try world()
        let (id, article, later) = try seedPreviousMark(world)
        let prompt = try XCTUnwrap(ContextRecall.nextPrompt(world: world, now: later))
        let before = try world.graph.wordEventCount(lemmaId: id)
        // The old source is now selected in the UI, so it can't be scored.
        XCTAssertThrowsError(try ContextRecall.respond(to: prompt, with: .answer("resilient"),
                                                        world: world, excludingArticleID: article, now: later))
        let disposition = try ContextRecall.respond(to: prompt, with: .skip,
                                                     world: world, excludingArticleID: article, now: later)
        XCTAssertEqual(disposition.outcome, .skipped)
        XCTAssertEqual(try world.graph.wordEventCount(lemmaId: id), before)
        XCTAssertNil(try ContextRecall.nextPrompt(world: world, now: later))
    }

    func testConsumedNewest96DoNotStarveOlderEligibleSource() throws {
        let world = try world()
        let (id, older, later) = try seedPreviousMark(world)
        // Make the unconsumed source sort strictly after the consumed sources.
        try world.database.dbWriter.write { db in
            try db.execute(sql: "UPDATE comp_word_event SET occurred_at = ? WHERE region_id = ?",
                           arguments: [later.addingTimeInterval(-86_400),
                                       RegionRef.generate(articleId: older, title: nil).id])
        }
        for _ in 0..<100 {
            let article = try saveArticle("The resilient group continued.",
                                          word: "resilient", id: id, world: world)
            try RegionRecorder(world: world).recordReadingMark(
                surface: "resilient", lemmaId: id, known: false,
                region: .generate(articleId: article, title: nil))
            let auditID = ContextRecall.promptID(articleID: article, lemmaId: id)
            let skipped = ContextRecallResult(outcome: .skipped, answer: nil, recordedAt: later,
                                              lemmaId: id, articleID: article)
            try world.registry.insertNode(id: auditID, kind: .event, createdAt: later)
            try world.registry.upsertComponent(CustomDataComponent(
                entityId: auditID, payloadJson: String(decoding: try JSONEncoder().encode(skipped), as: UTF8.self)))
        }
        XCTAssertEqual(try ContextRecall.nextPrompt(world: world, now: later)?.articleID, older)
    }

}
