import XCTest
import GRDB
@testable import WordRecitingCore
@testable import WordRecitingUI

@MainActor
final class RSSViewModelTests: XCTestCase {

    private var appDB: AppDatabase!
    private var world: World!
    private var store: RSSSourceStore!
    private var vm: RSSViewModel!

    private static let httpResponse = HTTPURLResponse(
        url: URL(string: "https://test.local")!,
        statusCode: 200, httpVersion: nil, headerFields: nil)!

    private let rssXML = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0">
      <channel>
        <title>Test Feed</title>
        <item>
          <title>Weather today</title>
          <link>https://example.com/1</link>
          <description>The weather is warm and sunny today.</description>
          <guid>1</guid>
          <pubDate>Mon, 10 Aug 2026 12:00:00 GMT</pubDate>
        </item>
      </channel>
    </rss>
    """

    override func setUpWithError() throws {
        appDB = try AppDatabase.inMemory()
        world = World(database: appDB)
        store = RSSSourceStore(defaults: UserDefaults(
            suiteName: "test-rss-\(UUID().uuidString)")!)
        vm = RSSViewModel(world: world, store: store)
        // 注入 mock 网络：所有请求返回测试 RSS
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        StubURLProtocol.handler = { _ in
            (HTTPURLResponse(url: URL(string: "https://test.local")!,
                             statusCode: 200, httpVersion: nil, headerFields: nil)!,
             Data("""
             <?xml version="1.0"?>
             <rss version="2.0" xmlns:content="http://purl.org/rss/1.0/modules/content/"><channel>
             <item><title>Weather today</title><link>https://example.com/1</link>
             <description>The weather is warm and sunny today.</description>
             <content:encoded><![CDATA[<p>The weather is warm and sunny today.</p><p>Many people enjoy the sunny weather by the sea.</p>]]></content:encoded>
             <guid>1</guid></item>
             </channel></rss>
             """.utf8))
        }
        vm.sessionOverride = URLSession(configuration: config)
    }

    private func count(_ sql: String, _ args: StatementArguments = []) throws -> Int {
        try appDB.dbWriter.read { db in
            try Int.fetchOne(db, sql: sql, arguments: args)
        } ?? 0
    }

    /// 轮询等待 items 填充。
    private func waitForItems(_ target: Int) async {
        for _ in 0..<100 where vm.items.count < target {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    /// 轮询等待文章加载完成（抓原文为异步，words 非空且不在抓取中）。
    private func waitForArticle() async {
        for _ in 0..<100 where vm.words.isEmpty || vm.isFetchingArticle {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    // MARK: - 源

    func testBuiltInSourcesPresent() {
        XCTAssertGreaterThan(vm.sources.count, 0)
        XCTAssertTrue(vm.sources.contains { $0.builtIn })
    }

    func testFetchSourceParsesItems() async throws {
        let src = try XCTUnwrap(vm.sources.first)
        vm.selectSource(src.id)
        await waitForItems(1)
        XCTAssertEqual(vm.items.count, 1)
        XCTAssertEqual(vm.items.first?.title, "Weather today")
    }

    // MARK: - 阅读：自动 seen，不判定会/不会

    func testSelectArticleMarksSeenNotKnown() async throws {
        let src = try XCTUnwrap(vm.sources.first)
        vm.selectSource(src.id)
        await waitForItems(1)

        vm.selectArticle(try XCTUnwrap(vm.items.first))
        XCTAssertFalse(vm.words.isEmpty, "应提取词元")
        // 全文优先：content:encoded 两段 > summary 一句
        XCTAssertEqual(vm.articleText,
                       "The weather is warm and sunny today.\nMany people enjoy the sunny weather by the sea.")

        // 全部词写入 seen（mastery=0），不判定会/不会
        XCTAssertEqual(try count("SELECT COUNT(*) FROM comp_user_known"), vm.words.count)
        let weather = try XCTUnwrap(vm.words.first { $0.lemma == "weather" })
        let lemmaId = try XCTUnwrap(world.graph.findLemmaId(byTextA: "weather"))
        XCTAssertEqual(try world.graph.lemmaMastery(lemmaId: lemmaId), 0.0,
                       "出现过但不判定会/不会")
        XCTAssertEqual(vm.markState(for: weather), .seen, "词块应为蓝色（出现过）")
    }

    func testToggleSeenToUnknownThenKnown() async throws {
        let src = try XCTUnwrap(vm.sources.first)
        vm.selectSource(src.id)
        await waitForItems(1)
        vm.selectArticle(try XCTUnwrap(vm.items.first))

        let weather = try XCTUnwrap(vm.words.first { $0.lemma == "weather" })
        XCTAssertEqual(vm.markState(for: weather), .seen)

        // 蓝（seen）点击 → 红（不会）
        vm.toggle(weather)
        XCTAssertEqual(vm.markState(for: weather), .unknown)
        let lemmaId = try XCTUnwrap(world.graph.findLemmaId(byTextA: "weather"))
        XCTAssertEqual(try world.graph.lemmaMastery(lemmaId: lemmaId), 1.0)

        // 红点击 → 全局显式标记「会」；但概率主口径下模型重放事件流
        //（seen + 不会 + 会）后验仍在中间区间，故显示为「学习中」而非「已会」。
        vm.toggle(weather)
        XCTAssertEqual(try world.graph.lemmaMastery(lemmaId: lemmaId), 2.0)
        guard case .learning = vm.markState(for: weather) else {
            return XCTFail("冲突信号后应为 learning，实际 \(vm.markState(for: weather))")
        }
    }

    // MARK: - 只有摘要的源 → 抓原文提取正文

    func testFetchFullArticleWhenOnlySummary() async throws {
        // 源 RSS 无 content:encoded（只有摘要）；原文链接返回可提取正文的 HTML
        StubURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("example.com") {
                // 原文页面
                return (Self.httpResponse, Data("""
                    <html><body><nav>Nav menu items here</nav>
                    <article><p>Authorities issued a severe storm warning for coastal areas today.</p>
                    <p>Residents should prepare for heavy rain and strong winds throughout the evening.</p></article>
                    </body></html>
                    """.utf8))
            }
            // 源 RSS（无 content:encoded，只有摘要）
            return (Self.httpResponse,
                    Data("""
                    <?xml version="1.0"?>
                    <rss version="2.0"><channel>
                    <item><title>Storm warning</title><link>https://example.com/1</link>
                    <description>Storm warning summary text only.</description><guid>1</guid></item>
                    </channel></rss>
                    """.utf8))
        }
        let src = try XCTUnwrap(vm.sources.first)
        vm.selectSource(src.id)
        await waitForItems(1)
        vm.selectArticle(try XCTUnwrap(vm.items.first))
        await waitForArticle()

        XCTAssertFalse(vm.words.isEmpty, "应提取词元")
        XCTAssertTrue(vm.articleText.contains("Authorities issued a severe storm warning"),
                      "应使用抓取提取的正文")
        XCTAssertTrue(vm.articleText.contains("Residents should prepare"),
                      "正文应含第二段")
        XCTAssertFalse(vm.articleText.contains("Nav menu"), "导航不应混入正文")
    }

    func testFetchFailsFallsBackToSummary() async throws {
        // 原文链接请求失败 → 回退摘要
        StubURLProtocol.handler = { request in
            let url = request.url!.absoluteString
            if url.contains("example.com") {
                throw URLError(.cannotConnectToHost)
            }
            return (Self.httpResponse,
                    Data("""
                    <?xml version="1.0"?>
                    <rss version="2.0"><channel>
                    <item><title>Storm warning</title><link>https://example.com/1</link>
                    <description>Storm warning summary text only.</description><guid>1</guid></item>
                    </channel></rss>
                    """.utf8))
        }
        let src = try XCTUnwrap(vm.sources.first)
        vm.selectSource(src.id)
        await waitForItems(1)
        vm.selectArticle(try XCTUnwrap(vm.items.first))
        await waitForArticle()

        XCTAssertEqual(vm.articleText, "Storm warning summary text only.", "抓取失败回退摘要")
        XCTAssertNil(vm.errorMessage, "有摘要时静默回退，不报错")
    }

    // MARK: - 已有会/不会的词不受 seen 影响

    func testKnownWordStaysGreenAfterSeen() async throws {
        // 预置 weather = 会
        try world.run(UserKnownSystem(), context: .batch(
            words: [("weather", true)], source: "init"))

        let src = try XCTUnwrap(vm.sources.first)
        vm.selectSource(src.id)
        await waitForItems(1)
        vm.selectArticle(try XCTUnwrap(vm.items.first))

        let weather = try XCTUnwrap(vm.words.first { $0.lemma == "weather" })
        XCTAssertEqual(vm.markState(for: weather), .known, "已有会记录保持绿")
    }

    func testReopeningSameArticleDoesNotCreateIndependentEvidence() throws {
        let first = RSSItem(id: "one", title: "Trade-off", link: "",
                            summary: "", content: "This trade-off matters.", pubDate: nil)
        for _ in 0..<10 { vm.selectArticle(first) }
        let id = try XCTUnwrap(world.graph.findLemmaId(byTextA: "trade-off"))
        XCTAssertEqual(try world.graph.wordEventCountsByKind(lemmaId: id)["seen"], 1)
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: id))
        let token = try XCTUnwrap(vm.words.first { $0.lemma == "trade-off" })
        XCTAssertEqual(vm.markState(for: token), .seen)

        let second = RSSItem(id: "two", title: "Another trade-off", link: "",
                             summary: "", content: "There is a trade-off.", pubDate: nil)
        vm.selectArticle(second)
        XCTAssertEqual(try world.graph.wordEventCountsByKind(lemmaId: id)["seen"], 2)
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: id))

        vm.setExtreme(token, known: true)
        XCTAssertEqual(try world.graph.wordEventCountsByKind(lemmaId: id)["mark_known"], 1)
        XCTAssertNotNil(try world.graph.masteryBelief(lemmaId: id))
    }

    func testStaleArticleCompletionCannotOverwriteOrRecordWrongContext() throws {
        let first = RSSItem(id: "one", title: "One", link: "", summary: "",
                            content: "First content.", pubDate: nil)
        let second = RSSItem(id: "two", title: "Two", link: "", summary: "",
                             content: "Second content.", pubDate: nil)
        vm.selectArticle(first)
        let staleID = vm.articleRequestID
        vm.selectArticle(second)
        let eventCount = try count("SELECT COUNT(*) FROM comp_word_event")
        vm.finishArticleRequest(staleID, text: "Unrelated zebra.", fallback: "",
                                failureMessage: "stale")
        XCTAssertEqual(vm.selectedItem?.id, "two")
        XCTAssertEqual(vm.articleText, "Second content.")
        XCTAssertEqual(try count("SELECT COUNT(*) FROM comp_word_event"), eventCount)
        XCTAssertNil(try world.graph.findLemmaId(byTextA: "zebra"))
    }

    func testCanonicalFeedIdentityKeepsReAddedSubscriptionStable() throws {
        XCTAssertTrue(store.addCustom(title: "Feed A", urlString: "https://Example.test:443/news#fragment"))
        XCTAssertFalse(store.addCustom(title: "Duplicate", urlString: "https://example.test/news"))
        let first = try XCTUnwrap(store.custom.first)
        vm.reloadSources()
        vm.selectSource(first.id)
        let item = RSSItem(id: "common-id", title: "A story", link: "", summary: "",
                           content: "A trade-off.", pubDate: nil)
        vm.selectArticle(item, fromSourceID: first.id)
        let lemma = try XCTUnwrap(world.graph.findLemmaId(byTextA: "trade-off"))
        XCTAssertEqual(try world.graph.wordEventCountsByKind(lemmaId: lemma)["seen"], 1)

        // Remove/re-add has a different subscription UUID but not a new feed.
        store.remove(first.id)
        XCTAssertTrue(store.addCustom(title: "Feed again", urlString: "https://example.test/news"))
        let second = try XCTUnwrap(store.custom.first)
        XCTAssertNotEqual(first.id, second.id)
        vm.reloadSources()
        vm.selectSource(second.id)
        vm.selectArticle(item, fromSourceID: second.id)
        XCTAssertEqual(try world.graph.wordEventCountsByKind(lemmaId: lemma)["seen"], 1)
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: lemma))
    }

    func testSameGUIDAndBodyAcrossFeedsRejectOldMarkAndRow() throws {
        let first = try XCTUnwrap(vm.sources.first)
        let second = try XCTUnwrap(vm.sources.dropFirst().first)
        let item = RSSItem(id: "common-id", title: "Shared title", link: "", summary: "",
                           content: "A trade-off.", pubDate: nil)
        vm.selectSource(first.id)
        vm.selectArticle(item, fromSourceID: first.id)
        let oldRequest = vm.articleRequestID
        let token = try XCTUnwrap(vm.words.first { $0.lemma == "trade-off" })

        vm.selectSource(second.id)
        vm.selectArticle(item, fromSourceID: first.id) // a late first-feed row
        XCTAssertNil(vm.selectedItem)
        vm.selectArticle(item, fromSourceID: second.id)
        let currentRequest = vm.articleRequestID
        XCTAssertNotEqual(currentRequest, oldRequest)

        XCTAssertThrowsError(try vm.recordReadingMark(token, known: true, requestID: oldRequest))
        let lemma = try XCTUnwrap(world.graph.findLemmaId(byTextA: "trade-off"))
        XCTAssertNil(try world.graph.masteryBelief(lemmaId: lemma))
        let seen = try world.graph.wordEvents(lemmaId: lemma)
        XCTAssertEqual(seen.count, 2)
        XCTAssertEqual(Set(seen.map(\.regionId)).count, 2)

        try vm.recordReadingMark(token, known: true, requestID: currentRequest)
        XCTAssertEqual(try world.graph.wordEventCountsByKind(lemmaId: lemma)["mark_known"], 1)
    }

    func testFeedIdentityPreservesDifferentPathsQueriesAndSchemes() throws {
        let item = RSSItem(id: "1", title: "Title", link: "", summary: "",
                           content: "", pubDate: nil)
        func region(_ url: String) throws -> RegionRef {
            try XCTUnwrap(RSSArticleIdentity.region(feedURL: url, item: item))
        }
        XCTAssertEqual(try region("https://EXAMPLE.test:443/news#x").id,
                       try region("https://example.test/news").id)
        XCTAssertNotEqual(try region("https://example.test/news?lang=en").id,
                          try region("https://example.test/news?lang=fr").id)
        XCTAssertNotEqual(try region("https://example.test/news").id,
                          try region("http://example.test/news").id)
        XCTAssertNotEqual(try region("https://example.test/news").id,
                          try region("https://example.test/other").id)
        XCTAssertFalse(try region("https://example.test/news?token=private").id.contains("private"))
    }

    // MARK: - 概率主口径

    func testMarkStateIsDrivenByBelief() throws {
        try world.registry.insertNode(id: "L1", kind: .lemma, createdAt: Date())
        try world.registry.upsertComponent(TextComponent(
            entityId: "L1", textA: "abandon", textB: nil, language: nil))
        try world.registry.upsertComponent(UserKnownComponent(
            entityId: "L1", mastery: 2.0, seenCount: 0,
            source: "rss", updatedAt: Date()))
        try world.registry.upsertComponent(MasteryBeliefComponent(
            entityId: "L1", belief: 0.1, opportunities: 3,
            lastEventAt: nil, updatedAt: Date(), paramsVersion: "bkt-1"))

        let vm = RSSViewModel(world: world)
        vm.reloadStates()

        XCTAssertEqual(vm.markState(for: InitWord(surface: "abandon", lemma: "abandon")), .unknown)
    }
}

// MARK: - URLSession stub

private final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else { return }
        do {
            let (resp, data) = try handler(request)
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
