import SwiftUI
import Observation
import WordRecitingCore

/// Each lookup gets its own existing dictionary VM. Older requests may finish
/// after a newer query/cancellation, but can never replace the visible result
/// or update the pin state for a newly selected word.
@MainActor
@Observable
final class QuickLookupSession {
    private(set) var active: SystemDictionaryViewModel?
    private(set) var isPinned: Bool?
    private(set) var pinError: String?
    private let world: World
    private let lookupOverride: SystemDictionaryViewModel.DictionaryLookup?
    @ObservationIgnored private var pending: Task<Void, Never>?

    init(world: World, lookupOverride: SystemDictionaryViewModel.DictionaryLookup? = nil) {
        self.world = world
        self.lookupOverride = lookupOverride
    }

    @discardableResult
    func lookup(_ input: String) -> Task<Void, Never>? {
        pending?.cancel()
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        active = nil
        isPinned = nil
        pinError = nil
        pending = nil
        guard !query.isEmpty else { return nil }

        let vm = SystemDictionaryViewModel(world: world, lookupOverride: lookupOverride)
        active = vm
        let task = Task { @MainActor [weak self] in
            await vm.search(query)
            guard !Task.isCancelled, let self, self.active === vm else { return }
            // Pin state is read-only while searching. Only explicit togglePin writes.
            switch vm.phase {
            case .found(let entry): self.refreshPin(for: entry.word)
            case .notFound(let word): self.refreshPin(for: word)
            case .idle, .looking: break
            }
        }
        pending = task
        return task
    }

    private func refreshPin(for word: String) {
        do {
            isPinned = try world.graph.isWordPinned(word)
            pinError = nil
        } catch {
            isPinned = nil
            pinError = "读取收藏状态失败：\(error.localizedDescription)"
        }
    }

    /// Explicit interaction only. Reuses the shared Pin service; no implicit
    /// mastery mark, review event, or study-card creation is performed by lookup.
    func togglePin() {
        guard let active, let isPinned else { return }
        let word: String
        let definition: String?
        switch active.phase {
        case .found(let entry):
            word = entry.word
            definition = entry.definition
        case .notFound(let missing):
            // A missing local definition is not evidence that the user's word is invalid.
            // Preserve the explicitly submitted wording as a bare lemma, never fabricate meaning.
            word = missing
            definition = nil
        case .idle, .looking:
            return
        }
        do {
            try world.setWordPinned(word, pinned: !isPinned, definition: definition)
            refreshPin(for: word)
        } catch {
            pinError = "更新收藏失败：\(error.localizedDescription)"
        }
    }

    func close() {
        pending?.cancel()
        pending = nil
        active = nil
        isPinned = nil
        pinError = nil
    }
}

@MainActor
struct QuickLookupView: View {
    let session: QuickLookupSession
    let onClose: () -> Void
    @State private var query = ""
    @FocusState private var inputFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Space.l) {
            HStack(spacing: Space.s) {
                TextField("输入或粘贴要查的单词、短语", text: $query)
                    .textFieldStyle(.roundedBorder)
                    .focused($inputFocused)
                    .onSubmit { session.lookup(query) }
                    .accessibilityLabel("查词输入")
                DButton("查询", rank: .primary, icon: "magnifyingglass",
                        disabled: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                    session.lookup(query)
                }
                IconButton(icon: "xmark", help: "关闭快速查词（Esc）") { onClose() }
            }
            Rule()
            result
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(Space.l)
        .onAppear {
            inputFocused = true
        }
        .task {
            // A newly hosted window may acquire keyboard focus after onAppear.
            // Defer once to let AppKit finish making the floating panel key.
            await Task.yield()
            guard !Task.isCancelled else { return }
            inputFocused = true
        }
        .onExitCommand(perform: onClose)
        .onDisappear { session.close() }
    }

    @ViewBuilder
    private var result: some View {
        if let vm = session.active {
            switch vm.phase {
            case .idle:
                hint("输入内容并按 Return 查询")
            case .looking:
                HStack(spacing: Space.s) {
                    ProgressView().controlSize(.small)
                    Text("正在查找 \(vm.lastQuery)…")
                        .font(Type.caption)
                        .foregroundStyle(Ink.secondary)
                }
            case .notFound(let word):
                VStack(alignment: .leading, spacing: Space.m) {
                    HStack {
                        Text(word).font(Type.displaySmall).textSelection(.enabled)
                        Spacer()
                        pinButton
                    }
                    Text("本机词典未找到释义，仍可收藏这次明确输入的词。")
                        .font(Type.caption).foregroundStyle(Ink.secondary)
                    pinWarning
                    Spacer()
                }
            case .found(let entry):
                VStack(alignment: .leading, spacing: Space.m) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            Text(entry.word).font(Type.displaySmall).textSelection(.enabled)
                            if let phonetic = entry.phonetic {
                                Text(phonetic).font(Type.monoLead).foregroundStyle(Ink.secondary)
                            }
                            if let pos = entry.partOfSpeech {
                                Text(pos).font(Type.caption).foregroundStyle(Ink.secondary)
                            }
                        }
                        Spacer()
                        pinButton
                    }
                    pinWarning
                    ScrollView {
                        Text(entry.definition)
                            .font(Type.reading)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    Text("本机系统词典 · \(vm.wordState.label)")
                        .font(Type.micro)
                        .foregroundStyle(Ink.tertiary)
                }
            }
        } else {
            hint("输入或主动粘贴单词，使用本机词典查询。")
        }
    }

    private var pinButton: some View {
        DButton(session.isPinned == true ? "已收藏" : "收藏",
                rank: .secondary,
                icon: session.isPinned == true ? "pin.fill" : "pin",
                disabled: session.isPinned == nil) {
            session.togglePin()
        }
        .help("收藏独立于掌握度，不会自动创建背诵卡片。")
    }

    @ViewBuilder
    private var pinWarning: some View {
        if let error = session.pinError {
            Text(error).font(Type.caption).foregroundStyle(.orange)
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(Type.caption)
            .foregroundStyle(Ink.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Local settings entry; it never captures other-app key presses or text.
@MainActor
struct QuickLookupSettingsView: View {
    private let controller = QuickLookupController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: Space.m) {
            HStack(spacing: Space.s) {
                Text("全局快捷键").font(Type.body)
                Picker("全局快捷键", selection: Binding(
                    get: { controller.preference },
                    set: { controller.setShortcut($0) })) {
                    ForEach(QuickLookupShortcut.allCases) { shortcut in
                        Text(shortcut.label).tag(shortcut)
                    }
                }
                .labelsHidden()
                .frame(maxWidth: Size.fieldControl)
                Spacer()
                DButton("打开查词", rank: .secondary, icon: "magnifyingglass") {
                    controller.show()
                }
            }
            if let warning = controller.warningMessage {
                Text(warning).font(Type.caption).foregroundStyle(.orange)
            } else if let active = controller.activeShortcut {
                Text("\(active.label) 已注册；应用运行期间，其他应用前台也可唤出。关闭主窗口后仍可快速查词，⌘Q 完全退出。")
                    .font(Type.caption).foregroundStyle(Ink.secondary)
            } else {
                Text("全局快捷键未启用；仍可从应用菜单或这里打开查词。")
                    .font(Type.caption).foregroundStyle(Ink.secondary)
            }
            Text("需自行输入或粘贴。不会读取其他应用的选区、屏幕、剪贴板或键入内容。按 Esc 关闭面板。")
                .font(Type.micro)
                .foregroundStyle(Ink.tertiary)
        }
    }
}
