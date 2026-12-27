import Foundation
import LlamaSwift

/// 进程内 llama.cpp 客户端（LlamaSwift 提供的 llama.cpp C API）。
/// @ai: LLMClient 协议实现——加载 GGUF 到进程内，零网络推理；temperature > 0 使用分布采样，否则 greedy。
///      重量操作放 Task.detached 后台执行，避免卡主线程。
public struct LlamaCPPClient: LLMClient {
    public static let identifier = "llama-cpp"

    /// GGUF 模型文件路径（由设置页「进程内模型」选择）。
    let modelPath: String
    /// 上下文窗口（token 数）。
    let nCtx: UInt32
    /// 解码线程数。
    let nThreads: Int32

    public init(modelPath: String, nCtx: UInt32 = 2048, nThreads: Int32 = 4) {
        self.modelPath = modelPath
        self.nCtx = nCtx
        self.nThreads = nThreads
    }

    public func complete(prompt: String, maxTokens: Int, temperature: Double) async throws -> String {
        try await stream(prompt: prompt, maxTokens: maxTokens, temperature: temperature) { _ in }
    }

    public func stream(
        prompt: String, maxTokens: Int, temperature: Double,
        onToken: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        let path = modelPath
        let ctx = nCtx
        let threads = nThreads
        try Task.checkCancellation()
        let worker = Task.detached(priority: .userInitiated) {
            try LlamaEngine.generate(
                modelPath: path, prompt: prompt,
                maxTokens: maxTokens, temperature: temperature,
                nCtx: ctx, nThreads: threads, onToken: onToken)
        }
        return try await withTaskCancellationHandler(operation: {
            let result = try await worker.value
            try Task.checkCancellation()
            return result
        }, onCancel: { worker.cancel() })
    }
}

/// 进程内推理引擎：封装 llama.cpp C API（llama-model → context → tokenize → decode → sample）。
/// @ai: 模型通过共享租约复用；推理上下文独立。取消在模型加载或单次 C 解码返回后生效。
enum LlamaEngine {

    /// 进程内推理错误。
    enum InferenceError: LocalizedError, Sendable {
        case modelLoadFailed
        case contextCreateFailed
        case tokenizeFailed
        case decodeFailed(Int32)
        case emptyOutput

        var errorDescription: String? {
            switch self {
            case .modelLoadFailed: return "无法加载模型文件（可能不是有效的 GGUF，或模型与引擎不兼容）"
            case .contextCreateFailed: return "无法创建推理上下文（内存不足或上下文过大）"
            case .tokenizeFailed: return "提示词分词失败"
            case .decodeFailed(let code): return "推理解码失败（代码 \(code)）"
            case .emptyOutput: return "模型未生成任何内容"
            }
        }
    }

    static func generate(
        modelPath: String,
        prompt: String,
        maxTokens: Int,
        temperature: Double,
        nCtx: UInt32,
        nThreads: Int32,
        onToken: (@Sendable (String) -> Void)? = nil
    ) throws -> String {
        // 模型经共享缓存常驻复用（backend 全局初始化一次；同路径模型不重复加载，
        // 切换路径/空闲超时才释放——避免每次生成把 GGUF 反复搬进搬出内存）。
        // @ai: 必须走 withSession 租约——旧实现拿裸指针后在闭包外使用，
        //      另一线程切模型 / 退出时 releaseAll() 会 free 掉正在解码的权重（use-after-free）。
        //      闭包内不得把 model/vocab 存到外部。
        try Task.checkCancellation()
        return try LlamaModelCache.shared.withSession(for: modelPath) { model, vocab in
            try Task.checkCancellation()
            return try generateLocked(
                model: model, vocab: vocab, prompt: prompt, maxTokens: maxTokens,
                temperature: temperature, nCtx: nCtx, nThreads: nThreads, onToken: onToken)
        }
    }

