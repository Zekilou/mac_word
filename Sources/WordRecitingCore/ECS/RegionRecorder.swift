import Foundation
import GRDB

/// Event + derived posterior are one transaction. Existing best-effort entry
/// points remain source-compatible; user-initiated RSS updates use throwing
/// operations so the explicit state, evidence and posterior succeed or fail together.
public struct RegionRecorder: Sendable {
    public let world: World

    public init(world: World) {
        self.world = world
    }

    /// 登记显示上下文（不影响掌握度）。
    public func ensure(_ region: RegionRef) {
        try? world.run(RegionSystem(), context: .ensure(region))
    }

    public func record(lemmaIds: [EntityID], region: RegionRef, kind: WordEventKind,
                trust: Double? = nil, detail: String? = nil) {
        guard !lemmaIds.isEmpty else { return }
        try? world.run(RegionEvidenceSystem(), context: .record(
            lemmaIds: lemmaIds, region: region, kind: kind, trust: trust, detail: detail))
    }

    public func record(surfaces: [String], region: RegionRef, kind: WordEventKind,
                trust: Double? = nil, detail: String? = nil) {
        guard !surfaces.isEmpty else { return }
        try? world.run(RegionEvidenceSystem(), context: .recordSurfaces(
            surfaces: surfaces, region: region, kind: kind, trust: trust, detail: detail))
    }

    /// One passive observation per (article, lemma). Reopening the same article
    /// is not another verified exposure, and never produces learning evidence.
    public func recordRSSSeen(surfaces: [String], region: RegionRef) throws {
        guard !surfaces.isEmpty else { return }
        try world.run(RegionEvidenceSystem(), context: .rssSeen(surfaces: surfaces, region: region))
    }

    /// 用户在正文查词弹窗中明确选择认识/不认识：不是闪卡评分，
    /// 不创建卡片、不写伪造的 quizCorrect/quizWrong。词元、显式标记、事件与后验同一事务。
    public func recordReadingMark(surface: String, lemmaId: EntityID? = nil,
                                  known: Bool, region: RegionRef) throws {
        try world.run(RegionEvidenceSystem(), context: .readingMark(
            surface: surface, lemmaId: lemmaId, known: known, region: region))
    }

    /// RSS explicit mastery, high-trust event and posterior commit atomically.
    public func recordRSSMark(lemmaId: EntityID, known: Bool, region: RegionRef) throws {
        try world.run(RegionEvidenceSystem(), context: .rssMark(
            lemmaId: lemmaId, known: known, region: region))
    }
}

private struct RegionEvidenceSystem: System {
    static let requiresAll: [ComponentID] = []

    enum Context: Sendable {
        case record(lemmaIds: [EntityID], region: RegionRef, kind: WordEventKind,
                    trust: Double?, detail: String?)
        case recordSurfaces(surfaces: [String], region: RegionRef, kind: WordEventKind,
                            trust: Double?, detail: String?)
        case rssSeen(surfaces: [String], region: RegionRef)
        case rssMark(lemmaId: EntityID, known: Bool, region: RegionRef)
        case readingMark(surface: String, lemmaId: EntityID?, known: Bool, region: RegionRef)
    }

    func execute(world: World, db: Database, entities: [EntityID], context: Context) throws {
        switch context {
        case .record(let ids, let region, let kind, let trust, let detail):
            try record(world: world, db: db, ids: ids, region: region,
                       kind: kind, trust: trust, detail: detail)
        case .recordSurfaces(let surfaces, let region, let kind, let trust, let detail):
            let ids = try surfaces.compactMap { try world.graph.findLemmaId(db, byTextA: $0) }
            try record(world: world, db: db, ids: ids, region: region,
                       kind: kind, trust: trust, detail: detail)
        case .rssSeen(let surfaces, let region):
            let knownSystem = UserKnownSystem()
            var seen = try world.graph.seenLemmaIds(db, regionId: region.id)
            var newlySeen: [EntityID] = []
            for surface in surfaces {
                guard let id = try LemmaSystem.findOrCreateLemma(
                    world: world, db: db,
                    input: LemmaInput(textA: surface, source: "rss")) else { continue }
                guard seen.insert(id).inserted else { continue }
                try knownSystem.recordSeen(world: world, db: db, lemmaId: id, source: "rss")
                newlySeen.append(id)
            }
            try record(world: world, db: db, ids: newlySeen, region: region,
                       kind: .seen, trust: 0, detail: nil)
        case .rssMark(let id, let known, let region):
            try mark(world: world, db: db, id: id, known: known, region: region, source: "rss")
        case .readingMark(let surface, let lemmaId, let known, let region):
            guard region.kind == .rss || region.kind == .generate else {
                throw ReadingMarkError.invalidContext
            }
            let source = region.kind == .rss ? "rss" : "reading"
            let id: EntityID
            if let lemmaId {
                guard try world.registry.fetchNode(db, id: lemmaId)?.kind == .lemma else {
                    throw ReadingMarkError.invalidLemma
                }
                id = lemmaId
            } else {
                guard WordNormalizer.surfaceKey(surface).contains(where: { $0.isLetter }),
                      let resolved = try LemmaSystem.findOrCreateLemma(
                    world: world, db: db,
                    input: LemmaInput(textA: surface.lowercased(), source: source)
                ) else { throw ReadingMarkError.invalidLemma }
                id = resolved
            }
            try mark(world: world, db: db, id: id, known: known, region: region, source: source)
        }
    }

    private func mark(world: World, db: Database, id: EntityID, known: Bool,
                      region: RegionRef, source: String) throws {
        let op: UserKnownOp = known
            ? .markKnown(lemmaId: id, source: source)
            : .markUnknown(lemmaId: id, source: source)
        try UserKnownSystem().execute(world: world, db: db, entities: [], context: op)
        try record(world: world, db: db, ids: [id], region: region,
                   kind: known ? .markKnown : .markUnknown, trust: 1, detail: nil)
    }

    private func record(world: World, db: Database, ids: [EntityID], region: RegionRef,
                        kind: WordEventKind, trust: Double?, detail: String?) throws {
        guard !ids.isEmpty else { return }
        try RegionSystem().execute(world: world, db: db, entities: [], context: .record(
            lemmaIds: ids, region: region, kind: kind, trust: trust, detail: detail))
        try MasterySystem().execute(world: world, db: db, entities: [], context: .recompute(
            lemmaIds: ids))
    }
}

private enum ReadingMarkError: LocalizedError {
    case invalidContext
    case invalidLemma
    var errorDescription: String? {
        switch self {
        case .invalidContext: return "当前内容不是可标记的阅读文章"
        case .invalidLemma: return "无法解析该阅读词"
        }
    }
}
