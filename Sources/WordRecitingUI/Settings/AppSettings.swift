import Foundation
import Observation
import WordRecitingCore

/// 应用设置（UserDefaults 持久化）。
/// 集中管理：LLM 生成配置（档位 / 远端服务 / 模型路径）+ 复习调度算法。
/// @ai: 设置页与生成页共用；UI 通过 SettingsViewModel 读写，不改裸 defaults。
@MainActor
@Observable
final class AppSettings {

    /// 全局共享实例（App 生命周期内单例）。
    static let shared = AppSettings()

    private let defaults: UserDefaults

    /// 变更令牌：UserDefaults 支撑的 computed property 不受 @Observable 自动追踪，
    /// 这里用「一个 stored 属性」作为所有设置项的统一观测信号——
    /// 读设置时 access 它建立依赖，写设置时自增触发重算。
    /// @ai: 不加这层，`@Observable` 只对 stored property 生成观察支持，
    ///      而本类全部属性都是 computed → SwiftUI 永远不因设置变化重绘
    ///      （实测：切「进程内本地」不显示本地 agent 增强区、embedding 远端输入框不出现、
    ///      onChange 完全不触发）。改动后必须在**所有** getter/setter 成对补 access/bump，
    ///      新增设置项时同样处理，否则该项又会静默不刷新。
    private var changeToken = 0

    /// 读取设置时的观测登记（在 getter 首行调用）。
    @inline(__always)
    private func track() { access(keyPath: \.changeToken) }

    /// 写入设置后的变更通知（在 setter 末尾调用）。
    @inline(__always)
    private func bump() { changeToken &+= 1 }

    /// 机密存储（API Key 走这里，不落 UserDefaults 明文）。
    private let secrets: any SecretStore

    /// Non-secret diagnostic. Never include key content or provider response bodies.
    private(set) var credentialStorageWarning: String?

    init(defaults: UserDefaults = .standard,
         secrets: (any SecretStore)? = nil) {
        self.defaults = defaults
        // @ai: `defaults == .standard` 时用真实 Keychain；测试传入自定义 suite 时
        //      按 suite 标识复用进程内实现——同一个 suite 的多个 AppSettings 实例
        //      必须共享存储，否则「写→新建实例→读」的持久化语义会失效。
        if let secrets {
            self.secrets = secrets
        } else if defaults === UserDefaults.standard {
            self.secrets = KeychainSecretStore.shared
        } else {
            // 同一个 UserDefaults 实例 → 同一个内存存储（测试里「写→新建 AppSettings→读」成立）
            let identifier = String(describing: ObjectIdentifier(defaults))
            self.secrets = InMemorySecretStore.shared(identifier: identifier)
        }
        migrateLegacyPaths()
        migrateAPIKeyToKeychain()
        _ = migrateAPIConfigKeys()
    }

    /// 把历史版本明文存在 UserDefaults 里的 API Key 迁到 Keychain 并清除明文（幂等）。
    /// @ai: 1.0.0 之前 `settings.llmAPIKey` 直接 `defaults.set`，是明文 plist。
    ///      迁移后必须**删掉** UserDefaults 里的原值，否则明文仍在盘上（等于没修）。
    private func migrateAPIKeyToKeychain() {
        guard let legacy = defaults.string(forKey: Key.llmAPIKey), !legacy.isEmpty else { return }
        let prior = secrets.readSecret(for: Key.llmAPIKey)
        guard prior.isAvailable else { credentialStorageWarning = "钥匙串读取失败，已保留旧凭据。"; return }
        if prior == .missing {
            guard secrets.setSecret(legacy, for: Key.llmAPIKey),
                  secrets.secret(for: Key.llmAPIKey) == legacy else {
                credentialStorageWarning = "钥匙串不可用。旧凭据尚未迁移；请恢复钥匙串访问后重新启动。"
                return
            }
        }
        defaults.removeObject(forKey: Key.llmAPIKey)
    }

