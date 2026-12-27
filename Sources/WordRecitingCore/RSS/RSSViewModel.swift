import Foundation
import Observation

/// RSS 板块 ViewModel：源列表 → 文章列表 → 阅读（词块标记）。
/// 核心语义：**文章中的词自动记"出现过"（seen），不判定会/不会**——
/// 文章长、未选择的词不能默认会；用户点击词块才写会/不会（直接落库）。
/// @ai: 词块状态 = 会话标记 > 全局掌握度 > seen（蓝）> 无记录（灰）。
@MainActor
@Observable
public final class RSSViewModel {

    // MARK: - 状态

    public let world: World
    public let store: RSSSourceStore

    /// 当前可用源（内置 + 用户自填）。
    public var sources: [RSSSource] = []
    public private(set) var selectedSourceId: String?
    public var items: [RSSItem] = []
    public var isFetchingSource = false
    public var isFetchingArticle = false
    public var errorMessage: String?

    /// 当前阅读的文章与提取词元。
    public private(set) var selectedItem: RSSItem?
    public var articleText: String = ""
    public var words: [InitWord] = []

    // MARK: - 词汇状态映射（与初始化板块一致）

    private(set) var masteryByLemma: [String: Double] = [:]
    private(set) var seenByLemma: [String: Int] = [:]
    /// BKT 后验概率（lemma → 概率）：判定主口径。
    private(set) var beliefByLemma: [String: Double] = [:]

    // MARK: - 测试注入

    /// 测试注入：非 nil 时用此 URLSession（绕过真实网络）。
    var sessionOverride: URLSession?
    private var sourceRequestID = UUID()
    public private(set) var articleRequestID = UUID()
    private var activeRegion: RegionRef?
    private var activeSourceID: String?
    private var activeItemID: String?

    public init(world: World, store: RSSSourceStore = .shared) {
        self.world = world
        self.store = store
        reloadSources()
        reloadStates()
    }

    private var session: URLSession { sessionOverride ?? .shared }

    // MARK: - 源

    public func reloadSources() {
        sources = store.all
        if !sources.contains(where: { $0.id == selectedSourceId }) {
            clearArticleSelection()
            items = []
            sourceRequestID = UUID()
            isFetchingSource = false
            selectedSourceId = sources.first?.id
        }
    }

    /// 选择源 → 抓取文章列表。
    public func selectSource(_ id: String) {
        guard sources.contains(where: { $0.id == id }) else { return }
        selectedSourceId = id
        items = []
        clearArticleSelection()
        fetchSource()
    }

    private func clearArticleSelection() {
        selectedItem = nil
        articleRequestID = UUID()
        activeRegion = nil
        activeSourceID = nil
        activeItemID = nil
        articleText = ""
        words = []
        isFetchingArticle = false
    }

    public func fetchSource() {
        let requestID = UUID()
        sourceRequestID = requestID
        guard let source = sources.first(where: { $0.id == selectedSourceId }),
              let url = source.url else {
            isFetchingSource = false
            return
        }
        isFetchingSource = true
        errorMessage = nil
        Task {
            do {
                let data = try await session.data(from: url).0
                let parsed = try RSSParser.parse(data: data)
                await MainActor.run {
                    guard sourceRequestID == requestID, selectedSourceId == source.id else { return }
                    items = parsed
                    isFetchingSource = false
                }
            } catch {
                await MainActor.run {
                    guard sourceRequestID == requestID, selectedSourceId == source.id else { return }
                    errorMessage = "抓取失败：\(error.localizedDescription)"
                    isFetchingSource = false
                }
            }
        }
    }

    // MARK: - 文章阅读

    /// 打开文章：feed 全文（content:encoded）→ 仅摘要时抓原文提取正文 → 失败回退摘要 → 提取词元 → 记 seen。
    /// @ai: 只提取正文供阅读，不落库全文；抓取失败静默回退摘要。
    public func selectArticle(_ item: RSSItem, fromSourceID: String? = nil) {
        // A row from a previously displayed feed cannot be accepted under the
        // current feed after a source switch.
        if let fromSourceID, fromSourceID != selectedSourceId { return }
        guard let source = sources.first(where: { $0.id == selectedSourceId }),
              let region = RSSArticleIdentity.region(feedURL: source.urlString, item: item) else {
            return
        }
        let requestID = UUID()
        articleRequestID = requestID
        activeRegion = region
        activeSourceID = source.id
        activeItemID = item.id
        selectedItem = item
        articleText = ""
        words = []
        isFetchingArticle = true
        errorMessage = nil

        let content = item.content.rssCleanedText()
        let summary = item.summary.rssCleanedText()

        // 1. feed 自带全文 → 直接用
        if !content.isEmpty {
            presentArticle(text: content)
            return
        }
        // 2. 只有摘要（BBC/Guardian/NYT 等新闻源现状）→ 抓原文提取正文
        if let link = URL(string: item.link), let scheme = link.scheme?.lowercased(),
           (scheme == "http" || scheme == "https"), link.host != nil {
            fetchFullArticle(link: link, fallback: summary, requestID: requestID)
            return
        }
        // 3. 无 link → 摘要兜底 / 结束
        if !summary.isEmpty {
            presentArticle(text: summary)
        } else {
            isFetchingArticle = false
        }
    }

