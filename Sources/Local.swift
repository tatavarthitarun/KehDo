import Foundation

enum LocalError: LocalizedError {
    case speech(String), lowMemory, cleanup(String)
    var errorDescription: String? {
        switch self {
        case .speech(let m): return "Local speech model: \(m)"
        case .lowMemory: return "Not enough free memory for local cleanup."
        case .cleanup(let m): return "Local cleanup: \(m)"
        }
    }
}

/// On-device dictation: TinyASR turns speech into text, Gemma 4 (`Gemma.swift`) cleans it up.
/// Nothing is loaded until a dictation needs it, and both models leave memory after `idleMinutes`.
final class Local {
    static let idleMinutes = 5

    // MARK: speech-to-text

    private let queue = DispatchQueue(label: "kehdo.local-stt", qos: .userInitiated)
    // Touched only on `queue`.
    private var recognizers: [String: OpaquePointer] = [:]
    private var detector: OpaquePointer?
    private var unload: DispatchWorkItem?

    func transcribe(wav: Data) async throws -> Transcript {
        guard let ints = Recorder.samples(fromWav: wav) else { throw LocalError.speech("bad audio") }
        let hint = Settings.vocabularyWords.joined(separator: ", ")
        return try await withCheckedThrowingContinuation { c in
            queue.async { c.resume(with: Result { try self.recognize(ints, hint: hint) }) }
        }
    }

    private func recognize(_ ints: [Int16], hint: String) throws -> Transcript {
        defer { scheduleUnload() }
        let pcm = ints.map { Float($0) / 32768 }
        let stretches: [(range: Range<Int>, language: Transcript.Language)]
        switch Settings.language {
        case .hindi: stretches = [(0..<pcm.count, .hindi)]
        case .telugu: stretches = [(0..<pcm.count, .telugu)]
        case .auto: stretches = try languages(ints, pcm)
        }
        return Transcript(parts: try stretches.map { (try recognize(Array(pcm[$0.range]), $0.language, hint), $0.language) })
    }

    /// The Hindi and Telugu models also hear English, and write their own language in its own script. So none of that
    /// script means the speech was all English, which the English model hears better. Never start with the English
    /// model: it silently skips Hindi words (it lost about a quarter of the words in mixed recordings).
    private func recognize(_ pcm: [Float], _ language: Transcript.Language, _ hint: String) throws -> String {
        let script: ClosedRange<UInt32> = language == .telugu ? 0x0C00...0x0C7F : 0x0900...0x097F
        let mixed = try run(language == .telugu ? "te" : "hi", pcm, hint)
        guard !mixed.isEmpty else { return "" }
        if mixed.unicodeScalars.contains(where: { script.contains($0.value) }) { return Telugu.romanize(mixed) }
        let english = try run("en", pcm, hint)
        return english.isEmpty ? mixed : english
    }

    // MARK: language of each phrase

    /// Splits at pauses and decides Hindi or Telugu for each phrase. One short phrase says little, so changing language
    /// after a short breath has to be worth `switchCost`; after a clear stop it is free. `lean` makes up for the
    /// detector favouring Hindi. Tuned on joined recordings of one speaker, so expect to revisit these numbers.
    private func languages(_ ints: [Int16], _ pcm: [Float]) throws -> [(range: Range<Int>, language: Transcript.Language)] {
        let switchCost: Float = 1.5, clearStop = 0.9, lean: Float = 1, tooShort = 0.6
        let phrases = Recorder.phrases(ints)
        guard !phrases.isEmpty else { return [(0..<pcm.count, .hindi)] }
        // Best total so far when the current phrase is Telugu or Hindi, and the choices that led there.
        var telugu: (score: Float, path: [Bool]) = (0, []), hindi: (score: Float, path: [Bool]) = (0, [])
        for (i, p) in phrases.enumerated() {
            // A fragment like "haan" fits either language: no evidence, so it stays with the phrase before it.
            let evidence = p.speech < tooShort ? 0 : try teluguEvidence(Array(pcm[p.range])) * min(Float(p.speech), 2.5) + lean
            let cost = i == 0 || (p.pauseBefore >= clearStop && p.speech >= tooShort) ? 0 : switchCost
            let t = telugu.score >= hindi.score - cost ? telugu : (hindi.score - cost, hindi.path)
            let h = hindi.score >= telugu.score - cost ? hindi : (telugu.score - cost, telugu.path)
            telugu = (t.0 + evidence, t.1 + [true])
            hindi = (h.0, h.1 + [false])
        }
        let isTelugu = telugu.score > hindi.score ? telugu.path : hindi.path
        var out: [(range: Range<Int>, language: Transcript.Language)] = []
        for (p, t) in zip(phrases, isTelugu) {
            let language: Transcript.Language = t ? .telugu : .hindi
            if let last = out.last, last.language == language { out[out.count - 1].range = last.range.lowerBound..<p.range.upperBound }
            else { out.append((p.range, language)) }
        }
        return out
    }