    /// 1.0.0 改名后，把 UserDefaults 里指向旧目录的绝对路径迁到新目录（幂等）。
    /// @ai: 目录迁移在 AppIdentity.ensureSupportDirectory 里做，持久化路径不会自动跟着改；
    ///      不改就会让本地模型/二进制指向已不存在的旧目录（本地模型"无法使用"）。
    private func migrateLegacyPaths() {
        for key in [Key.localModelPath, Key.llamaServerBinaryPath] {
            guard let raw = defaults.string(forKey: key),
                  let migrated = AppIdentity.migrateLegacyPath(raw),
                  migrated != raw else { continue }
            defaults.set(migrated, forKey: key)
        }
    }

    // MARK: - 键名

    private enum Key {
        static let generatorTier = "settings.generatorTier"
        static let remoteProvider = "settings.remoteProvider"
        static let llmModel = "settings.llmModel"
        static let llmBaseURL = "settings.llmBaseURL"
        static let llmAPIKey = "settings.llmAPIKey"
        static let localModelPath = "settings.localModelPath"
        static let schedulerID = "settings.schedulerID"
        static let embeddingVerification = "settings.embeddingVerification"
        static let contextWindow = "settings.contextWindow"
        static let maxOutputTokens = "settings.maxOutputTokens"
        static let defaultTargetCount = "settings.defaultTargetCount"
        static let defaultArticleLength = "settings.defaultArticleLength"
        static let defaultWordFilter = "settings.defaultWordFilter"
        static let defaultRandomCount = "settings.defaultRandomCount"
        static let wordScoringID = "settings.wordScoringID"
        static let appearanceMode = "settings.appearanceMode"
        static let apiConfigs = "settings.apiConfigs"
        static let activeAPIConfigID = "settings.activeAPIConfigID"
        static let embeddingSource = "settings.embeddingSource"
        static let embeddingModel = "settings.embeddingModel"
        static let useAgentSidecar = "settings.useAgentSidecar"
        static let useLocalAgentEnhancement = "settings.useLocalAgentEnhancement"
        static let llamaServerBinaryPath = "settings.llamaServerBinaryPath"
        static let llamaServerLifecycle = "settings.llamaServerLifecycle"
    }

    // MARK: - 生成配置

