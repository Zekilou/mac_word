import SwiftUI
import WordRecitingCore

/// 今天：学习入口在前，真实记录在后；更多数据保留在进展页。
struct HomeView: View {
    @State private var vm: HomeViewModel
    private let onNavigate: (AppSection) -> Void

    init(world: World, onNavigate: @escaping (AppSection) -> Void) {
        _vm = State(initialValue: HomeViewModel(world: world))
        self.onNavigate = onNavigate
    }

    var body: some View {
        PageBody {
            todayHeader
            if let err = vm.errorMessage {
                Text("读取学习记录失败：\(err)").font(Type.caption).foregroundStyle(.red)
            }
            if vm.isFirstRun {
                welcomeCard
            } else {
                quickActions
            }
            if let stats = vm.stats {
                HStack(spacing: Space.m) {
                    StatTile(label: "到期复习", value: "\(stats.dueCount)",
                             icon: "clock", tint: .accentColor, emphasis: true)
                    StatTile(label: "今日已复习", value: "\(stats.reviewedToday)",
                             icon: "checkmark.circle", tint: .green, emphasis: true)
                    Spacer(minLength: 0)
                }
            }
            if let d = vm.distribution, d.total > 0 {
                ChartCard(title: "已观测词汇", subtitle: "已有学习证据的概率档位，不等于完整词汇量") {
                    AnalyticsLevelBar(segments: [
                        LevelSegment(label: "已会", value: Double(d.known), tint: .green),
                        LevelSegment(label: "学习中", value: Double(d.learning), tint: .orange),
                        LevelSegment(label: "不会", value: Double(d.unknown), tint: .red)
                    ], total: Double(d.total))
                    HStack {
                        ChartSeriesLegend(series: [.known, .learning, .unknown])
                        Spacer()
                        DButton("查看进展", rank: .quiet) { onNavigate(.analytics) }
                    }
                }
            }
        }
        .onAppear { vm.reload() }
    }

    private var todayHeader: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(Date().formatted(.dateTime.year().month().day().weekday(.wide)))
                .font(Type.section)
            Spacer()
            IconButton(icon: "arrow.clockwise", help: "刷新") { vm.reload() }
        }
    }

    private var welcomeCard: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            Text("欢迎使用 wordincontxt").font(Type.heading)
            Text("从你想读或想学的内容开始。学习记录保存在本机，在线模型和 RSS 按需使用。")
                .font(Type.caption).foregroundStyle(Ink.secondary)
                .fixedSize(horizontal: false, vertical: true)
            quickActions
            DButton("可选：初始化词汇记录", rank: .quiet) { onNavigate(.vocabulary) }
        }
        .padding(Space.l)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: Radius.card))
    }

    /// 等权的已有入口，不造新工作流或要求先导入词库。
    private var quickActions: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            actionRow("输入想学的词", detail: "打开造文，直接输入目标词和可选主题。", icon: "square.and.pencil", section: .creation)
            actionRow("读一篇文章", detail: "选择 RSS 来源并阅读。", icon: "book.closed", section: .reading)
            if !vm.isFirstRun {
                actionRow("复习", detail: vm.reviewDetail, icon: "rectangle.on.rectangle", section: .study)
            }
            actionRow("导入词库", detail: "使用 Anki 词书或 CSV，也可以稍后再导入。", icon: "square.and.arrow.down", section: .decks)
        }
    }

    private func actionRow(_ title: String, detail: String, icon: String, section: AppSection) -> some View {
        Button { onNavigate(section) } label: {
            HStack(spacing: Space.m) {
                Image(systemName: icon).font(IconSize.emphasis)
                    .frame(width: Size.navIcon)
                VStack(alignment: .leading, spacing: Space.xxs) {
                    Text(title).font(Type.bodyMedium)
                    Text(detail).font(Type.caption).foregroundStyle(Ink.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Image(systemName: "chevron.right").font(IconSize.control)
                    .foregroundStyle(Ink.tertiary)
            }
            .padding(Space.rowH)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Surface.field, in: RoundedRectangle(cornerRadius: Radius.control))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityHint(detail)
    }
}
