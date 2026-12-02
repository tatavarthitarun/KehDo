import Foundation
import AVFoundation

/// Reads text with Gemini TTS: streamed 24 kHz PCM played through AVAudioEngine as it arrives.
/// The free tier allows only ~10 requests a day per model, so one reading is one request up to ~2,500
/// characters; longer text is split on sentence boundaries and later chunks are fetched while earlier ones play.
/// Model chain: each free model has its own daily limit (10 requests), so a used-up model is skipped until
/// Google's reset time and the next one answers: 3.8 Flash → 3.8 Flash-Lite (Kore) → 3.1 Flash → 2.5 Flash.
final class GeminiSpeech {
    enum Failure: Error { case rateLimited(TimeInterval), http(Int), noAudio, allLimited }

    /// Model and fixed voice (nil = the voice chosen in Settings).
    static let chain: [(model: String, voice: String?)] = [
        ("gemini-3.8-flash-tts", nil),
        ("gemini-3.8-flash-lite-tts", "Kore"),
        ("gemini-3.1-flash-tts-preview", nil),
        ("gemini-2.5-flash-preview-tts", nil),
    ]
    static let voices = ["Puck", "Kore", "Charon", "Fenrir", "Aoede", "Leda", "Orus", "Zephyr", "Achird", "Sulafat",
                         "Callirrhoe", "Autonoe", "Enceladus", "Iapetus", "Umbriel", "Algieba", "Despina", "Erinome",
                         "Algenib", "Rasalgethi", "Laomedeia", "Achernar", "Alnilam", "Schedar", "Gacrux",
                         "Pulcherrima", "Zubenelgenubi", "Vindemiatrix", "Sadachbia", "Sadaltager"]
    // No style prompt: these TTS models read any instruction aloud, and they reject systemInstruction.

    /// Model → when it may be tried again (from Google's retryDelay after a 429).
    private static var blockedUntil: [String: Date] = [:]
    /// False when every model is waiting for its daily reset, so the caller can go straight to the offline voice.
    static var anyAvailable: Bool { chain.contains { (blockedUntil[$0.model] ?? .distantPast) < Date() } }

    var onStart: (() -> Void)?
    var onFinish: (() -> Void)?
    /// Gemini could not continue; the text that was not read yet goes to the offline voice.
    var onFallback: ((String, Error) -> Void)?
    private(set) var modelUsed: String?
    private(set) var firstAudioMs: Int?

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let pitch = AVAudioUnitTimePitch()
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
    private var task: Task<Void, Never>?
    private var pending = 0
    private var fetching = false
    private var started = false
    private var generation = 0

    var isActive: Bool { fetching || pending > 0 }

    init() {
        engine.attach(player)
        engine.attach(pitch)
        engine.connect(player, to: pitch, format: format)
        engine.connect(pitch, to: engine.mainMixerNode, format: format)
    }

    func speak(_ text: String, key: String) {
        stop()
        generation += 1
        let gen = generation
        started = false
        modelUsed = nil
        firstAudioMs = nil
        fetching = true
        pitch.rate = max(0.5, min(2, Settings.speechRate / 0.5))
        do { try engine.start() } catch {
            fetching = false
            onFallback?(text, error)
            return
        }
        player.play()
        let chunks = Self.chunks(text)
        let t0 = Date()
        task = Task { [weak self] in
            for (i, chunk) in chunks.enumerated() {
                guard let self, !Task.isCancelled else { return }
                do {
                    try await self.fetch(chunk, key: key, gen: gen, t0: t0)
                } catch {
                    if Task.isCancelled { return }
                    let rest = chunks[i...].joined(separator: " ")
                    await MainActor.run {
                        guard self.generation == gen else { return }
                        self.generation += 1 // ignore callbacks from buffers dropped by stop()
                        self.fetching = false
                        self.player.stop()
                        self.pending = 0
                        self.onFallback?(rest, error)
                    }
                    return
                }
            }
            await MainActor.run {
                guard let self, self.generation == gen else { return }
                self.fetching = false
                self.finishIfDone()
            }
        }
    }

    func stop() {
        generation += 1
        task?.cancel()
        task = nil
        let wasActive = isActive
        fetching = false
        pending = 0
        player.stop()
        if engine.isRunning { engine.stop() }
        if wasActive { onFinish?() }
    }

