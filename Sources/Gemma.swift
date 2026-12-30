import CryptoKit
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Tokenizers

/// The on-device cleanup model: Gemma 4 E4B (QAT, 4-bit) running on the GPU through MLX, inside this app.
/// It takes about 4.8 GB, loads on first use and is freed after `Local.idleMinutes`.
actor Gemma {
    static let shared = Gemma()

    /// Instructions the model has already read, so each dictation only pays for its own words.
    private struct Instructions: @unchecked Sendable {  // the cache is only copied, never changed, once made
        let system: String
        let tokens: [Int]
        let cache: [any KVCache]
    }

    private var loading: Task<ModelContainer, Error>?
    private var instructions: [Transcript.Language: Instructions] = [:]
    private var running = 0
    private var unload: Task<Void, Never>?

    var isLoaded: Bool { loading != nil }

    func warm() async {
        begin()
        defer { end() }
        _ = try? await prepare(Settings.language == .telugu ? .telugu : .hindi)
    }

    func clean(_ transcript: String, _ language: Transcript.Language) async throws -> String {
        begin()
        defer { end() }
        let (model, known) = try await prepare(language)
        let messages = Self.messages(known.system, language, transcript)
        return try await model.perform { context in
            let tokens = try Self.tokens(messages, context)
            // The shared start always matches; read everything again if it ever does not.
            let reuse = tokens.count > known.tokens.count && tokens.starts(with: known.tokens)
            let input = LMInput(tokens: MLXArray(reuse ? Array(tokens[known.tokens.count...]) : tokens))
            let cache = reuse ? known.cache.map { $0.copy() } : try context.model.newCache(parameters: nil)
            var text = "", finished = false
            for await part in try generate(input: input, cache: cache, parameters: Self.parameters(maxTokens: 700), context: context) {
                if let chunk = part.chunk { text += chunk }
                if case .info(let info) = part, case .stop = info.stopReason { finished = true }
            }
            guard finished else { throw LocalError.cleanup("answer was cut off") }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    // MARK: memory

    private func begin() {
        running += 1
        unload?.cancel()
    }

    private func end() {
        running -= 1
        guard running == 0 else { return }
        unload = Task {
            try? await Task.sleep(for: .seconds(Local.idleMinutes * 60))
            guard !Task.isCancelled, running == 0 else { return }
            loading = nil
            instructions = [:]
            Memory.clearCache()
        }
    }

    private func prepare(_ language: Transcript.Language) async throws -> (ModelContainer, Instructions) {
        // One shared task, so a key press that warms the model and the dictation itself never load it twice.
        let task = loading ?? Task { try await Self.load() }
        loading = task
        let model: ModelContainer
        do { model = try await task.value } catch {
            loading = nil
            throw error
        }
        let system = Prompts.system(language)
        if let known = instructions[language], known.system == system { return (model, known) }
        // Whatever two different transcripts have in common is the fixed part of the prompt.
        let one = Self.messages(system, language, "A"), other = Self.messages(system, language, "zq")
        let known = try await model.perform { context in
            let fixed = zip(try Self.tokens(one, context), try Self.tokens(other, context)).prefix { $0 == $1 }.map(\.0)
            let cache = try context.model.newCache(parameters: nil)
            _ = try TokenIterator(input: LMInput(tokens: MLXArray(fixed)), model: context.model, cache: cache, parameters: Self.parameters(maxTokens: 1))
            eval(cache)
            return Instructions(system: system, tokens: fixed, cache: cache)
        }
        instructions[language] = known
        return (model, known)
    }

    private static func load() async throws -> ModelContainer {
        guard GemmaFiles.ready else { throw LocalError.cleanup("the model is not downloaded") }
        Memory.cacheLimit = 64 << 20  // MLX otherwise keeps freed buffers for itself
        return try await LLMModelFactory.shared.loadContainer(from: GemmaFiles.folder, using: LocalTokenizer())
    }

    // MARK: prompt

    private static func parameters(maxTokens: Int) -> GenerateParameters { GenerateParameters(maxTokens: maxTokens, temperature: 0) }

    private static func messages(_ system: String, _ language: Transcript.Language, _ transcript: String) -> [[String: any Sendable]] {
        func user(_ t: String) -> [String: any Sendable] { ["role": "user", "content": "<transcript>\n\(t)\n</transcript>"] }
        let examples = Prompts.localExamples(language).flatMap { [user($0.said), ["role": "assistant", "content": $0.clean]] }
        return [["role": "system", "content": system]] + examples + [user(transcript)]
    }

    private static func tokens(_ messages: [[String: any Sendable]], _ context: ModelContext) throws -> [Int] {
        try context.tokenizer.applyChatTemplate(messages: messages, tools: nil, additionalContext: ["enable_thinking": false])
    }
}

/// Connects Hugging Face's tokenizer to MLX.
private struct LocalTokenizer: TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        Adapter(base: try await AutoTokenizer.from(modelFolder: directory))
    }

    private struct Adapter: MLXLMCommon.Tokenizer {
        let base: any Tokenizers.Tokenizer
        func encode(text: String, addSpecialTokens: Bool) -> [Int] { base.encode(text: text, addSpecialTokens: addSpecialTokens) }
        func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String { base.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens) }
        func convertTokenToId(_ token: String) -> Int? { base.convertTokenToId(token) }
        func convertIdToToken(_ id: Int) -> String? { base.convertIdToToken(id) }
        var bosToken: String? { base.bosToken }
        var eosToken: String? { base.eosToken }
        var unknownToken: String? { base.unknownToken }
        func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                               additionalContext: [String: any Sendable]?) throws -> [Int] {
            try base.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        }
    }
}