    /// 默认生成方式（进程内本地 / 远端 LLM）。默认远端，进程内引擎接入后用户可在设置切换。
    var generatorTier: GeneratorTier {
        get {
            track()
            guard let raw = defaults.string(forKey: Key.generatorTier),
                  let tier = GeneratorTier(rawValue: raw) else { return .remote }
            return tier
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.generatorTier)
            bump()
        }
    }

    /// 远端服务类型（Ollama / OpenAI API）。
    var remoteProvider: RemoteProvider {
        get {
            track()
            guard let raw = defaults.string(forKey: Key.remoteProvider),
                  let provider = RemoteProvider(rawValue: raw) else { return .ollama }
            return provider
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.remoteProvider)
            bump()
        }
    }

    var llmModel: String {
        get {
            track()
            return defaults.string(forKey: Key.llmModel) ?? RemoteProvider.ollama.defaultModel
        }
        set {
            defaults.set(newValue, forKey: Key.llmModel)
            bump()
        }
    }

    var llmBaseURL: String {
        get {
            track()
            return defaults.string(forKey: Key.llmBaseURL) ?? RemoteProvider.ollama.defaultBaseURL
        }
        set {
            defaults.set(newValue, forKey: Key.llmBaseURL)
            bump()
        }
    }

    var llmAPIKey: String {
        get {
            track()
            // @ai: Key 存 Keychain（不再明文落 UserDefaults plist）。
            //      兼容：极旧数据若仍在 defaults（迁移未跑），getter 兜底读取。
            return secrets.secret(for: Key.llmAPIKey)
                ?? defaults.string(forKey: Key.llmAPIKey)
                ?? ""
        }
        set { _ = replaceActiveCredential(newValue) }
    }

    // An empty transient generation form is not an explicit delete request.
    func persistActiveCredential(_ value: String) {
        guard !value.isEmpty else { return }
        _ = replaceActiveCredential(value)
    }

    @discardableResult
    private func replaceActiveCredential(_ value: String) -> Bool {
        guard applyCredentialWrites([(Key.llmAPIKey, value.isEmpty ? nil : value)]) else { return false }
        defaults.removeObject(forKey: Key.llmAPIKey)
        bump()
        return true
    }

    // MARK: - 进程内模型

    /// 当前选中的进程内 GGUF 模型文件路径。
    var localModelPath: String? {
        get {
            track()
            return defaults.string(forKey: Key.localModelPath)
        }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.localModelPath)
            } else {
                defaults.removeObject(forKey: Key.localModelPath)
            }
            bump()
        }
    }

    /// 已选模型文件是否真实可用（存在且是文件）。
    /// @ai: 只读判断，供设置页提示；不改变 localModelPath 的原值语义。
    var localModelPathIsUsable: Bool {
        guard let path = localModelPath, !path.isEmpty else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return false }
        return !isDir.boolValue
    }

    // MARK: - 复习调度

    /// 复习调度算法（当前 StudySystem 固定 SM-2；FSRS 接入后生效）。
    var schedulerID: SchedulerID {
        get {
            track()
            guard let raw = defaults.string(forKey: Key.schedulerID),
                  let sid = SchedulerID(rawValue: raw) else { return .sm2 }
            return sid
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.schedulerID)
            bump()
        }
    }

    /// 选词打分策略（默认随机，与升级前一致）。
    var wordScoringID: WordScoringID {
        get {
            track()
            guard let raw = defaults.string(forKey: Key.wordScoringID),
                  let id = WordScoringID(rawValue: raw) else { return .random }
            return id
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.wordScoringID)
            bump()
        }
    }

    // MARK: - 逐词融入验证强度

    /// generate-rewrite 逐词融入的验证强度（light/standard/strict）。
    var embeddingVerification: EmbeddingVerification {
        get {
            track()
            guard let raw = defaults.string(forKey: Key.embeddingVerification),
                  let level = EmbeddingVerification(rawValue: raw) else { return .standard }
            return level
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.embeddingVerification)
            bump()
        }
    }

    // MARK: - 词向量来源（RAG 选锚）

    /// 词向量来源：内置 GloVe（默认，随 app 分发）/ 远端 embeddings API。
    var embeddingSource: EmbeddingSource {
        get {
            track()
            guard let raw = defaults.string(forKey: Key.embeddingSource),
                  let source = EmbeddingSource(rawValue: raw) else { return .builtinGloVe }
            return source
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.embeddingSource)
            bump()
        }
    }

    /// 远端 embedding 模型名（仅 embeddingSource == .remoteAPI 生效）。
    /// @ai: 服务地址与 Key 复用上方远端 API 配置（activeAPIConfig）；Ollama 常用 nomic-embed-text。
    var embeddingModel: String {
        get {
            track()
            return defaults.string(forKey: Key.embeddingModel) ?? "nomic-embed-text"
        }
        set {
            defaults.set(newValue, forKey: Key.embeddingModel)
            bump()
        }
    }

    /// 远端档是否走 Agent sidecar 管线（OpenAI Agents SDK 编排，含 guardrail 拦截与自动修正）。
    /// @ai: 默认关闭——sidecar 未打包（Task 7 前）仅开发环境可用；开启后不可用时自动回退本地管线。
    var useAgentSidecar: Bool {
        get {
            track()
            return defaults.object(forKey: Key.useAgentSidecar) as? Bool ?? false
        }
        set {
            defaults.set(newValue, forKey: Key.useAgentSidecar)
            bump()
        }
    }

    // MARK: - 本地 agent 增强（进程内档 .processLocal 走 sidecar）

    /// 进程内本地档是否启用「本地 agent 增强」：spawn llama-server 监听 localhost:port，
    /// sidecar 指向它，复用远端 sidecar 同款 guardrail + 自动修正循环。
    /// @ai: 默认关闭——需先下载 llama-server 二进制；不可用时回退 LocalLLMGenerator。
    ///      与 useAgentSidecar 互不干扰：useAgentSidecar 管远端档，本开关管进程内档。
    var useLocalAgentEnhancement: Bool {
        get {
            track()
            return defaults.object(forKey: Key.useLocalAgentEnhancement) as? Bool ?? false
        }
        set {
            defaults.set(newValue, forKey: Key.useLocalAgentEnhancement)
            bump()
        }
    }

    /// 已下载的 llama-server 二进制路径（nil = 未下载）。
    /// @ai: 由 LlamaServerDownloader 下载后写入；设置页据此显示「下载/已就绪」状态。
    var llamaServerBinaryPath: String? {
        get {
            track()
            return defaults.string(forKey: Key.llamaServerBinaryPath)
        }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.llamaServerBinaryPath)
            } else {
                defaults.removeObject(forKey: Key.llamaServerBinaryPath)
            }
            bump()
        }
    }

    /// llama-server 进程生命周期策略（常驻 / 按生成启停 / 闲置超时停）。
    var llamaServerLifecycle: LlamaServerLifecycle {
        get {
            track()
            guard let raw = defaults.string(forKey: Key.llamaServerLifecycle),
                  let v = LlamaServerLifecycle(rawValue: raw) else { return .idleTimeout }
            return v
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.llamaServerLifecycle)
            bump()
        }
    }

    // MARK: - 生成上下文（动态输出上限 + 窗口压缩）

    /// 模型上下文窗口（tokens）：长 prompt 压缩判断依据；
    /// 本地 llama.cpp 默认 n_ctx=2048，远端按模型调大（如 qwen2.5~32K / gpt-4o~128K）。
    var contextWindow: Int {
        get {
            track()
            return defaults.object(forKey: Key.contextWindow) as? Int ?? 2048
        }
        set {
            defaults.set(newValue, forKey: Key.contextWindow)
            bump()
        }
    }

    /// 输出 token 上限（0 = 自动按目标字数动态计算：字数×1.5+200，并 clamp 到上下文窗口 3/4；>0 = 用户固定覆盖）。
    var maxOutputTokens: Int {
        get {
            track()
            return defaults.object(forKey: Key.maxOutputTokens) as? Int ?? 0
        }
        set {
            defaults.set(newValue, forKey: Key.maxOutputTokens)
            bump()
        }
    }

    // MARK: - 生成默认

    /// 默认目标词数量（造文默认选词个数）。
    var defaultTargetCount: Int {
        get {
            track()
            return defaults.object(forKey: Key.defaultTargetCount) as? Int ?? 10
        }
        set {
            defaults.set(newValue, forKey: Key.defaultTargetCount)
            bump()
        }
    }

    /// 默认文章字数（造文默认长度，供提示词使用）。
    var defaultArticleLength: Int {
        get {
            track()
            return defaults.object(forKey: Key.defaultArticleLength) as? Int ?? 400
        }
        set {
            defaults.set(newValue, forKey: Key.defaultArticleLength)
            bump()
        }
    }

    // MARK: - 选词默认

    /// 默认选词过滤范围（WordFilter rawValue）。
    var defaultWordFilter: String {
        get {
            track()
            return defaults.string(forKey: Key.defaultWordFilter) ?? "all"
        }
        set {
            defaults.set(newValue, forKey: Key.defaultWordFilter)
            bump()
        }
    }

    /// 默认随机选词数量。
    var defaultRandomCount: Int {
        get {
            track()
            return defaults.object(forKey: Key.defaultRandomCount) as? Int ?? 10
        }
        set {
            defaults.set(newValue, forKey: Key.defaultRandomCount)
            bump()
        }
    }

    // MARK: - 显示

    /// 外观模式（跟随系统/浅色/深色）。
    var appearanceMode: AppearanceMode {
        get {
            track()
            guard let raw = defaults.string(forKey: Key.appearanceMode),
                  let mode = AppearanceMode(rawValue: raw) else { return .auto }
            return mode
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.appearanceMode)
            bump()
        }
    }

    // MARK: - API 配置（多条，可增删改；当前选中的为生效配置）

    // Separate namespace prevents collisions with the historical active-key entry.
    private func apiConfigSecretKey(_ id: String) -> String {
        "settings.apiConfigKey." + id
    }

    /// Decode legacy metadata and migrate secrets before removing the old plaintext JSON.
    /// A failed Keychain write leaves the original data intact for retry, never creates new plaintext.
    @discardableResult
    private func migrateAPIConfigKeys() -> Bool {
        guard let data = defaults.data(forKey: Key.apiConfigs) else { return true }
        guard let list = try? JSONDecoder().decode([StoredAPIConfig].self, from: data),
              Set(list.map(\.id)).count == list.count else {
            credentialStorageWarning = "无法读取旧 API 配置，已保留原始数据。"
            return false
        }
        guard list.contains(where: { $0.apiKey != nil }) else { return true }
        for item in list {
            guard let legacy = item.apiKey, !legacy.isEmpty else { continue }
            let key = apiConfigSecretKey(item.id)
            // If a previous partially completed migration already copied this key, do not overwrite it.
            let prior = secrets.readSecret(for: key)
            guard prior.isAvailable else { credentialStorageWarning = "钥匙串读取失败，已保留旧凭据。"; return false }
            if prior == .missing {
                guard secrets.setSecret(legacy, for: key),
                      secrets.secret(for: key) == legacy else {
                    credentialStorageWarning = "钥匙串不可用。旧 API 配置尚未迁移；请恢复钥匙串访问后重新启动。"
                    return false
                }
            }
        }
        let scrubbed = list.map { item -> StoredAPIConfig in
            var copy = item
            copy.apiKey = nil
            return copy
        }
        guard let encoded = try? JSONEncoder().encode(scrubbed) else { return false }
        defaults.set(encoded, forKey: Key.apiConfigs)
        return true
    }

    /// JSON stores metadata only. The APIConfig returned to callers stays source-compatible.
    var apiConfigs: [APIConfig] {
        get {
            track()
            guard let data = defaults.data(forKey: Key.apiConfigs),
                  let list = try? JSONDecoder().decode([StoredAPIConfig].self, from: data),
                  !list.isEmpty else {
                let read = secrets.readSecret(for: Key.llmAPIKey)
                return [APIConfig(
                    id: "default", name: "默认",
                    provider: remoteProvider, model: llmModel,
                    baseURL: llmBaseURL, apiKey: read.value ?? defaults.string(forKey: Key.llmAPIKey) ?? "",
                    credentialAvailable: read.isAvailable)]
            }
            // apiKey can only be present after a failed legacy migration; retain usability without writing it back.
            return list.map { item in
                let read = secrets.readSecret(for: apiConfigSecretKey(item.id))
                return APIConfig(id: item.id, name: item.name, provider: item.provider,
                          model: item.model, baseURL: item.baseURL,
                          apiKey: read.value ?? item.apiKey ?? "",
                          isThinking: item.isThinking, credentialAvailable: read.isAvailable)
            }
        }
        set { _ = persistAPIConfigs(newValue) }
    }

    @discardableResult
    private func persistAPIConfigs(_ configs: [APIConfig], clearCredentialIDs: Set<String> = []) -> Bool {
        guard configs.allSatisfy(\.credentialAvailable) else {
            credentialStorageWarning = "钥匙串读取失败，未保存配置；请重新打开设置。"
            return false
        }
        guard !configs.isEmpty, Set(configs.map(\.id)).count == configs.count,
              migrateAPIConfigKeys(),
              let encoded = try? JSONEncoder().encode(configs.map(StoredAPIConfig.init)) else {
            return false
        }
        let previous = (defaults.data(forKey: Key.apiConfigs)
            .flatMap { try? JSONDecoder().decode([StoredAPIConfig].self, from: $0) }) ?? []
        let newIDs = Set(configs.map(\.id))
        // Empty metadata snapshots are not a deletion. Only an explicit clear/remove is.
        let writes: [(String, String?)] = configs.compactMap { config in
            if !config.apiKey.isEmpty { return (apiConfigSecretKey(config.id), config.apiKey) }
            if clearCredentialIDs.contains(config.id) { return (apiConfigSecretKey(config.id), nil) }
            return nil
        } + previous.filter { !newIDs.contains($0.id) }.map { (apiConfigSecretKey($0.id), nil) }
        // Read all retained keys too, before changing any setting.
        guard configs.allSatisfy({ secrets.readSecret(for: apiConfigSecretKey($0.id)).isAvailable }),
              secrets.readSecret(for: Key.llmAPIKey).isAvailable else {
            credentialStorageWarning = "钥匙串读取失败，未保存配置。"
            return false
        }
        guard applyCredentialWrites(writes) else { return false }
        defaults.set(encoded, forKey: Key.apiConfigs)
        bump()
        return true
    }

    private func applyCredentialWrites(_ writes: [(String, String?)]) -> Bool {
        let snapshots = writes.map { ($0.0, $0.1, secrets.readSecret(for: $0.0)) }
        guard snapshots.allSatisfy({ $0.2.isAvailable }) else {
            credentialStorageWarning = "钥匙串读取失败，未修改凭据。"
            return false
        }
        var changed: [(String, SecretReadResult)] = []
        for (key, value, old) in snapshots {
            let desired = value.map(SecretReadResult.found) ?? .missing
            if old == desired { continue }
            let written = secrets.setSecret(value, for: key)
            if written { changed.append((key, old)) }
            guard written, secrets.readSecret(for: key) == desired else {
                for (changedKey, prior) in changed.reversed() {
                    _ = secrets.setSecret(prior.value, for: changedKey)
                }
                credentialStorageWarning = "钥匙串写入或删除失败，未保存新凭据。"
                return false
            }
        }
        return true
    }

    /// 当前生效的 API 配置 id（无则取第一条）。
    var activeAPIConfigID: String? {
        get {
            track()
            return defaults.string(forKey: Key.activeAPIConfigID)
        }
        set {
            if let newValue {
                defaults.set(newValue, forKey: Key.activeAPIConfigID)
            } else {
                defaults.removeObject(forKey: Key.activeAPIConfigID)
            }
            bump()
        }
    }

    /// 当前生效的 API 配置（按 activeAPIConfigID 匹配，找不到取第一条）。
    var activeAPIConfig: APIConfig {
        let list = apiConfigs
        return list.first { $0.id == activeAPIConfigID } ?? list[0]
    }

    /// 添加或更新一条 API 配置；更新 activeID 指向它，并同步到当前生效字段。
    func upsertAPIConfig(_ config: APIConfig, clearCredential: Bool = false) {
        var list = apiConfigs
        if let i = list.firstIndex(where: { $0.id == config.id }) {
            list[i] = config
        } else {
            list.append(config)
        }
        guard persistAPIConfigs(list, clearCredentialIDs: clearCredential ? [config.id] : []) else { return }
        activateAPIConfig(id: config.id)
    }

    /// 删除一条 API 配置；若删除的是当前生效项，切到第一条。
    func removeAPIConfig(id: String) {
        var list = apiConfigs
        list.removeAll { $0.id == id }
        guard persistAPIConfigs(list) else { return }
        if activeAPIConfigID == id {
            if let first = list.first { activateAPIConfig(id: first.id) }
        }
    }

    /// 设置当前生效的 API 配置 id，并同步到远端字段（生成页共用）。
    func activateAPIConfig(id: String) {
        guard let config = apiConfigs.first(where: { $0.id == id }) else { return }
        guard config.credentialAvailable else { credentialStorageWarning = "钥匙串读取失败，未切换配置。"; return }
        guard replaceActiveCredential(config.apiKey) else { return }
        activeAPIConfigID = id
        remoteProvider = config.provider
        llmModel = config.model
        llmBaseURL = config.baseURL
    }

    /// 把当前远端字段同步回 active 配置（生成页临时改后写回）。
    func syncActiveToFields() {
        activateAPIConfig(id: activeAPIConfig.id)
    }

    // MARK: - 工具

    /// 应用远端服务切换的默认值（地址/模型/Key 状态）。
    func applyProviderDefaults() {
        llmBaseURL = remoteProvider.defaultBaseURL
        llmModel = remoteProvider.defaultModel
        if !remoteProvider.needsAPIKey {
            llmAPIKey = ""
        }
    }

    /// 清除全部设置（测试用）。
    func reset() {
        // Read metadata IDs before deleting defaults; otherwise per-config Keychain entries are orphaned.
        let ids = apiConfigs.map(\.id)
        guard applyCredentialWrites(ids.map { (apiConfigSecretKey($0), nil) } + [(Key.llmAPIKey, nil)]) else {
            return
        }
        for key in [Key.generatorTier, Key.remoteProvider, Key.llmModel,
                    Key.llmBaseURL, Key.llmAPIKey, Key.localModelPath,
                    Key.schedulerID, Key.embeddingVerification,
                    Key.contextWindow, Key.maxOutputTokens,
                    Key.defaultTargetCount, Key.defaultArticleLength,
                    Key.defaultWordFilter, Key.defaultRandomCount, Key.wordScoringID,
                    Key.appearanceMode,
                    Key.apiConfigs, Key.activeAPIConfigID,
                    Key.embeddingSource, Key.embeddingModel,
                    Key.useAgentSidecar, Key.useLocalAgentEnhancement,
                    Key.llamaServerBinaryPath, Key.llamaServerLifecycle] {
            defaults.removeObject(forKey: key)
        }
        // @ai: Key 在 Keychain 里，`removeObject(forKey:)` 清不掉——必须显式删除，
        //      否则「恢复默认设置」后 API Key 仍然存在。
        credentialStorageWarning = nil
        bump()
    }
}