    /// 在租约保护下的实际推理（model/vocab 由 withSession 提供，全程有效）。
    private static func generateLocked(
        model: OpaquePointer,
        vocab: OpaquePointer,
        prompt: String,
        maxTokens: Int,
        temperature: Double,
        nCtx: UInt32,
        nThreads: Int32,
        onToken: (@Sendable (String) -> Void)?
    ) throws -> String {
        // 2. 创建上下文（每任务各自建，KV 缓存独立；模型权重共享）
        var ctxParams = llama_context_default_params()
        ctxParams.n_ctx = nCtx
        ctxParams.n_batch = 512
        let batchSize = Int32(512)
        guard let ctx = llama_init_from_model(model, ctxParams) else {
            throw InferenceError.contextCreateFailed
        }
        defer { llama_free(ctx) }
        llama_set_n_threads(ctx, nThreads, max(2, nThreads * 2))

        // 3. 采样链：重复惩罚（抑制小模型"复读"循环）→ 温度 + 分布采样（随机），
        //    或 temperature <= 0 时退化为 greedy。
        //    @ai: 修复"多次生成完全相同"：此前固定 greedy（temperature 被忽略）→
        //    相同输入永远相同输出。现在温度 > 0 时走 temp + dist（随机种子），输出有差异。
        let sparams = llama_sampler_chain_default_params()
        guard let chain = llama_sampler_chain_init(sparams) else {
            throw InferenceError.contextCreateFailed
        }
        defer { llama_sampler_free(chain) }
        let vocabCount = llama_vocab_n_tokens(vocab)
        llama_sampler_chain_add(chain, llama_sampler_init_penalties(
            vocabCount, 128, 1.2, 0.0, 0.0))
        if temperature > 0 {
            llama_sampler_chain_add(chain, llama_sampler_init_temp(Float(temperature)))
            llama_sampler_chain_add(chain, llama_sampler_init_top_k(40))
            llama_sampler_chain_add(chain, llama_sampler_init_top_p(0.95, 1))
            llama_sampler_chain_add(chain, llama_sampler_init_min_p(0.05, 1))
            // LLAMA_DEFAULT_SEED（0xFFFFFFFF）= 每次随机种子，输出有差异
            llama_sampler_chain_add(chain, llama_sampler_init_dist(0xFFFF_FFFF))
        } else {
            llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        }

        // 4. 提示词 → tokens
        //    优先用模型自带 chat template 包裹（系统提示 + 用户提示），
        //    避免 chat 模型把裸提示词当"续写文本"回显提示词而不是作答。
        let chatPrompt: String?
        if let template = Self.chatTemplate(for: model) {
            chatPrompt = Self.applyChatTemplate(
                template, system: LLMSystemPrompt.articleOnly, user: prompt)
        } else {
            chatPrompt = nil
        }
        let promptText = chatPrompt ?? "\(LLMSystemPrompt.articleOnly)\n\n\(prompt)"
        // Tokenizer reports negative required capacity; never assume 4096 is the maximum.
        guard promptText.utf8.count <= Int(Int32.max) else { throw InferenceError.tokenizeFailed }
        try Task.checkCancellation()
        let capacity = Int(nCtx)
        let promptTokens = try tokenizePrompt(
            initialCapacity: min(4096, max(1, capacity)), maximumCapacity: capacity
        ) { buffer in
            promptText.withCString { cs in
                llama_tokenize(vocab, cs, Int32(promptText.utf8.count),
                    &buffer, Int32(buffer.count), chatPrompt == nil, chatPrompt != nil)
            }
        }
        let outputBudget = try boundedOutputBudget(
            requested: maxTokens, promptCount: promptTokens.count, capacity: capacity)

        // 5. 解码提示词批次（超过 n_batch 时分片，避免 llama.cpp 对超大 batch 直接 abort）
        //    @ai: 自查 pass 会把整篇文章嵌进提示词（>512 token），必须分片解码。
        var promptOffset = 0
        while promptOffset < promptTokens.count {
            try Task.checkCancellation()
            var chunk = Array(promptTokens[promptOffset..<min(promptOffset + Int(batchSize), promptTokens.count)])
            let batch = llama_batch_get_one(&chunk, Int32(chunk.count))
            let code = llama_decode(ctx, batch)
            try Task.checkCancellation()
            guard code == 0 else { throw InferenceError.decodeFailed(code) }
            promptOffset += chunk.count
        }

        // 6. 逐 token 生成（每 token 回调一次，供实时进度展示）
        var output = ""
        var pendingUTF8 = Data()
        var leadingEogSkips = 0
        var generated = 0
        while generated < outputBudget {
            try Task.checkCancellation()
            let token = llama_sampler_sample(chain, ctx, -1)
            if llama_vocab_is_eog(vocab, token) {
                if output.isEmpty && pendingUTF8.isEmpty && leadingEogSkips < 3 {
                    leadingEogSkips += 1
                    continue
                }
                try Task.checkCancellation()
                guard pendingUTF8.isEmpty else { throw LLMClientError.incompleteResponse("invalid UTF-8 tail") }
                guard !output.isEmpty else { throw InferenceError.emptyOutput }
                return output
            }
            generated += 1
            pendingUTF8.append(contentsOf: try pieceBytes(for: token, vocab: vocab))
            // Byte-level tokenizers can split a unicode scalar across tokens.
            if let piece = String(data: pendingUTF8, encoding: .utf8) {
                pendingUTF8.removeAll(keepingCapacity: true)
                output += piece
                try Task.checkCancellation()
                if !piece.isEmpty { onToken?(piece) }
            }
            // No need to decode the final token if we're out of context/output space.
            if generated == outputBudget { break }
            var nextToken = [token]
            let nextBatch = llama_batch_get_one(&nextToken, 1)
            let code = llama_decode(ctx, nextBatch)
            try Task.checkCancellation()
            guard code == 0 else { throw InferenceError.decodeFailed(code) }
        }
        try Task.checkCancellation()
        throw LLMClientError.incompleteResponse("length")
    }