/// The model files: pinned to one revision, checked after download, kept in Application Support.
enum GemmaFiles {
    private static let source = "https://huggingface.co/mlx-community/unsloth-gemma-4-E4B-it-qat-oQ4/resolve/eaa5413e7ee2ce04f6e9544c06b420b365b0bfce/"
    private static let files: [(name: String, bytes: Int64, sha256: String?)] = [
        ("config.json", 31139, nil),
        ("generation_config.json", 203, nil),
        ("chat_template.jinja", 16804, nil),
        ("tokenizer_config.json", 2742, nil),
        ("tokenizer.json", 32_169_626, "cc8d3a0ce36466ccc1278bf987df5f71db1719b9ca6b4118264f45cb627bfe0f"),
        ("model.safetensors.index.json", 271419, nil),
        ("model-00002-of-00002.safetensors", 334_813_346, "faca610bbaffcdd442ebac1bfbfbfa924034099cc51dbd20bf4368b6e25c6cbf"),
        ("model-00001-of-00002.safetensors", 5_009_987_483, "c4bf6bd02244f31e1be953068b46c78e88ad5fc29f5bf18a9bafbcd74b414ac9"),
    ]
    static let totalBytes = files.reduce(0) { $0 + $1.bytes }

    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("KehDo/models/gemma-4-e4b-qat-4bit")

    /// A file only gets its final name after its check passes, so the right size means a good file.
    private static func has(_ f: (name: String, bytes: Int64, sha256: String?)) -> Bool {
        let a = try? FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent(f.name).path)
        return (a?[.size] as? NSNumber)?.int64Value == f.bytes
    }
    static var ready: Bool { files.allSatisfy(has) }

    static func delete() { try? FileManager.default.removeItem(at: folder) }

    /// Fetches the missing files. `progress` gets 0...1 on any thread.
    static func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var done: Int64 = 0
        for f in files {
            defer { done += f.bytes }
            if has(f) { continue }
            let before = done
            let watcher = Watcher { progress(Double(before + $0) / Double(totalBytes)) }
            let (temp, response) = try await URLSession.shared.download(from: URL(string: source + f.name)!, delegate: watcher)
            defer { try? FileManager.default.removeItem(at: temp) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init) == f.bytes,
                  try f.sha256 == nil || sha256(temp) == f.sha256 else { throw LocalError.cleanup("\(f.name) did not download correctly") }
            let target = folder.appendingPathComponent(f.name)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: temp, to: target)
        }
    }

    private static func sha256(_ url: URL) throws -> String {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try autoreleasepool(invoking: { try file.read(upToCount: 8 << 20) }), !chunk.isEmpty { hash.update(data: chunk) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The async download call reports progress only through its task.
    private final class Watcher: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let onBytes: @Sendable (Int64) -> Void
        private var observation: NSKeyValueObservation?
        init(_ onBytes: @escaping @Sendable (Int64) -> Void) { self.onBytes = onBytes }
        func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
            observation = task.observe(\.countOfBytesReceived) { [onBytes] t, _ in onBytes(t.countOfBytesReceived) }
        }
    }
}

/// Download state for the Settings window; lives on after the window closes.
@MainActor
final class GemmaDownload: ObservableObject {
    static let shared = GemmaDownload()
    @Published var ready = GemmaFiles.ready
    @Published var fraction: Double?
    @Published var error: String?
    private var task: Task<Void, Never>?

    func start() {
        guard task == nil else { return }
        error = nil
        fraction = 0
        task = Task {
            do {
                try await GemmaFiles.download { f in
                    Task { @MainActor in if self.task != nil, f - (self.fraction ?? 0) > 0.002 { self.fraction = f } }
                }
            } catch is CancellationError {} catch let e as URLError where e.code == .cancelled {} catch { self.error = error.localizedDescription }
            task = nil
            fraction = nil
            ready = GemmaFiles.ready
        }
    }
    func cancel() { task?.cancel() }
    func delete() { GemmaFiles.delete(); ready = false }
}
