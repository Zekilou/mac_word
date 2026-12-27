import SwiftUI
import WordRecitingCore

extension GenerateView {
    /// Explicit recommendation entry, never changes selected targets on opening.
    /// All choices remain editable in the popover; existing manual/deck/Pin
    /// selection and the generation button remain the user's workflow.
    var adaptiveTargetPicker: some View {
        DButton("推荐目标词", rank: .secondary, icon: "sparkles", disabled: vm.isGenerating) {
            refreshRecommendations()
            showRecommendations = true
        }
        .popover(isPresented: $showRecommendations) {
            VStack(alignment: .leading, spacing: Space.m) {
                HStack {
                    Text("语境推荐").font(Type.heading)
                    Spacer()
                    IconButton(icon: "arrow.clockwise", help: "刷新推荐") { refreshRecommendations() }
                }
                Text("按 Pin、到期和学习证据选择，避开上篇造文目标。不自动生成。")
                    .font(Type.micro).foregroundStyle(Ink.secondary)
                if recommendedCandidates.isEmpty {
                    Text("暂无新的推荐目标，可手动选词。").font(Type.caption)
                        .foregroundStyle(Ink.secondary)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: Space.m) {
                            ForEach(recommendedCandidates) { item in
                                Button {
                                    if vm.pickedLemmaIds.contains(item.lemmaId) {
                                        vm.pickedLemmaIds.remove(item.lemmaId)
                                    } else {
                                        vm.pickedLemmaIds.insert(item.lemmaId)
                                    }
                                } label: {
                                    HStack(alignment: .top, spacing: Space.s) {
                                        Image(systemName: vm.pickedLemmaIds.contains(item.lemmaId)
                                              ? "checkmark.circle.fill" : "circle")
                                        VStack(alignment: .leading, spacing: Space.xxs) {
                                            Text(item.surface).font(Type.body)
                                            Text(item.reasons.map(\.rawValue).joined(separator: " · "))
                                                .font(Type.micro).foregroundStyle(Ink.secondary)
                                        }
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    .frame(maxHeight: Size.articleMax / 2)
                    DButton("加入全部推荐", rank: .secondary, icon: "plus") {
                        vm.pickedLemmaIds.formUnion(recommendedCandidates.map(\.lemmaId))
                    }
                }
            }
            .padding(Space.l)
            .frame(width: Size.panePicker)
        }
    }

    private func refreshRecommendations() {
        do {
            // Retain already chosen recommendations so the user can deselect
            // them, then append new suggestions without silently selecting any.
            let selected = recommendedCandidates.filter { vm.pickedLemmaIds.contains($0.lemmaId) }
            let suggestions = try vm.world.graph.recommendContextTargets(excluding: vm.pickedLemmaIds)
            recommendedCandidates = selected + suggestions
            vm.errorMessage = nil
        } catch {
            vm.errorMessage = error.localizedDescription
        }
    }

    /// A separate optional action outside prose. It is never opened by an article,
    /// and the answer is not visible until the user explicitly submits or reveals.
    var contextualRecallButton: some View {
        DButton("轻回忆", rank: .secondary, icon: "brain.head.profile", disabled: vm.isGenerating) {
            openContextRecall()
        }
        .help("可选：从较早主动标记过的文章中做一个语境填空")
        .popover(isPresented: $showRecall) {
            VStack(alignment: .leading, spacing: Space.m) {
                Text("旧语境 · 轻回忆").font(Type.heading)
                if let prompt = recallPrompt {
                    Text(prompt.maskedSentence).font(Type.reading)
                        .fixedSize(horizontal: false, vertical: true)
                    if let result = recallResult {
                        Text(outcomeText(result.outcome)).font(Type.caption)
                        if let answer = result.answer {
                            Text(answer).font(Type.titleLarge).textSelection(.enabled)
                        }
                        DButton("关闭", rank: .secondary, icon: "xmark") { showRecall = false }
                    } else {
                        Text("输入原文词形或短语（不确定可以直接跳过）。")
                            .font(Type.caption).foregroundStyle(Ink.secondary)
                        TextField("回忆原词", text: $recallAnswer)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { finishRecall(.answer(recallAnswer)) }
                        HStack(spacing: Space.s) {
                            DButton("提交", rank: .primary, icon: "checkmark",
                                    disabled: recallAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                                finishRecall(.answer(recallAnswer))
                            }
                            DButton("看原词", rank: .secondary, icon: "eye") {
                                finishRecall(.reveal)
                            }
                            DButton("跳过", rank: .secondary, icon: "forward.end") {
                                finishRecall(.skip)
                            }
                        }
                    }
                } else {
                    Text("暂无适合的旧语境。继续阅读即可。").font(Type.caption)
                        .foregroundStyle(Ink.secondary)
                }
                if let recallError {
                    Text(recallError).font(Type.caption).foregroundStyle(.red)
                }
            }
            .padding(Space.l)
            .frame(width: Size.paneReadText, alignment: .leading)
        }
    }

    private func openContextRecall() {
        showHistory = false // don't display old article previews next to the hidden answer
        recallSelectionID = vm.readingSelectionID
        recallPrompt = nil
        recallResult = nil
        recallAnswer = ""
        recallError = nil
        do {
            recallPrompt = try ContextRecall.nextPrompt(world: vm.world,
                                                         excludingArticleID: vm.readingArticleID)
        } catch { recallError = error.localizedDescription }
        showRecall = true
    }

    private func finishRecall(_ response: ContextRecallResponse) {
        guard let prompt = recallPrompt, recallResult == nil,
              !vm.isGenerating, recallSelectionID == vm.readingSelectionID else {
            showRecall = false
            return
        }
        do {
            let result = try ContextRecall.respond(to: prompt, with: response, world: vm.world,
                                                    excludingArticleID: vm.readingArticleID)
            recallResult = result
            recallError = nil
            recallAnswer = ""
            if result.outcome == .skipped { showRecall = false }
            if result.outcome == .exactMatch { vm.loadWordMastery() }
        } catch { recallError = error.localizedDescription }
    }

    /// Dismissing before an answer is neutral and terminal for this context,
    /// just like Skip. If the article selection already changed, a stale
    /// disposition simply cannot be recorded; no learning event is possible.
    func dismissPendingRecall() {
        guard let prompt = recallPrompt, recallResult == nil else { return }
        recallPrompt = nil
        recallAnswer = ""
        do {
            recallResult = try ContextRecall.respond(to: prompt, with: .skip, world: vm.world,
                                                      excludingArticleID: vm.readingArticleID)
        } catch {
            // A changed context is intentionally not reused. No score was made.
            recallError = error.localizedDescription
        }
    }

    private func outcomeText(_ outcome: ContextRecallResult.Outcome) -> String {
        switch outcome {
        case .exactMatch: return "与原文相符，已记录一次有语境提示的回忆。"
        case .notVerified: return "未与原文匹配；其他表达可能合理，本次不计对错。"
        case .revealed: return "已显示原词，本次不计回忆成功。"
        case .skipped: return "已跳过，不改变学习证据。"
        }
    }
}