    /// Pure budget arithmetic, after exact tokenization of template + system + user.
    static func boundedOutputBudget(requested: Int, promptCount: Int, capacity: Int) throws -> Int {
        guard requested > 0 else { throw LLMClientError.incompleteResponse("invalid output budget") }
        guard promptCount > 0, promptCount < capacity else {
            throw LLMClientError.contextBudget(prompt: promptCount, capacity: capacity)
        }
        return min(requested, capacity - promptCount)
    }

    /// Tokenizer negative size is a request to grow, not a hard failure.
    static func tokenizePrompt(
        initialCapacity: Int, maximumCapacity: Int,
        tokenizer: (inout [llama_token]) -> Int32
    ) throws -> [llama_token] {
        guard initialCapacity > 0, maximumCapacity >= initialCapacity,
              maximumCapacity <= Int(Int32.max) else { throw InferenceError.tokenizeFailed }
        var buffer = [llama_token](repeating: 0, count: initialCapacity)
        var count = tokenizer(&buffer)
        if count < 0 {
            let needed = -Int(count)
            guard needed > buffer.count, needed < maximumCapacity else {
                throw LLMClientError.contextBudget(prompt: needed, capacity: maximumCapacity)
            }
            buffer = [llama_token](repeating: 0, count: needed)
            count = tokenizer(&buffer)
        }
        guard count > 0, Int(count) <= buffer.count else { throw InferenceError.tokenizeFailed }
        return Array(buffer.prefix(Int(count)))
    }

    /// Dynamically size token pieces and preserve bytes across token boundaries.
    private static func pieceBytes(for token: llama_token, vocab: OpaquePointer) throws -> [UInt8] {
        var buf = [CChar](repeating: 0, count: 64)
        var len = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, false)
        if len < 0 {
            let needed = -Int(len)
            guard needed > buf.count, needed <= 1_048_576 else { throw InferenceError.tokenizeFailed }
            buf = [CChar](repeating: 0, count: needed)
            len = llama_token_to_piece(vocab, token, &buf, Int32(buf.count), 0, false)
        }
        guard len >= 0, Int(len) <= buf.count else { throw InferenceError.tokenizeFailed }
        return buf.prefix(Int(len)).map { UInt8(bitPattern: $0) }
    }

    // MARK: - Chat template

    /// 读取 GGUF 元数据中的 `tokenizer.chat_template`（如 qwen 的 `<|im_start|>` 模板）。
    private static func chatTemplate(for model: OpaquePointer) -> String? {
        var buf = [CChar](repeating: 0, count: 8192)
        var len = llama_model_meta_val_str(model, "tokenizer.chat_template", &buf, buf.count)
        if len >= buf.count {
            buf = [CChar](repeating: 0, count: Int(len) + 1)
            len = llama_model_meta_val_str(model, "tokenizer.chat_template", &buf, buf.count)
        }
        guard len > 0 else { return nil }
        return string(from: buf, length: Int(len))
    }

    /// 用模型自带 chat template 组装「system + user」消息并追加 assistant 引导标记。
    /// 模板不受支持时返回 nil（调用方回退到裸提示词）。
    private static func applyChatTemplate(_ tmpl: String, system: String, user: String) -> String? {
        tmpl.withCString { tmplC in
            "system".withCString { sysRoleC in
                system.withCString { sysC in
                    "user".withCString { usrRoleC in
                        user.withCString { usrC in
                            var messages = [
                                llama_chat_message(role: sysRoleC, content: sysC),
                                llama_chat_message(role: usrRoleC, content: usrC),
                            ]
                            var buf = [CChar](repeating: 0, count: 4096)
                            let needed = llama_chat_apply_template(
                                tmplC, &messages, 2, true, &buf, Int32(buf.count))
                            guard needed > 0 else { return nil }
                            if Int(needed) > buf.count {
                                buf = [CChar](repeating: 0, count: Int(needed) + 1)
                                guard llama_chat_apply_template(
                                    tmplC, &messages, 2, true, &buf, Int32(buf.count)) > 0 else {
                                    return nil
                                }
                            }
                            return string(from: buf, length: Int(needed))
                        }
                    }
                }
            }
        }
    }

    /// C 缓冲区 + 长度 → String（截掉可能含的结尾 null）。
    private static func string(from buf: [CChar], length: Int) -> String {
        let bytes = buf.prefix(length).prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