    /// Above 0: sounds like Telugu. Below 0: like Hindi or English. Between -3 and 3.
    private func teluguEvidence(_ pcm: [Float]) throws -> Float {
        if detector == nil {
            let model = try Data(contentsOf: URL(fileURLWithPath: Self.path("tinylid.bin")))
            let vad = try Data(contentsOf: URL(fileURLWithPath: Self.path("vad.onnx")))
            detector = model.withUnsafeBytes { tinylid_load($0.bindMemory(to: UInt8.self).baseAddress, model.count) }
            guard detector != nil else { throw LocalError.speech("the language detector did not load") }
            _ = vad.withUnsafeBytes { tinylid_set_vad(detector, $0.bindMemory(to: UInt8.self).baseAddress, vad.count) }
        }
        var speech = [Float](repeating: 0, count: pcm.count)
        let n = tinylid_speech(detector, pcm, pcm.count, &speech)
        guard n >= 1600 else { return 0 }
        var p = [Float](repeating: 0, count: Int(tinylid_num_languages(detector)))
        guard tinylid_predict(detector, speech, Int(n), 16000, 0, &p) == 0 else { return 0 }
        // Close relatives count too: short Telugu often scores as Kannada or Tamil.
        func sum(_ codes: Set<String>) -> Float {
            p.indices.filter { codes.contains(String(cString: tinylid_language(detector, UInt32($0)))) }.reduce(0) { $0 + p[$1] }
        }
        let telugu = sum(["te", "kn", "ta", "ml"]), other = max(sum(["hi", "ur", "pa", "mr", "gu", "ne"]), sum(["en"]))
        return min(3, max(-3, log((telugu + 0.02) / (other + 0.02))))
    }

    // MARK: models

    private func run(_ lang: String, _ pcm: [Float], _ hint: String) throws -> String {
        let model = try recognizer(lang)
        var err = [CChar](repeating: 0, count: 512)
        guard let file = tinyasr_file_new(model, lang, 0, &err, err.count) else { throw LocalError.speech(String(cString: err)) }
        defer { tinyasr_file_free(file) }
        if !hint.isEmpty { tinyasr_file_set_context(file, hint, nil, nil, 0) }
        tinyasr_file_push(file, pcm, pcm.count)
        tinyasr_file_finish(file)
        struct Word: Decodable { let text: String }
        var words: [String] = []
        while let piece = tinyasr_file_next(file) {
            words += try JSONDecoder().decode([Word].self, from: Data(String(cString: piece).utf8)).map(\.text)
        }
        return words.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func recognizer(_ lang: String) throws -> OpaquePointer {
        if let r = recognizers[lang] { return r }
        var err = [CChar](repeating: 0, count: 512)
        guard let r = tinyasr_load_file(try Self.path("\(lang).tzf"), try Self.path("vad.onnx"), &err, err.count) else {
            throw LocalError.speech(String(cString: err))
        }
        tinyasr_set_threads(r, Self.threads)
        recognizers[lang] = r
        return r
    }

    private func scheduleUnload() {
        unload?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.recognizers.values.forEach { tinyasr_free($0) }
            self.recognizers = [:]
            tinylid_free(self.detector)
            self.detector = nil
        }
        unload = w
        queue.asyncAfter(deadline: .now() + .seconds(Self.idleMinutes * 60), execute: w)
    }

    /// Performance cores only: TinyASR's steps wait for the slowest thread.
    private static let threads: UInt32 = UInt32(max(1, sysctlInt("hw.perflevel0.physicalcpu") ?? 4))

