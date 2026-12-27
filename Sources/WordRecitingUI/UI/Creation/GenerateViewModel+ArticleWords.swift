import Foundation
import SwiftUI
import WordRecitingCore

/// 阅读正文的词 token：原始 surface + 归一 lemma + 是否目标词。目标词只负责强调，阅读动作一致。
struct ArticleWordToken: Identifiable, Sendable {
    let id: Int
    let surface: String
    /// WordNormalizer 归一化的 lemma（状态反查/落库用）。
    let lemma: String
    /// 字符区间（span 匹配）。
    let start: Int
    let end: Int
    /// 是否为本次生成的目标词（橙色高亮 + 复习评分）。
    let isTarget: Bool
    /// 目标词对应的 lemmaId（span 提供；非目标词为 nil，运行时反查）。
    let lemmaId: EntityID?
}

// MARK: - 文章全词状态（阅读区词块）

extension GenerateViewModel {

    /// 分词 + 匹配目标词 span，构建文章词列表（词块布局数据源）。
    /// @ai: 字面词面身份；已确认目标 span 必须对齐边界，短语作独立阅读单元。
    nonisolated static func makeArticleWords(body: String, spans: [SpanInfo]) -> [ArticleWordToken] {
        let chars = Array(body)
        func isWordCharacter(_ char: Character) -> Bool {
            char.isLetter || char == "-" || char == "'" || char == "’"
        }
        // Exact boundaries and one non-ambiguous target identity: overlapping parts of a
        // longer word are not evidence, and a phrase is one lexical interaction.
        let validTargets = spans.filter { span in
            span.isTarget && span.lemmaId != nil && span.hasLiteralWordBoundaries(in: chars)
        }
        let byStart = Dictionary(grouping: validTargets, by: \.start)
        var result: [ArticleWordToken] = []
        var i = 0
        while i < chars.count {
            if chars[i].isLetter {
                var j = i + 1
                while j < chars.count, isWordCharacter(chars[j]) { j += 1 }
                let choices = byStart[i] ?? []
                var lemmaId: EntityID?
                if let first = choices.first,
                   choices.allSatisfy({ $0.lemmaId == first.lemmaId && $0.end == first.end }),
                   first.end >= j {
                    j = first.end
                    lemmaId = first.lemmaId
                }
                let surface = String(chars[i..<j])
                result.append(ArticleWordToken(
                    id: result.count, surface: surface,
                    lemma: WordNormalizer.surfaceKey(surface),
                    start: i, end: j, isTarget: lemmaId != nil, lemmaId: lemmaId))
                i = j
            } else {
                i += 1
            }
        }
        return result
    }

    /// 加载当前阅读文章的词列表（body/spans 变化时调用）。
    /// @ai: **必须在 View body 求值路径外/带守卫调用**——本方法会写 @Observable 属性并查 SQL，
    ///       body 重绘时若每次都执行会触发观察→重求值重入循环 + 每帧全表 SQL（卡死/彩虹圈根因）。
    ///       守卫键 = 选择 UUID + isGenerating + body：流式（只分词不上色）与完成态（加载掌握度上色）的 body 即使
    ///       相同也必须区分——否则流式最后一个 token 的 body 把 loadedBodyKey 占住，生成完成后 guard
    ///       直接短路，掌握度永不加载 → 全词灰（2026-08-12 修复）。
    func ensureArticleWords(body: String, spans: [SpanInfo]) {
        let key = readingSelectionID.uuidString + (isGenerating ? ":g:" : ":i:") + body
        guard key != loadedBodyKey else { return }
        loadedBodyKey = key
        sessionWordStates.removeAll()
        articleWords = Self.makeArticleWords(body: body, spans: spans)
        guard !isGenerating else { return }
        loadWordMastery()
        prefetchLemmaIds()
        // 文章打开 → 登记显示上下文（流式期间不登记，避免每个 token 建一个 region）
        if let id = readingArticleID {
            RegionRecorder(world: world).ensure(.generate(articleId: id, title: nil))
        }
    }

    /// 刷新全局掌握度与出现记录映射（与初始化段落同口径）。
    func loadWordMastery() {
        masteryByLemma = (try? world.graph.knownLemmaMastery()) ?? [:]
        seenByLemma = (try? world.graph.allLemmaSeenCounts()) ?? [:]
        beliefByLemma = (try? world.graph.allMasteryBeliefs()) ?? [:]
    }

    /// 预解析全部非目标词的 lemmaId 到缓存（一次批量反查；span 自带 id 的词直接复用）。
    /// @ai: 之后 articleMarkState 纯内存查找，渲染路径零 SQL。
    func prefetchLemmaIds() {
        var cache: [String: EntityID] = [:]
        for w in articleWords where !w.isTarget {
            guard cache[w.lemma] == nil else { continue }
            if let lid = w.lemmaId {
                cache[w.lemma] = lid
            } else if let lid = try? world.graph.findLemmaId(byTextA: w.lemma) {
                cache[w.lemma] = lid
            }
        }
        lemmaIdByWord = cache
    }

