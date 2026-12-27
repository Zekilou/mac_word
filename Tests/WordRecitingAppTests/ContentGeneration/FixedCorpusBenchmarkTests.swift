import XCTest
import Foundation
import CryptoKit
import Darwin
@testable import WordRecitingCore

// Real, opt-in evaluation of the same LocalLLMGenerator used by the app.
// Corpus and every DB are independent of AppSettings, the user's model catalog and vocabulary.
final class FixedCorpusBenchmarkTests: XCTestCase {
    private let fixtureURL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("scripts/benchmark-context/corpus-v1.json")

    func testFixedCorpusContract() throws {
        let corpus = try loadCorpus()
        XCTAssertEqual(corpus.schemaVersion, 1)
        XCTAssertEqual(corpus.groups.count, 12)
        XCTAssertEqual(Set(corpus.groups.map(\.id)).count, 12)
        XCTAssertEqual(corpus.supplemental.count, 1)
        XCTAssertGreaterThan(corpus.supplemental[0].sourceText.split(separator: " ").count, 400)
        for category in ["common", "rare", "polysemous", "multiword"] {
            XCTAssertEqual(corpus.groups.filter { $0.category == category }.count, 3)
        }
        for group in corpus.groups {
            XCTAssertEqual(group.targets.count, 3)
            XCTAssertEqual(Set(group.targets.map(\.id)).count, 3)
            XCTAssertEqual(Set(group.targets.map(\.surface)).count, 3)
            XCTAssertFalse(group.sourceText.isEmpty)
            XCTAssertGreaterThanOrEqual(group.requiredFacts.count, 4)
            XCTAssertTrue(group.targets.allSatisfy { $0.forms.contains($0.surface) && !$0.sense.isEmpty })
        }
    }

