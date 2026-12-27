import SwiftUI
import WordRecitingCore

/// 造文正文适配层；ReadTok 保留旧分词测试契约，实际读文使用共享 ContextReadingText。
extension GenerateView {

    /// 渲染 token：词块 / 标点（空白跳过，间距由 FlowWordsLayout 提供）。
    enum ReadTok {
        case word(ArticleWordToken)
        case punct(String)
    }

    /// 带序号 id 的渲染 token（ForEach 稳定标识）。
    struct ReadTokItem: Identifiable {
        let id: Int
        let tok: ReadTok
    }

    /// 词块 + 标点交替排列（词用 makeArticleWords 的区间匹配，标点单独渲染）。
    static func readTokens(of body: String, words: [ArticleWordToken]) -> [ReadTokItem] {
        let chars = Array(body)
        var result: [ReadTokItem] = []
        var wordIdx = 0
        var i = 0
        while i < chars.count {
            if wordIdx < words.count, words[wordIdx].start == i {
                let w = words[wordIdx]
                result.append(ReadTokItem(id: result.count, tok: .word(w)))
                i = w.end
                wordIdx += 1
            } else {
                let ch = chars[i]
                // 空白不渲染（词块间距由 FlowWordsLayout.spacing 提供）
                if !ch.isWhitespace {
                    result.append(ReadTokItem(id: result.count, tok: .punct(String(ch))))
                }
                i += 1
            }
        }
        return result
    }

    /// 与 RSS 共用正文渲染、查词和显式标记动作。
    /// 保留原始空白、换行、标点、表面词形。流式输出只显示，不允许提前标记。
    func articleFlow(body: String, spans: [SpanInfo]) -> some View {
        let selectionID = vm.readingSelectionID
        let articleID = vm.readingArticleID
        return ContextReadingText(
            bodyText: body, spans: spans, world: vm.world,
            showStateColors: showStateColors && !vm.isGenerating,
            interactive: !vm.isGenerating && articleID != nil,
            wordState: { vm.readingState(for: $0) },
            onMark: { token, known in
                try vm.recordArticleReadingMark(token, body: body, articleID: articleID,
                                                selectionID: selectionID, known: known)
            })
            .padding(Space.m)
            .id(selectionID)
            .task(id: vm.isGenerating ? "streaming:\(selectionID)" : "done:\(selectionID):" + body) {
                guard !vm.isGenerating, vm.readingSelectionID == selectionID,
                      vm.readingArticleID == articleID else { return }
                vm.ensureArticleWords(body: body, spans: spans)
            }
    }
}