    /// 正常阅读状态着色使用预加载快照，渲染期间不查询 SQL、不写观察状态。
    /// 不把目标词强制归到 pending；目标强调与全局掌握度是不同维度。
    func readingState(for token: ArticleWordToken) -> WordMarkState {
        guard !isGenerating,
              let id = token.lemmaId ?? lemmaIdByWord[token.lemma] else { return .pending }
        return WordMarkState.from(
            belief: beliefByLemma[id], mastery: masteryByLemma[id],
            seenCount: seenByLemma[id] ?? 0)
    }

    /// 用户明确在释义弹窗选择认识/不认识：自报证据，不伪装成无提示回忆。
    func recordArticleReadingMark(_ token: ArticleWordToken, body: String,
                                  articleID: EntityID?, selectionID: UUID, known: Bool) throws {
        guard !isGenerating, let articleID, articleID == readingArticleID,
              selectionID == readingSelectionID,
              (resultArticle?.body ?? selectedArticle?.body) == body else {
            throw CocoaError(.userCancelled)
        }
        try RegionRecorder(world: world).recordReadingMark(
            surface: token.surface, lemmaId: token.lemmaId, known: known,
            region: RegionRef.generate(articleId: articleID, title: nil))
        loadWordMastery()
        prefetchLemmaIds()
    }

    /// 旧状态交互兼容：会话覆盖 > 全局掌握度/出现过 > 无记录。
    /// @ai: 判定统一走 WordMarkState.from（与初始化段落/RSS 同一口径）；
    ///      流式生成中跳过反查（每 token 一次 SQL 会卡），完成后再上色；
    ///      缓存未命中时惰性反查一次并缓存（预解析路径之外的安全兜底）。
    func articleMarkState(for token: ArticleWordToken) -> WordMarkState {
        if token.isTarget || isGenerating { return .pending }
        if let known = sessionWordStates[token.lemma] {
            return known ? .known : .unknown
        }
        let lemmaId = lemmaIdByWord[token.lemma] ?? lazyResolveLemmaId(token)
        guard let lemmaId else { return .pending }
        return WordMarkState.from(
            belief: beliefByLemma[lemmaId],
            mastery: masteryByLemma[lemmaId],
            seenCount: seenByLemma[lemmaId] ?? 0)
    }

    /// 惰性反查 lemmaId 并写回缓存（每个词至多一次 SQL）。
    private func lazyResolveLemmaId(_ token: ArticleWordToken) -> EntityID? {
        if let lid = token.lemmaId {
            lemmaIdByWord[token.lemma] = lid
            return lid
        }
        guard let lid = try? world.graph.findLemmaId(byTextA: token.lemma) else { return nil }
        lemmaIdByWord[token.lemma] = lid
        return lid
    }

    /// 点击非目标词三态循环（复用初始化段落/RSS 逻辑）：
    ///  灰/绿/蓝/学习中 → 红；手动红 → 回灰/跟全局；记录红 → 绿。
    /// @ai: 立即落库（batch 会 findOrCreateLemma 并写极端）；learning 由 View 弹确认走 setArticleWordExtreme。
    func toggleArticleWord(_ token: ArticleWordToken) {
        switch articleMarkState(for: token) {
        case .pending, .known, .seen, .learning:
            sessionWordStates[token.lemma] = false
        case .unknown:
            if sessionWordStates[token.lemma] == false {
                sessionWordStates.removeValue(forKey: token.lemma)
            } else {
                sessionWordStates[token.lemma] = true
            }
        }
        persistArticleWordState(token)
    }

    /// 把词直接写为会话极端状态（会/不会）并落库（learning 确认后调用）。
    func setArticleWordExtreme(_ token: ArticleWordToken, known: Bool) {
        sessionWordStates[token.lemma] = known
        persistArticleWordState(token)
    }

    /// 选词器行状态（概率优先）。
    func pickerState(for card: CardListItem) -> WordMarkState {
        WordMarkState.from(belief: card.belief, mastery: card.mastery, seenCount: card.seenCount)
    }

    /// 左键统一动作：标记为不会（立即落库）。
    func markUnknownArticleWord(_ token: ArticleWordToken) {
        sessionWordStates[token.lemma] = false
        persistArticleWordState(token)
    }

    /// Persisted articles use their actual graph identity. Only the legacy
    /// session-state API (not the reading popup) may have an unsaved context;
    /// give that instance its own UUID rather than a shared "session" or body.
    private var currentArticleRegion: RegionRef {
        let id = readingArticleID ?? "reading-session-\(readingSelectionID.uuidString)"
        return RegionRef.generate(articleId: id, title: nil)
    }

    /// 把会话状态落库为全局掌握度极值（source="reading"，不建卡）。
    private func persistArticleWordState(_ token: ArticleWordToken) {
        guard let known = sessionWordStates[token.lemma] else { return }
        do {
            try RegionRecorder(world: world).recordReadingMark(
                surface: token.surface, lemmaId: token.lemmaId, known: known,
                region: currentArticleRegion)
            loadWordMastery()
            prefetchLemmaIds()
        } catch {
            errorMessage = "\(error)"
        }
    }
}