    func testRunFixedCorpusAgainstExplicitLocalEngine() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["RUN_WIC_CONTEXT_BENCHMARK"] == "1",
                         "Explicit local benchmark only; see scripts/benchmark-context/README.md")
        let config = try BenchConfig(env)
        let corpus = try loadCorpus()
        let data = try Data(contentsOf: fixtureURL)
        let coreCases = corpus.groups.flatMap { group in
            [BenchCase(group: group, mode: .generate), BenchCase(group: group, mode: .rewrite)]
        }
        let expanded = coreCases + corpus.supplemental.map { BenchCase(group: $0, mode: .rewrite) }
        let cases = (config.coreOnly ? coreCases : expanded).filter {
            config.caseIDs == nil || config.caseIDs!.contains($0.id)
        }
        guard !cases.isEmpty, config.caseIDs == nil || Set(cases.map(\.id)) == config.caseIDs! else {
            throw BenchError.invalid("WIC_BENCH_CASES must be all or exact comma-separated fixture IDs")
        }
        // Probe only a user-selected existing local engine/model; no discovery of personal app data.
        let engine = try await makeClient(config)
        let runID = UUID().uuidString.lowercased()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let header = BenchHeader(type: "run", schemaVersion: 1, runID: runID,
                                 revision: config.revision, profile: config.profile, pipeline: "wic-native-pipeline", engine: config.engine,
                                 model: config.modelLabel, modelDigest: engine.digest,
                                 corpusSHA256: SHA256.hash(data: data).hexString,
                                 pipelineContextWindow: config.contextWindow,
                                 engineContextWindow: config.engine == "gguf" ? config.contextWindow : nil,
                                 maxOutputTokens: config.outputTokens, temperature: config.temperature,
                                 verification: config.verification.rawValue, thinking: config.thinking,
                                 threads: config.engine == "gguf" ? config.threads : nil,
                                 repeats: config.repeats, caseIDs: cases.map(\.id),
                                 os: ProcessInfo.processInfo.operatingSystemVersionString,
                                 physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
                                 embeddingProvider: "none")
        // Refuse overwrite and publish a durable header before running; partial runs are distinguishable.
        let out = URL(fileURLWithPath: config.output)
        var line = try encoder.encode(header)
        line.append(0x0a)
        try line.write(to: out, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: out)
        defer { try? handle.close() }
        try handle.seekToEnd()
        for repeatIndex in 0..<config.repeats {
            // Alternate order to reduce systematic warm-cache/order bias; record order for audit.
            let ordered = repeatIndex % 2 == 0 ? cases : Array(cases.reversed())
            for item in ordered {
                let result = try await execute(item, repeatIndex: repeatIndex, runID: runID,
                                               config: config, backend: engine.client)
                var record = try encoder.encode(result)
                record.append(0x0a)
                try handle.write(contentsOf: record)
                print("WIC benchmark \(item.id) #\(repeatIndex): \(result.terminal)")
            }
        }
        // No claim of model quality from XCTest passing; failed model cases are explicit records.
    }

    private func loadCorpus() throws -> BenchCorpus {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(BenchCorpus.self, from: Data(contentsOf: fixtureURL))
    }

    private func execute(_ item: BenchCase, repeatIndex: Int, runID: String,
                         config: BenchConfig, backend: any LLMClient) async throws -> BenchResult {
        let db = try AppDatabase.inMemory()
        let world = World(database: db)
        var lemmaMap: [EntityID: String] = [:]
        var ids: [EntityID] = []
        for target in item.group.targets {
            try world.run(LemmaSystem(), context: .ensure(LemmaInput(
                textA: target.surface, textB: target.sense, source: "fixed-benchmark",
                definition: target.sense)))
            let id = try XCTUnwrap(world.graph.findLemmaId(byTextA: WordNormalizer.surfaceKey(target.surface)))
            guard lemmaMap[id] == nil else { throw BenchError.invalid("fixture target identities collided") }
            lemmaMap[id] = target.id
            ids.append(id)
        }
        let telemetry = BenchTelemetry()
        let generator = LocalLLMGenerator(
            client: MeasuredLLM(base: backend, telemetry: telemetry),
            temperature: config.temperature, contextWindow: config.contextWindow,
            outputTokenLimit: config.outputTokens, onProgress: { event in
                if case .token(let text) = event, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    telemetry.visible()
                }
            }, isThinking: config.thinking, embeddingProvider: nil)
        let constraints = GenerationConstraints(maxWords: item.group.maxWords, language: "en",
                                                preserveTone: true, embeddingVerification: config.verification,
                                                topic: item.mode == .generate ? item.group.topic : nil)
        let begin = DispatchTime.now().uptimeNanoseconds
        var terminal = "completed"
        var errorKind: String?
        var article: GeneratedArticle?
        do {
            article = try await generator.generate(
                mode: item.mode, sourceText: item.mode == .rewrite ? item.group.sourceText : nil,
                targetLemmas: ids, constraints: constraints, graph: world.graph)
            if article?.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                terminal = "failed"
                errorKind = "emptyFinalBody"
                article = nil
            }
        } catch {
            terminal = error is CancellationError ? "cancelled" : "failed"
            // Do not output underlying error body/URL/path; synthetic cases still need sanitized diagnostics.
            if let known = error as? LLMClientError {
                switch known {
                case .emptyResponse: errorKind = "emptyResponse"
                case .incompleteResponse: errorKind = "incompleteResponse"
                case .contextBudget: errorKind = "contextBudget"
                case .thinkingOnly: errorKind = "thinkingOnly"
                case .httpStatus(let code, _): errorKind = "httpStatus_\(code)"
                case .invalidURL: errorKind = "invalidURL"
                case .connection: errorKind = "connection"
                case .decoding: errorKind = "decoding"
                }
            } else {
                errorKind = String(describing: type(of: error))
            }
        }
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - begin) / 1_000_000
        let snapshot = telemetry.snapshot()
        let first = snapshot.firstVisibleNs.flatMap { $0 >= begin ? Double($0 - begin) / 1_000_000 : nil }
        let chars = Array(article?.body ?? "")
        func wordCharacter(_ c: Character) -> Bool {
            c.isLetter || c.isNumber || c == "_" || c == "-" || c == "'" || c == "’"
        }
        let spans = (article?.spans ?? []).map { span -> BenchSpan in
            let valid = span.start >= 0 && span.end > span.start && span.end <= chars.count
            let boundary = valid &&
                (span.start == 0 || !wordCharacter(chars[span.start - 1])) &&
                (span.end == chars.count || !wordCharacter(chars[span.end]))
            return BenchSpan(start: span.start, end: span.end, isTarget: span.isTarget,
                             targetID: span.lemmaId.flatMap { lemmaMap[$0] },
                             declaredSurface: span.surfaceForm, rangeValid: valid, boundaryValid: boundary,
                             actualSurface: valid ? String(chars[span.start..<span.end]) : nil)
        }
        var usage = rusage()
        let peak = getrusage(RUSAGE_SELF, &usage) == 0 ? Int64(usage.ru_maxrss) : nil
        return BenchResult(type: "case", runID: runID, caseID: item.id, repeatIndex: repeatIndex,
                           terminal: terminal, errorKind: errorKind, body: article?.body,
                           strategy: article?.strategy?.mode.rawValue, spans: spans,
                           skipped: (article?.skippedWords ?? []).map { BenchSkip(word: $0.word, reason: $0.reason) },
                           elapsedMs: elapsed, firstVisibleMs: first, processHighWaterRSSBytes: peak,
                           calls: snapshot.calls)
    }

    private func makeClient(_ config: BenchConfig) async throws -> (client: any LLMClient, digest: String) {
        if config.engine == "gguf" {
            guard let path = config.modelPath, path.hasPrefix("/"), path.lowercased().hasSuffix(".gguf") else {
                throw BenchError.invalid("GGUF mode requires an explicit absolute .gguf path")
            }
            let url = URL(fileURLWithPath: path)
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while let data = try handle.read(upToCount: 1_048_576), !data.isEmpty { hash.update(data: data) }
            return (LlamaCPPClient(modelPath: path, nCtx: UInt32(config.contextWindow), nThreads: config.threads),
                    hash.finalize().hexString)
        }
        // Refuse arbitrary remote URLs or credentials. Existing loopback service only; never launch/pull.
        let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
        var request = URLRequest(url: URL(string: "http://127.0.0.1:11434/api/tags")!)
        request.timeoutInterval = 3
        let data: Data
        let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw XCTSkip("Existing loopback Ollama unavailable; no model was started or downloaded.") }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw XCTSkip("Loopback Ollama model catalog unavailable")
        }
        struct Catalog: Decodable {
            struct Entry: Decodable { let name: String; let digest: String }
            let models: [Entry]
        }
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: data),
              let entry = catalog.models.first(where: { $0.name == config.modelLabel }),
              !entry.digest.isEmpty else {
            throw XCTSkip("Explicit Ollama model is not in installed catalog; refusing to pull it.")
        }
        return (OpenAICompatibleClient(baseURL: "http://127.0.0.1:11434/v1", apiKey: nil,
                                       model: entry.name, isThinking: config.thinking, session: session),
                entry.digest)
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private extension Digest {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

private enum BenchError: Error {
    case invalid(String)
}

private struct BenchConfig {
    let engine, modelLabel, revision, profile, output: String
    let modelPath: String?
    let contextWindow, outputTokens, repeats: Int
    let threads: Int32
    let temperature: Double
    let verification: EmbeddingVerification
    let thinking: Bool
    let caseIDs: Set<String>?
    let coreOnly: Bool
    init(_ env: [String: String]) throws {
        func required(_ key: String) throws -> String {
            guard let value = env[key], !value.isEmpty else { throw BenchError.invalid("missing " + key) }
            return value
        }
        func integer(_ key: String, _ fallback: Int, _ range: ClosedRange<Int>) throws -> Int {
            guard let value = Int(env[key] ?? String(fallback)), range.contains(value) else {
                throw BenchError.invalid("invalid " + key)
            }
            return value
        }
        engine = try required("WIC_BENCH_ENGINE")
        guard ["gguf","ollama"].contains(engine) else { throw BenchError.invalid("local gguf or ollama only") }
        modelLabel = try required("WIC_BENCH_MODEL")
        revision = try required("WIC_BENCH_REVISION")
        profile = try required("WIC_BENCH_PROFILE")
        output = try required("WIC_BENCH_OUTPUT")
        guard output.hasPrefix("/"), revision.range(of: "^[a-fA-F0-9]{40}$", options: .regularExpression) != nil,
              modelLabel.range(of: "^[a-zA-Z0-9._:-]{1,120}$", options: .regularExpression) != nil,
              profile.range(of: "^[a-zA-Z0-9._-]{1,64}$", options: .regularExpression) != nil else {
            throw BenchError.invalid("Use non-secret labels, exact git SHA, absolute report output path")
        }
        modelPath = env["WIC_BENCH_GGUF"]
        contextWindow = try integer("WIC_BENCH_CONTEXT", 2048, 1024...16384)
        outputTokens = try integer("WIC_BENCH_OUTPUT_TOKENS", 400, 128...8192)
        guard outputTokens <= contextWindow * 3 / 4 else { throw BenchError.invalid("output budget exceeds pipeline cap") }
        repeats = try integer("WIC_BENCH_REPEATS", 1, 1...5)
        threads = Int32(try integer("WIC_BENCH_THREADS", 4, 1...32))
        guard let t = Double(env["WIC_BENCH_TEMPERATURE"] ?? "0.2"), t.isFinite, (0...1.5).contains(t),
              let v = EmbeddingVerification(rawValue: env["WIC_BENCH_VERIFICATION"] ?? "standard") else {
            throw BenchError.invalid("invalid temperature or verification")
        }
        temperature = t
        verification = v
        thinking = env["WIC_BENCH_THINKING"] == "1"
        let selected = try required("WIC_BENCH_CASES")
        coreOnly = selected == "core"
        caseIDs = selected == "all" || coreOnly ? nil : Set(selected.split(separator: ",").map(String.init))
    }
}

private struct BenchCorpus: Decodable {
    let schemaVersion: Int
    let groups: [BenchGroup]
    let supplemental: [BenchGroup]
}
private struct BenchGroup: Decodable {
    let id, category, topic, sourceText: String
    let targets: [BenchTarget]
    let requiredFacts: [String]
    let maxWords: Int
}
private struct BenchTarget: Decodable { let id, surface, sense: String; let forms: [String] }
private struct BenchCase {
    let group: BenchGroup
    let mode: GenerationMode
    var id: String { group.id + "/" + mode.rawValue }
}
private struct BenchHeader: Encodable {
    let type: String
    let schemaVersion: Int
    let runID, revision, profile, pipeline, engine, model, modelDigest, corpusSHA256: String
    let pipelineContextWindow: Int
    let engineContextWindow: Int?
    let maxOutputTokens: Int
    let temperature: Double
    let verification: String
    let thinking: Bool
    let threads: Int32?
    let repeats: Int
    let caseIDs: [String]
    let os: String
    let physicalMemoryBytes: UInt64
    let embeddingProvider: String
}
private struct BenchResult: Encodable {
    let type, runID, caseID: String
    let repeatIndex: Int
    let terminal: String
    let errorKind, body, strategy: String?
    let spans: [BenchSpan]
    let skipped: [BenchSkip]
    let elapsedMs: Double
    let firstVisibleMs: Double?
    let processHighWaterRSSBytes: Int64?
    let calls: [BenchCall]
}
private struct BenchSpan: Encodable {
    let start, end: Int
    let isTarget: Bool
    let targetID: String?
    let declaredSurface: String
    let rangeValid, boundaryValid: Bool
    let actualSurface: String?
}
private struct BenchSkip: Encodable { let word, reason: String }
private struct BenchCall: Encodable {
    let kind: String
    let promptCharacters, requestedOutputTokens: Int
    let elapsedMs: Double
    let succeeded: Bool
}
private final class BenchTelemetry: @unchecked Sendable {
    private let lock = NSLock()
    private var firstVisibleNs: UInt64?
    private var calls: [BenchCall] = []
    func visible() {
        lock.lock(); defer { lock.unlock() }
        if firstVisibleNs == nil { firstVisibleNs = DispatchTime.now().uptimeNanoseconds }
    }
    func record(_ call: BenchCall) {
        lock.lock(); defer { lock.unlock() }
        calls.append(call)
    }
    func snapshot() -> (firstVisibleNs: UInt64?, calls: [BenchCall]) {
        lock.lock(); defer { lock.unlock() }
        return (firstVisibleNs, calls)
    }
}
private struct MeasuredLLM: LLMClient {
    static let identifier = "fixed-benchmark-wrapper"
    let base: any LLMClient
    let telemetry: BenchTelemetry
    func complete(prompt: String, maxTokens: Int, temperature: Double) async throws -> String {
        try await measured("complete", prompt, maxTokens) {
            try await base.complete(prompt: prompt, maxTokens: maxTokens, temperature: temperature)
        }
    }
    func stream(prompt: String, maxTokens: Int, temperature: Double,
                onToken: @escaping @Sendable (String) -> Void) async throws -> String {
        try await measured("stream", prompt, maxTokens) {
            try await base.stream(prompt: prompt, maxTokens: maxTokens, temperature: temperature, onToken: onToken)
        }
    }
    private func measured(_ kind: String, _ prompt: String, _ maxTokens: Int,
                          _ operation: () async throws -> String) async throws -> String {
        let start = DispatchTime.now().uptimeNanoseconds
        var succeeded = false
        defer {
            telemetry.record(BenchCall(kind: kind, promptCharacters: prompt.count,
                                       requestedOutputTokens: maxTokens,
                                       elapsedMs: Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000,
                                       succeeded: succeeded))
        }
        let result = try await operation()
        succeeded = true
        return result
    }
}
