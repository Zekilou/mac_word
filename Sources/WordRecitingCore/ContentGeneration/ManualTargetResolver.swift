import Foundation
import GRDB

/// 将创作页的手动词面解析成真实 Lemma。只登记词元，不创建卡片、掌握度或词汇事件。
/// 词库为空仍可使用主题 + 指定词造文；生成失败时保留的也只是词元元数据。
public enum ManualTargetResolver {
    /// 保序去重。统一使用字面词面身份与 LemmaSystem，不另建平行词库。
    public static func resolve(_ surfaces: [String], in world: World) throws -> [EntityID] {
        let inputs = surfaces.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        // 先验证全部输入，避免中间遇到无效词面已写入前半部分。
        let normalized = try inputs.map { input -> String in
            let key = WordNormalizer.surfaceKey(input)
            guard key.contains(where: { $0.isLetter }) else {
                throw ManualTargetError.invalidSurface(input)
            }
            return key
        }
        guard !inputs.isEmpty else { return [] }
        // 所有新词元通过同一个 System、同一个事务写入。
        try world.run(EnsureManualTargetsSystem(), context: inputs)

        var seen = Set<EntityID>()
        var ids: [EntityID] = []
        for key in normalized {
            guard let id = try world.graph.findLemmaId(byTextA: key) else {
                throw ManualTargetError.unresolvedSurface(key)
            }
            if seen.insert(id).inserted { ids.append(id) }
        }
        return ids
    }
}

private struct EnsureManualTargetsSystem: System {
    static let requiresAll: [ComponentID] = []
    typealias Context = [String]

    func execute(world: World, db: Database, entities: [EntityID], context: Context) throws {
        for input in context {
            guard try LemmaSystem.findOrCreateLemma(
                world: world, db: db,
                input: LemmaInput(textA: input, source: "manual")
            ) != nil else {
                throw ManualTargetError.invalidSurface(input)
            }
        }
    }
}

private enum ManualTargetError: LocalizedError {
    case invalidSurface(String)
    case unresolvedSurface(String)

    var errorDescription: String? {
        switch self {
        case .invalidSurface(let surface): return "无效目标词：\(surface)"
        case .unresolvedSurface(let surface): return "无法解析目标词：\(surface)"
        }
    }
}
