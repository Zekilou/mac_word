import GRDB
import Foundation

/// ContentGenSystem：在单个写事务内把 GeneratedArticle 落库。
/// 步骤：
///  1. INSERT ArticleNode
///  2. UPSERT comp_text（body）
///  3. UPSERT comp_generation_meta（mode/topic/source/generator/tier）
///  4. 每个 SpanInfo 有 lemmaId → INSERT highlighted_in edge + comp_edge_span
///  5. 替换型 span 有 weight → INSERT comp_edge_weighted
/// @ai: requiresAll = []（创建新实体，不依赖已有签名过滤）。
public struct ContentGenSystem: System {
    public init() {}

    public static let requiresAll: [ComponentID] = []
    public typealias Context = ContentGenContext

    public func execute(world: World, db: Database, entities: [EntityID], context: ContentGenContext) throws {
        let now = Date()
        let articleId = context.articleID
        let article = context.article
        try Task.checkCancellation()
        guard !article.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ArticleGenError.noArticle
        }
        let manifest = try GenerationManifest.build(db: db, context: context)

        // 1. INSERT ArticleNode
        try world.registry.insertNode(db, id: articleId, kind: .article, createdAt: now)

        // 2. UPSERT comp_text
        try world.registry.upsertComponent(db, TextComponent(
            entityId: articleId, textA: article.body, textB: nil, language: nil))

        // 3. UPSERT comp_generation_meta
        try world.registry.upsertComponent(db, GenerationMetaComponent(
            entityId: articleId,
            mode: context.mode.rawValue,
            topic: context.topic,
            sourceText: context.sourceText,
            generatorId: article.generatorId,
            qualityTier: article.tier.rawValue,
            promptHash: nil))

        // Manifest is part of the same write as body/meta/spans; a failure rolls all of it back.
        let manifestJSON = String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self)
        try db.execute(sql: """
            INSERT INTO comp_generation_manifest (entity_id, manifest_json) VALUES (?, ?)
            """, arguments: [articleId, manifestJSON])

        // 4. Persist only mapped character ranges that match the final body. Report invalid
        // target spans in the manifest rather than create misleading history highlights.
        let chars = Array(article.body)
        let requested = Set(context.targetLemmas)
        var persistedRanges: [EntityID: Set<Range<Int>>] = [:]
        for (i, span) in article.spans.enumerated() {
            guard let lemmaId = span.lemmaId,
                  !span.isTarget || (requested.contains(lemmaId) && span.hasLiteralWordBoundaries(in: chars)),
                  span.start >= 0, span.end > span.start, span.end <= chars.count,
                  String(chars[span.start..<span.end]) == span.surfaceForm else { continue }
            guard persistedRanges[lemmaId, default: []].insert(span.start..<span.end).inserted else { continue }
            let edgeId = "hl-\(articleId)-\(i)"
            try world.registry.insertEdge(
                db, id: edgeId, srcId: lemmaId, dstId: articleId,
                rel: .highlightedIn, createdAt: now)
            try world.registry.upsertComponent(db, EdgeSpanComponent(
                entityId: edgeId, surfaceForm: span.surfaceForm,
                start: span.start, end: span.end, isTarget: span.isTarget))
            // 5. 替换型 span 有 weight → comp_edge_weighted
            if let weight = span.weight {
                try world.registry.upsertComponent(db, EdgeWeightedComponent(
                    entityId: edgeId, weightDouble: weight, sourceType: span.sourceType))
            }
        }
    }
}

/// ContentGenSystem 的上下文：生成的文章 + 目标词列表 + 源文（可选）+ 主题（可选）+ 模式。
public struct ContentGenContext: Sendable {
    /// Preallocate before save so the UI knows the actual committed identity,
    /// never guessing by article body or newest history row.
    public let articleID: EntityID
    public let article: GeneratedArticle
    public let targetLemmas: [EntityID]
    public let sourceText: String?
    public let topic: String?
    public let requestedModel: GenerationModelConfiguration?
    /// 落库时写入 comp_generation_meta 的模式（generate / rewrite）。
    public var mode: GenerationMode = .rewrite

    public init(article: GeneratedArticle, targetLemmas: [EntityID],
                sourceText: String?, topic: String?, mode: GenerationMode = .rewrite,
                requestedModel: GenerationModelConfiguration? = nil,
                articleID: EntityID = "article-\(UUID().uuidString)") {
        self.articleID = articleID
        self.article = article
        self.targetLemmas = targetLemmas
        self.sourceText = sourceText
        self.topic = topic
        self.mode = mode
        self.requestedModel = requestedModel
    }
}
