import SwiftUI
import WordRecitingCore

/// 同一正文渲染与阅读动作供造文和 RSS 使用。链接只在本 View 内路由，
/// 正文不解析为 Markdown，空白、标点、原始词形全部保留。
@MainActor
struct ContextReadingText: View {
    let bodyText: String
    let spans: [SpanInfo]
    let world: World
    let showStateColors: Bool
    let interactive: Bool
    let wordState: (ArticleWordToken) -> WordMarkState
    let onMark: (ArticleWordToken, Bool) throws -> Void

    @State private var selection: ReadingSelection?

    var body: some View {
        let words = GenerateViewModel.makeArticleWords(body: bodyText, spans: spans)
        Text(Self.attributed(bodyText, words: words, showStateColors: showStateColors,
                             interactive: interactive, wordState: wordState))
            .font(Type.reading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                guard interactive, url.scheme == Self.linkScheme, url.host == "word",
                      let id = Int(url.path.dropFirst()),
                      let token = words.first(where: { $0.id == id }) else {
                    return .discarded
                }
                selection = ReadingSelection(token: token,
                    context: Self.sentence(in: bodyText, around: token))
                return .handled
            })
            .popover(item: $selection, arrowEdge: .bottom) { selected in
                ReadingWordPopover(world: world, token: selected.token,
                    sentence: selected.context, onMark: { known in
                        try onMark(selected.token, known)
                    })
            }
            .onChange(of: bodyText) { _, _ in selection = nil }
            .onChange(of: interactive) { _, value in if !value { selection = nil } }
    }

    private static let linkScheme = "wic-reading"

    /// 纯正文拼接：不用词块重排，不会吞段落或把 running 改显示成 run。
    static func attributed(_ body: String, words: [ArticleWordToken],
                           showStateColors: Bool, interactive: Bool,
                           wordState: (ArticleWordToken) -> WordMarkState) -> AttributedString {
        let chars = Array(body)
        var result = AttributedString()
        var cursor = 0
        for token in words {
            guard token.start >= cursor, token.end > token.start, token.end <= chars.count else { continue }
            if token.start > cursor {
                result += AttributedString(String(chars[cursor..<token.start]))
            }
            var piece = AttributedString(String(chars[token.start..<token.end]))
            if interactive {
                piece.link = URL(string: "\(linkScheme)://word/\(token.id)")
                // 可点击并不等于常显蓝色超链接；目标词独立强调，普通词保留正文样式。
                piece.underlineStyle = Text.LineStyle(pattern: .solid, color: .clear)
            }
            piece.foregroundColor = .primary
            if token.isTarget {
                piece.foregroundColor = .orange
                piece.backgroundColor = Color.orange.opacity(0.16)
            }
            if showStateColors {
                let state = wordState(token)
                if state != .pending {
                    piece.backgroundColor = state.color.opacity(0.18)
                    if !token.isTarget { piece.foregroundColor = state.color }
                }
            }
            result += piece
            cursor = token.end
        }
        if cursor < chars.count { result += AttributedString(String(chars[cursor..<chars.count])) }
        return result
    }

    /// 按被点击词的字符区间截取原句，不做翻译、重写或虚构语义。
    static func sentence(in body: String, around token: ArticleWordToken) -> String {
        let chars = Array(body)
        guard token.start >= 0, token.start < chars.count, token.end <= chars.count,
              token.end > token.start else { return "" }
        let boundaries: Set<Character> = [".", "!", "?", "\n", "\r", "。", "！", "？"]
        var start = token.start
        var end = token.end
        while start > 0 && !boundaries.contains(chars[start - 1]) { start -= 1 }
        while end < chars.count && !boundaries.contains(chars[end]) { end += 1 }
        if end < chars.count && !chars[end].isNewline { end += 1 }
        return String(chars[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

private struct ReadingSelection: Identifiable {
    let token: ArticleWordToken
    let context: String
    var id: Int { token.id }
}

/// 查词只读；认识/不认识和 Pin 是独立的明确按钮。
/// 展示本机词典或既有词库释义，不用模型擅自补写。
@MainActor
private struct ReadingWordPopover: View {
    let world: World
    let token: ArticleWordToken
    let sentence: String
    let onMark: (Bool) throws -> Void

    @State private var headword: String?
    @State private var definition: String?
    @State private var dictionaryEntry: DictionaryEntry?
    @State private var resolvedLemmaId: EntityID?
    @State private var loading = true
    @State private var pinned: Bool?
    @State private var message: String?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(alignment: .firstTextBaseline, spacing: Space.s) {
                Text(token.surface).font(Type.titleLarge)
                if let headword, headword != token.surface {
                    Text(headword).font(Type.caption).foregroundStyle(Ink.secondary)
                }
            }
            if let dictionaryEntry {
                HStack(spacing: Space.s) {
                    if let phonetic = dictionaryEntry.phonetic { Text(phonetic).font(Type.caption) }
                    if let partOfSpeech = dictionaryEntry.partOfSpeech { Text(partOfSpeech).font(Type.caption) }
                }
                .foregroundStyle(Ink.secondary)
            }
            if loading && definition == nil {
                ProgressView().controlSize(.small)
            } else {
                ScrollView {
                    Text(definition ?? dictionaryEntry?.definition ?? "本机词典和词库暂未提供释义")
                        .font(Type.body)
                        .foregroundStyle(Ink.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: Size.paneReadText / 2)
            }
            if !sentence.isEmpty {
                Rule()
                Text("当前语境").font(Type.caption).foregroundStyle(Ink.secondary)
                Text(sentence).font(Type.reading).textSelection(.enabled)
            }
            Rule()
            Text("按当前理解自报，不是无提示背诵评分。")
                .font(Type.micro).foregroundStyle(Ink.secondary)
            HStack(spacing: Space.s) {
                DButton("认识", rank: .secondary, icon: "checkmark.circle", disabled: loading) { mark(true) }
                DButton("不认识", rank: .secondary, icon: "xmark.circle", disabled: loading) { mark(false) }
                DButton(pinned == true ? "已 Pin" : "Pin", rank: .secondary,
                        icon: pinned == true ? "pin.fill" : "pin",
                        disabled: pinned == nil) { togglePin() }
            }
            if let message {
                Text(message).font(Type.caption).foregroundStyle(Ink.secondary)
            }
            if let errorMessage {
                Text(errorMessage).font(Type.caption).foregroundStyle(.red)
            }
        }
        .padding(Space.l)
        .frame(width: Size.paneReadText, alignment: .leading)
        .task { await load() }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        do {
            let id = try token.lemmaId ?? world.graph.findLemmaId(byTextA: token.lemma)
            resolvedLemmaId = id
            if let id, let detail = try world.graph.lemmaDetail(id) {
                headword = detail.text
                if let text = detail.definition, !text.isEmpty { definition = text }
            }
            if let id { pinned = try world.graph.isLemmaPinned(id) }
            else { pinned = try world.graph.isWordPinned(token.surface) }
        } catch {
            errorMessage = error.localizedDescription
        }
        if definition == nil {
            var result = await SystemDictionaryService.shared.lookup(headword ?? token.surface)
            if result == nil, token.surface != token.lemma {
                result = await SystemDictionaryService.shared.lookup(token.lemma)
            }
            guard !Task.isCancelled else { return }
            dictionaryEntry = result
        }
    }

    private func mark(_ known: Bool) {
        do {
            try onMark(known)
            message = known ? "已记录：认识" : "已记录：不认识"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func togglePin() {
        guard let current = pinned else { return }
        do {
            if let id = resolvedLemmaId {
                try world.setLemmaPinned(id, pinned: !current)
                pinned = try world.graph.isLemmaPinned(id)
            } else {
                try world.setWordPinned(token.surface, pinned: !current,
                                        definition: definition ?? dictionaryEntry?.definition)
                pinned = try world.graph.isWordPinned(token.surface)
            }
            message = pinned == true ? "已加入 Pin，未改变学习记录" : "已移除 Pin"
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