    /// 抓取原文 HTML → 提取正文；失败或提取为空则回退摘要。
    private func fetchFullArticle(link: URL, fallback: String, requestID: UUID) {
        Task {
            do {
                let data = try await session.data(from: link).0
                let html = String(decoding: data, as: UTF8.self)
                let extracted = ArticleExtractor.extract(from: html)
                await MainActor.run {
                    finishArticleRequest(requestID, text: extracted, fallback: fallback,
                                         failureMessage: "原文抓取未提取到正文")
                }
            } catch {
                await MainActor.run {
                    finishArticleRequest(requestID, text: "", fallback: fallback,
                                         failureMessage: "原文抓取失败：\(error.localizedDescription)")
                }
            }
        }
    }

    /// Single completion path, also testable without timing real network requests.
    func finishArticleRequest(_ requestID: UUID, text: String, fallback: String,
                              failureMessage: String) {
        guard articleRequestID == requestID, currentRegion != nil else { return }
        if !text.isEmpty {
            presentArticle(text: text)
        } else if !fallback.isEmpty {
            presentArticle(text: fallback)
        } else {
            errorMessage = failureMessage
            isFetchingArticle = false
        }
    }

    /// Bind source and article at selection time; no fallback "unknown" region.
    private var currentRegion: RegionRef? {
        guard activeSourceID == selectedSourceId, activeItemID == selectedItem?.id else {
            return nil
        }
        return activeRegion
    }

    public func presentArticle(text: String) {
        articleText = text
        words = VocabularyInitGenerator.extractWords(text)
        // An open is unverified attention: record unique article exposure without
        // promoting mastery. Explicit feedback and posterior share one transaction.
        // A caller with no selected article must not fabricate a region identity.
        if let region = currentRegion {
            do {
                try RegionRecorder(world: world).recordRSSSeen(
                    surfaces: words.map(\.lemma), region: region)
                reloadStates()
            } catch {
                errorMessage = "词汇记录失败：\(error)"
            }
        }
        isFetchingArticle = false
    }

    // MARK: - 词汇标记

    public func reloadStates() {
        masteryByLemma = (try? world.graph.knownLemmaMastery()) ?? [:]
        seenByLemma = (try? world.graph.allLemmaSeenCounts()) ?? [:]
        beliefByLemma = (try? world.graph.allMasteryBeliefs()) ?? [:]
    }

    /// 词块状态：全局掌握度（会/不会）> 出现过（seen 蓝）> 无记录（灰）。
    /// @ai: RSS 板块无会话暂存，直接以全局状态为准（点击即写库）；判定统一走 WordMarkState.from。
    /// 查释义本身不写入；仅在共享弹窗明确选择后写自报证据，绝不是闪卡召回。
    public func recordReadingMark(_ word: InitWord, known: Bool, requestID: UUID) throws {
        guard requestID == articleRequestID, !isFetchingArticle,
              let region = currentRegion else { throw CocoaError(.userCancelled) }
        let id = try world.graph.findLemmaId(byTextA: word.lemma)
        try RegionRecorder(world: world).recordReadingMark(
            surface: word.surface, lemmaId: id, known: known, region: region)
        reloadStates()
    }

    public func markState(for word: InitWord) -> WordMarkState {
        guard let lemmaId = try? world.graph.findLemmaId(byTextA: word.lemma) else {
            return .pending
        }
        return WordMarkState.from(
            belief: beliefByLemma[lemmaId],
            mastery: masteryByLemma[lemmaId],
            seenCount: seenByLemma[lemmaId] ?? 0)
    }

    /// 点击词块切换并立即落库：绿→红；红→绿；蓝/灰→红。
    /// @ai: learning（学习中）由 View 弹确认后走 setExtreme，不在此切换。
    public func toggle(_ word: InitWord) {
        guard let lemmaId = try? world.graph.findLemmaId(byTextA: word.lemma) else { return }
        let known = markState(for: word) == .unknown
        guard !isFetchingArticle, let region = currentRegion else { return }
        do {
            try RegionRecorder(world: world).recordRSSMark(
                lemmaId: lemmaId, known: known, region: region)
            reloadStates()
        } catch {
            errorMessage = "标记失败：\(error)"
        }
    }

    /// 左键统一动作：标记为不会（可预测；改会走右键菜单）。
    public func markUnknown(_ word: InitWord) {
        setExtreme(word, known: false)
    }

    /// 把词直接设置为极端掌握度（会=2 / 不会=1）。
    /// @ai: 用户确认后把"学习中"词落到两端极值；极端词修改无需确认直接走 toggle。
    public func setExtreme(_ word: InitWord, known: Bool) {
        guard let lemmaId = try? world.graph.findLemmaId(byTextA: word.lemma) else { return }
        guard !isFetchingArticle, let region = currentRegion else { return }
        do {
            try RegionRecorder(world: world).recordRSSMark(
                lemmaId: lemmaId, known: known, region: region)
            reloadStates()
        } catch {
            errorMessage = "标记失败：\(error)"
        }
    }
}