// MARK: - API 配置类型

/// Persistence representation only. apiKey is decoded solely from historical JSON;
/// new writes always construct this value with apiKey == nil, omitted by Codable.
private struct StoredAPIConfig: Codable {
    var id: String
    var name: String
    var provider: RemoteProvider
    var model: String
    var baseURL: String
    var isThinking: Bool?
    var apiKey: String?

    init(_ config: APIConfig) {
        id = config.id
        name = config.name
        provider = config.provider
        model = config.model
        baseURL = config.baseURL
        isThinking = config.isThinking
        apiKey = nil
    }
}


/// 一条远端 API 配置（服务名 + 提供商 + 模型 + 地址 + Key）。
/// @ai: 支持多条增删改；设置页下方独立管理区维护，上方默认配置区用菜单选择。
struct APIConfig: Identifiable, Equatable, Sendable {
    var id: String
    /// 显示名（如 "本地 Ollama" / "OpenAI 云端"）。
    var name: String
    var provider: RemoteProvider
    var model: String
    var baseURL: String
    var apiKey: String
    /// 模型是否思考型（nil=未探测，探测后写入；手动覆盖也是改此字段）。
    var isThinking: Bool? = nil
    /// False means the editor snapshot cannot distinguish missing from unreadable; never save it.
    var credentialAvailable: Bool = true
}

// MARK: - 设置枚举

/// 外观模式。
enum AppearanceMode: String, CaseIterable, Identifiable {
    case auto = "auto"
    case light = "light"
    case dark = "dark"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }
}

/// 词向量来源（RAG 选锚）。
enum EmbeddingSource: String, CaseIterable, Identifiable, Sendable {
    /// 内置 GloVe（30000 高频词 50 维，随 app 分发，零网络零命令行）。
    case builtinGloVe = "builtinGloVe"
    /// 远端 embeddings API（OpenAI 兼容端点，服务地址与 Key 复用远端 API 配置）。
    case remoteAPI = "remoteAPI"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .builtinGloVe: return "内置 GloVe"
        case .remoteAPI: return "远端 API"
        }
    }

    var help: String {
        switch self {
        case .builtinGloVe:
            return "随 app 分发的 3 万高频词向量，完全离线；生僻词自动用词库释义/LLM 兜底合成"
        case .remoteAPI:
            return "用远端 embedding 模型（如 Ollama nomic-embed-text）选锚，语义更准但依赖服务在线"
        }
    }
}
