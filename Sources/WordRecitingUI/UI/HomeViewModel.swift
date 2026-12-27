import Foundation
import Observation
import WordRecitingCore

/// 只读取今天需要的已有数据，详细统计由进展页负责。
@MainActor
@Observable
final class HomeViewModel {
    let world: World

    var distribution: GraphQueries.MasteryDistribution?
    var stats: StudyStats?
    var errorMessage: String?
    var deckCount = 0
    var overview: GraphQueries.MasteryOverview?

    init(world: World) { self.world = world }

    var isFirstRun: Bool {
        guard errorMessage == nil, deckCount == 0, let overview else { return false }
        return overview.known + overview.unknown + overview.seen == 0
    }

    var reviewDetail: String {
        guard let stats else { return "打开复习页面。" }
        if stats.dueCount > 0 { return "有 \(stats.dueCount) 张卡片到期。" }
        return "当前没有到期卡片。"
    }

    func reload() {
        do {
            let newDistribution = try world.graph.masteryDistribution(
                knownThreshold: WordMarkState.knownThreshold,
                unknownThreshold: WordMarkState.unknownThreshold)
            let newStats = try world.graph.studyStats()
            let newDeckCount = try world.graph.allDecks().count
            let newOverview = try world.graph.masteryOverview()
            distribution = newDistribution
            stats = newStats
            deckCount = newDeckCount
            overview = newOverview
            errorMessage = nil
        } catch {
            // 不把上一次成功读取的计数伪装成当前状态。
            distribution = nil
            stats = nil
            deckCount = 0
            overview = nil
            errorMessage = error.localizedDescription
        }
    }
}