    private static func path(_ name: String) throws -> String {
        guard let p = Bundle.main.path(forResource: name, ofType: nil, inDirectory: "tinyasr") else {
            throw LocalError.speech("\(name) is missing from the app")
        }
        return p
    }

    // MARK: cleanup

    static let cleanupModel = "gemma-4-e4b"
    /// The model's own 4.8 GB plus room for the apps already open.
    private static let bytesNeeded = 7e9
    /// Short pieces keep a small model accurate, and one bad piece costs little.
    static let pieceLength = 600

    /// Loads the cleanup model while the user is still talking; the first load takes a few seconds.
    func warmCleanup() {
        Task { if GemmaFiles.ready, await hasRoom() { await Gemma.shared.warm() } }
    }

    func cleanup(_ transcript: Transcript) async throws -> String {
        guard await hasRoom() else { throw LocalError.lowMemory }
        var out: [String] = [], failures = 0
        let pieces = transcript.parts.flatMap { part in Self.pieces(part.text, max: Self.pieceLength).map { ($0, part.language) } }
        for (piece, language) in pieces {
            do {
                let text = try await Gemma.shared.clean(piece, language)
                // A small model sometimes answers the transcript instead of cleaning it. Cleanup never makes text much longer.
                guard !text.isEmpty, text.count <= piece.count * 2 + 40 else { throw LocalError.cleanup("unusable answer") }
                out.append(text)
            } catch {
                // One bad piece of a long dictation stays raw; the rest is still cleaned.
                failures += 1
                if failures == pieces.count { throw error }
                out.append(piece)
            }
        }
        return out.joined(separator: " ")
    }

    /// True when the model is already in memory or fits without pushing other apps into swap.
    private func hasRoom() async -> Bool {
        if await Gemma.shared.isLoaded { return true }
        if UserDefaults.standard.bool(forKey: "debugLowMemory") { return false }
        // The same "free percentage" that the memory_pressure tool prints.
        guard let percent = Self.sysctlInt("kern.memorystatus_level") else { return true }
        return Double(percent) / 100 * Double(ProcessInfo.processInfo.physicalMemory) >= Self.bytesNeeded
    }

    private static func sysctlInt(_ name: String) -> Int? {
        var v: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname(name, &v, &size, nil, 0) == 0 ? Int(v) : nil
    }

    /// Splits long text at sentence ends (or spaces) so each piece fits the model's context.
    static func pieces(_ text: String, max: Int) -> [String] {
        var out: [String] = [], rest = Substring(text)
        while rest.count > max {
            let head = rest.prefix(max)
            let sentence = head.lastIndex { ".?!।".contains($0) }.map { head.index(after: $0) }
            let cut = [sentence, head.lastIndex(of: " ")].compactMap { $0 }
                .first { head.distance(from: head.startIndex, to: $0) > max / 2 } ?? head.endIndex
            out.append(rest[..<cut].trimmingCharacters(in: .whitespaces))
            rest = rest[cut...]
        }
        let last = rest.trimmingCharacters(in: .whitespaces)
        return last.isEmpty ? out : out + [last]
    }
}

/// `KehDo --local-eval a.wav b.wav`: runs Local mode on files and prints one JSON line each, for harness/run.py.
/// Any setting can be overridden for the run, e.g. `-language telugu`.
enum LocalEval {
    static func runIfAsked() {
        let args = CommandLine.arguments
        guard args.count > 2, args[1] == "--local-eval" else { return }
        let local = Local()
        Task {
            for path in args.dropFirst(2) where path.hasSuffix(".wav") {
                var line: [String: Any] = ["file": path]
                do {
                    let t0 = Date()
                    let raw = try await local.transcribe(wav: Data(contentsOf: URL(fileURLWithPath: path)))
                    let t1 = Date()
                    line["raw"] = raw.text
                    if raw.parts.count > 1 { line["languages"] = raw.parts.map { "\($0.language)" } }
                    line["stt_ms"] = t1.timeIntervalSince(t0) * 1000
                    line["text"] = raw.text.isEmpty ? "" : try await local.cleanup(raw)
                    line["cleanup_ms"] = Date().timeIntervalSince(t1) * 1000
                } catch { line["error"] = error.localizedDescription }
                print(String(decoding: try! JSONSerialization.data(withJSONObject: line), as: UTF8.self))
            }
            exit(0)
        }
        dispatchMain()
    }
}
