import Foundation
import WordRecitingCore

/// 用户任务导航；保持原有左右双层竖向列表和创作页的横向滚动骨架。
enum AppZone: String, CaseIterable, Identifiable, Sendable {
    case home = "今天"
    case learning = "阅读"
    case review = "复习"
    case data = "词汇"
    case progress = "进展"
    case settings = "设置"

    var id: String { rawValue }

    var icon: String {
        switch self {
        case .home: return "house"
        case .learning: return "book.closed"
        case .review: return "rectangle.on.rectangle"
        case .data: return "text.book.closed"
        case .progress: return "chart.bar"
        case .settings: return "gearshape"
        }
    }

    /// 显式定义二级入口次序；单入口区域省去空的第二列。
    var sections: [AppSection] {
        switch self {
        case .home: return [.home]
        case .learning: return [.creation, .reading, .rssSources]
        case .review: return [.study]
        case .data: return [.vocabulary, .decks, .dictionary, .synonyms]
        case .progress: return [.analytics]
        case .settings: return [.model, .general, .storage, .display]
        }
    }

    var defaultSection: AppSection {
        switch self {
        case .home: return .home
        case .learning: return .creation
        case .review: return .study
        case .data: return .vocabulary
        case .progress: return .analytics
        case .settings: return .model
        }
    }

    var showsSectionSidebar: Bool { sections.count > 1 }
}

// MARK: - 二级子区（既有页面全部保留）

enum AppSection: String, CaseIterable, Identifiable, Sendable {
    case home = "今天"
    case decks = "词库"
    case vocabulary = "词汇"
    case synonyms = "同义词"
    case rssSources = "RSS 源"
    case analytics = "分析"
    case dictionary = "词典"
    case creation = "生成与改写"
    case reading = "RSS 阅读"
    case study = "复习"
    case model = "模型"
    case general = "通用"
    case storage = "储存"
    case display = "显示"

    var id: String { rawValue }

    var zone: AppZone {
        switch self {
        case .home: return .home
        case .creation, .reading, .rssSources: return .learning
        case .study: return .review
        case .decks, .vocabulary, .synonyms, .dictionary: return .data
        case .analytics: return .progress
        case .model, .general, .storage, .display: return .settings
        }
    }

    var icon: String {
        switch self {
        case .home: return "house"
        case .decks: return "rectangle.stack"
        case .vocabulary: return "person.text.rectangle"
        case .synonyms: return "arrow.left.arrow.right"
        case .rssSources: return "dot.radiowaves.left.and.right"
        case .analytics: return "chart.bar"
        case .dictionary: return "character.book.closed"
        case .creation: return "square.and.pencil"
        case .reading: return "book.closed"
        case .study: return "book"
        case .model: return "cpu"
        case .general: return "sliders.horizontal.3"
        case .storage: return "externaldrive"
        case .display: return "display"
        }
    }
}
