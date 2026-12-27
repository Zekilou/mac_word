import XCTest
import SwiftUI
import GRDB
@testable import WordRecitingCore
@testable import WordRecitingUI

final class ContextReadingTextTests: XCTestCase {
    @MainActor func testLiteralProsePreservesParagraphsSurfaceAndOccurrenceLinks() {
        let body = "Battles, yes!\n\nBattles remain."
        let words = GenerateViewModel.makeArticleWords(body: body, spans: [])
        let attributed = ContextReadingText.attributed(body, words: words,
            showStateColors: false, interactive: true, wordState: { _ in .pending })
        XCTAssertEqual(String(attributed.characters), body)
        XCTAssertEqual(words.filter { $0.lemma == "battles" }.map(\.surface), ["Battles", "Battles"])
        let links = attributed.runs.compactMap(\.link)
        XCTAssertEqual(links.count, words.count)
        XCTAssertEqual(Set(links.map(\.path)).count, words.count)
        let repeated = words.filter { $0.lemma == "battles" }
        XCTAssertEqual(ContextReadingText.sentence(in: body, around: repeated[0]), "Battles, yes!")
        XCTAssertEqual(ContextReadingText.sentence(in: body, around: repeated[1]), "Battles remain.")
    }

    @MainActor func testStreamingTextHasNoLinksAndNormalModeDoesNotReadState() {
        let body = "A quiet day."
        let words = GenerateViewModel.makeArticleWords(body: body, spans: [])
        var stateReads = 0
        let attributed = ContextReadingText.attributed(body, words: words,
            showStateColors: false, interactive: false,
            wordState: { _ in stateReads += 1; return .known })
        XCTAssertTrue(attributed.runs.compactMap(\.link).isEmpty)
        XCTAssertEqual(stateReads, 0)
        XCTAssertEqual(String(attributed.characters), body)
    }

    /// RSS 与造文均只读查词；显式按钮才产生 markKnown/markUnknown 自报证据。
    @MainActor func testReadingRenderAndLookupDoNotCreateEvidenceAndMarksAreNotQuizRatings() throws {
        let world = World(database: try AppDatabase.inMemory())
        let body = "A resilient person."
        let token = GenerateViewModel.makeArticleWords(body: body, spans: [])[1]
        XCTAssertNil(try world.graph.findLemmaId(byTextA: token.lemma))
        _ = ContextReadingText.attributed(body, words: [token],
            showStateColors: false, interactive: true, wordState: { _ in .pending })
        XCTAssertNil(try world.graph.findLemmaId(byTextA: token.lemma))

        let recorder = RegionRecorder(world: world)
        let generate = RegionRef.generate(articleId: "generated-article", title: nil)
        try recorder.recordReadingMark(surface: token.surface, known: true, region: generate)
        let id = try XCTUnwrap(world.graph.findLemmaId(byTextA: token.lemma))
        XCTAssertNil(try world.graph.cardForLemma(id))
        XCTAssertEqual(try world.graph.lemmaMastery(lemmaId: id), 2.0)

        // 阅读另外的来源时，同一词使用同一明确自报事件口径。
        let rss = RegionRef.rss(articleId: "rss-article", title: nil)
        try recorder.recordReadingMark(surface: token.surface, lemmaId: id, known: false, region: rss)
        XCTAssertEqual(try world.graph.lemmaMastery(lemmaId: id), 1.0)
        let events = try world.graph.wordEvents(lemmaId: id)
        XCTAssertEqual(Set(events.map(\.kind)), [WordEventKind.markKnown.rawValue, WordEventKind.markUnknown.rawValue])
        XCTAssertEqual(Set(events.map(\.regionId)), [generate.id, rss.id])
        XCTAssertTrue(events.allSatisfy { $0.trust == 1 })
        XCTAssertNil(try world.graph.cardForLemma(id))
    }

    func testReadingNewLemmaAndFeedbackRollbackTogether() throws {
        let world = World(database: try AppDatabase.inMemory())
        try world.database.dbWriter.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_reading_posterior BEFORE INSERT ON comp_mastery_belief
                BEGIN SELECT RAISE(ABORT, 'test failure'); END
                """)
        }
        let region = RegionRef.generate(articleId: "generated-article", title: nil)
        XCTAssertThrowsError(try RegionRecorder(world: world).recordReadingMark(
            surface: "resilient", known: false, region: region))
        XCTAssertNil(try world.graph.findLemmaId(byTextA: "resilient"))
        XCTAssertTrue(try world.graph.wordEvents(regionId: region.id).isEmpty)
    }

    /// 收藏的无卡词仅在显式选择时进入本次造文；保留实际 Lemma 身份。
    @MainActor func testPinSelectionUsesLemmaIDWithoutStudyEvidence() throws {
        let world = World(database: try AppDatabase.inMemory())
        let suiteName = "ContextReadingText-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        try world.setWordPinned("trade-off", pinned: true)
        let pinned = try XCTUnwrap(world.graph.pinnedWords().first)
        let vm = GenerateViewModel(world: world, settings: AppSettings(defaults: defaults))
        XCTAssertTrue(try vm.resolveTargets().isEmpty)
        vm.pickedLemmaIds.insert(pinned.lemmaId)
        XCTAssertEqual(try vm.resolveTargets(), [pinned.lemmaId])
        XCTAssertNil(try world.graph.cardForLemma(pinned.lemmaId))
        XCTAssertNil(try world.graph.lemmaMastery(lemmaId: pinned.lemmaId))
        XCTAssertTrue(try world.graph.wordEvents(lemmaId: pinned.lemmaId).isEmpty)
    }
}