    // MARK: network

    private func fetch(_ text: String, key: String, gen: Int, t0: Date) async throws {
        for (model, fixedVoice) in Self.chain where (Self.blockedUntil[model] ?? .distantPast) < Date() {
            do {
                try await stream(text, model: model, voice: fixedVoice ?? Settings.geminiVoice, key: key, gen: gen, t0: t0)
                modelUsed = model
                return
            } catch Failure.rateLimited(let wait) {
                Self.blockedUntil[model] = Date().addingTimeInterval(wait)
            } catch Failure.http(404) {
                Self.blockedUntil[model] = Date().addingTimeInterval(86400) // model retired
            }
        }
        throw Failure.allLimited
    }

    private func stream(_ text: String, model: String, voice: String, key: String, gen: Int, t0: Date) async throws {
        var req = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):streamGenerateContent?alt=sse")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 10 // a stalled request falls back instead of hanging silently
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        let body: [String: Any] = [
            "contents": [["parts": [["text": text]]]],
            "generationConfig": ["responseModalities": ["AUDIO"],
                                 "speechConfig": ["voiceConfig": ["prebuiltVoiceConfig": ["voiceName": voice]]]],
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 429 {
            // Body carries "retryDelay": "49251s" for a daily limit; default to an hour.
            var body = ""
            for try await line in bytes.lines { body += line; if body.count > 8000 { break } }
            var wait: TimeInterval = 3600
            if let r = body.range(of: #""retryDelay":\s*"(\d+)"#, options: .regularExpression),
               let n = Double(body[r].filter(\.isNumber)) { wait = n + 30 }
            throw Failure.rateLimited(wait)
        }
        guard code == 200 else { throw Failure.http(code) }
        var gotAudio = false
        for try await line in bytes.lines {
            if Task.isCancelled { return }
            guard line.hasPrefix("data:"),
                  let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any],
                  let cands = json["candidates"] as? [[String: Any]],
                  let parts = (cands.first?["content"] as? [String: Any])?["parts"] as? [[String: Any]] else { continue }
            for p in parts {
                guard let inline = p["inlineData"] as? [String: Any], let b64 = inline["data"] as? String,
                      let pcm = Data(base64Encoded: b64), let buf = makeBuffer(pcm) else { continue }
                gotAudio = true
                await MainActor.run { self.schedule(buf, gen: gen, t0: t0) }
            }
        }
        if !gotAudio { throw Failure.noAudio }
    }

    // MARK: playback

    /// 16-bit little-endian mono PCM → Float32 buffer.
    private func makeBuffer(_ pcm: Data) -> AVAudioPCMBuffer? {
        let frames = pcm.count / 2
        guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        buf.frameLength = AVAudioFrameCount(frames)
        let out = buf.floatChannelData![0]
        pcm.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        return buf
    }

    private func schedule(_ buf: AVAudioPCMBuffer, gen: Int, t0: Date) {
        guard generation == gen else { return }
        if !started {
            started = true
            firstAudioMs = Int(Date().timeIntervalSince(t0) * 1000)
            onStart?()
        }
        pending += 1
        player.scheduleBuffer(buf, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.generation == gen else { return }
                self.pending -= 1
                self.finishIfDone()
            }
        }
    }

    private func finishIfDone() {
        guard !fetching, pending <= 0 else { return }
        pending = 0
        generation += 1
        player.stop()
        if engine.isRunning { engine.stop() }
        onFinish?()
    }

    /// One chunk up to ~2,500 characters (one request); longer text splits on sentence boundaries.
    static func chunks(_ text: String, limit: Int = 2500) -> [String] {
        if text.count <= limit { return [text] }
        var sentences: [String] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .bySentences) { s, _, _, _ in
            if let s = s?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { sentences.append(s) }
        }
        var out: [String] = [], cur = ""
        for s in sentences {
            if !cur.isEmpty && cur.count + s.count > limit { out.append(cur); cur = "" }
            cur += (cur.isEmpty ? "" : " ") + s
        }
        if !cur.isEmpty { out.append(cur) }
        return out.isEmpty ? [text] : out
    }
}
