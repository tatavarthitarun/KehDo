import AVFoundation
import CoreAudio

/// Records the default mic as 16 kHz mono 16-bit PCM — the format Whisper wants —
/// and trims leading/trailing silence before upload.
final class Recorder {
    static let sampleRate = 16_000.0

    /// Serial queue for start() and stop(), so a hang inside CoreAudio cannot block the main thread.
    let queue = DispatchQueue(label: "com.tatavarthitarun.KehDo.audio")

    // A fresh engine per recording follows the current default mic. A long-lived engine keeps
    // listening to the old device after AirPods connect or disconnect, and records silence.
    private var engine = AVAudioEngine()
    private(set) var peakRMS = 0.0
    /// Whether the last recording actually ran with voice processing (it can fail on some devices).
    private(set) var voiceProcessing = false
    /// Milliseconds from start() to the first buffer, and to the first non-silent one. A Bluetooth
    /// mic (AirPods) can take a while to come alive, and anything said before that is lost.
    private(set) var firstBufferMs: Int?
    private(set) var firstSoundMs: Int?
    private var startedAt = Date()
    /// Diagnostics for the no-sound case: input format, buffers seen, loudest raw input sample.
    private(set) var inputFormat = ""
    private(set) var buffers = 0
    private(set) var rawPeak: Float = 0
    /// The last recording was digital silence: buffers arrived, but nothing was in them. A stuck AirPods
    /// link does this to every app, and only reconnecting the mic fixes it.
    private(set) var sentSilence = false
    private var samples: [Int16] = []
    private let lock = NSLock()
    private var smoothedLevel = 0.0

    /// Current mic level, 0...1, smoothed (fast attack, slow decay). Safe to read from any thread.
    var level: Double { lock.lock(); defer { lock.unlock() }; return smoothedLevel }

    /// Set when voice processing delivered no audio on this device; later recordings skip it until relaunch.
    private var voiceProcessingBroken = false
    private var session = 0

    /// A Bluetooth mic takes ~3 s to wake, so its engine stays running between recordings for this
    /// long. Buffers are dropped unless `capturing`. It costs the orange dot and AirPods music quality.
    private static let keepWarmSeconds = 120.0
    private var capturing = false
    private var warmDevice = AudioObjectID(kAudioObjectUnknown)
    private var coolDown: DispatchWorkItem?
    private(set) var warmStart = false
    var isWarm: Bool { coolDown != nil }
    /// True once the mic is really delivering. A single all-zero buffer does not count: AirPods send
    /// one just before macOS stops the engine. Several in a row do, since a live mic can be that quiet.
    private var live = false
    private var engineBuffers = 0
    private static let liveBuffers = 3
    var hasAudio: Bool { lock.lock(); defer { lock.unlock() }; return live }
    /// Called from the audio thread when a recording's mic goes live, also after a restart.
    var onLive: (() -> Void)?
    /// Called on `queue` when the engine was stopped under a running recording and is being restarted.
    var onInterrupted: (() -> Void)?

    /// Engine restarts during this recording, capped so a flapping device cannot loop forever.
    private(set) var restarts = 0
    private static let maxRestarts = 6
    private var configObserver: NSObjectProtocol?

    func start() throws {
        coolDown?.cancel(); coolDown = nil
        lock.lock(); samples.removeAll(keepingCapacity: true); smoothedLevel = 0
        firstBufferMs = nil; firstSoundMs = nil; startedAt = Date()
        buffers = 0; rawPeak = 0; live = false; engineBuffers = 0; capturing = true; lock.unlock()
        restarts = 0
        session += 1
        if UserDefaults.standard.bool(forKey: "debugMicHang") { Thread.sleep(forTimeInterval: 60) }
        let wanted = Settings.noiseReduction && !voiceProcessingBroken
        let device = Recorder.defaultInput()
        warmStart = engine.isRunning && device == warmDevice && device != AudioObjectID(kAudioObjectUnknown)
            && voiceProcessing == wanted
        if warmStart { return }
        do { try startEngine(voiceProcessing: wanted) } catch {
            lock.lock(); capturing = false; lock.unlock()
            throw error
        }
        warmDevice = Recorder.isBluetooth(device) ? device : AudioObjectID(kAudioObjectUnknown)
        guard voiceProcessing else { return }
        // Watchdog: if the voice-processing unit stays silent, fall back to the raw mic for this
        // recording instead of failing with "no microphone input".
        let mine = session
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.session == mine, self.engine.isRunning else { return }
            self.lock.lock(); let seen = self.buffers; self.lock.unlock()
            guard seen == 0 else { return }
            NSLog("KehDo: voice processing gave no audio, falling back to the raw mic")
            self.voiceProcessingBroken = true
            try? self.startEngine(voiceProcessing: false)
        }
    }

    private func startEngine(voiceProcessing wanted: Bool) throws {
        if engine.isRunning { engine.inputNode.removeTap(onBus: 0); engine.stop() }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        engine = AVAudioEngine()
        lock.lock(); engineBuffers = 0; lock.unlock()
        // Hop to `queue`: replacing an engine inside its own notification can deadlock.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self, weak engine] _ in
            self?.queue.async { if let self, let engine { self.configChanged(engine) } }
        }
        let input = engine.inputNode
        // Steady noise (a fan) made Whisper mishear words on the AirPods mic. Voice processing
        // has to be switched on before the format is read, because it changes the input format.
        voiceProcessing = false
        if wanted {
            do {
                if #available(macOS 14.0, *) {
                    // Otherwise every dictation turns the user's music and calls down. Must be set
                    // before enabling: set after, the tap never receives a buffer (macOS 27, AirPods).
                    input.voiceProcessingOtherAudioDuckingConfiguration =
                        .init(enableAdvancedDucking: false, duckingLevel: .min)
                }
                try input.setVoiceProcessingEnabled(true)
                voiceProcessing = true
            } catch {
                NSLog("KehDo: voice processing unavailable, recording raw: \(error)")
            }
        }
        let inFormat = input.outputFormat(forBus: 0)
        inputFormat = "\(inFormat.channelCount)ch \(Int(inFormat.sampleRate))Hz"
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Recorder.sampleRate,
                                      channels: 1, interleaved: true)!
        // Voice processing can hand over 3 identical channels, and converting those straight to mono
        // gives silence. Copy channel 0 into a mono buffer and convert that.
        guard let monoFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: inFormat.sampleRate,
                                             channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: monoFormat, to: outFormat) else {
            throw NSError(domain: "KehDo", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio converter for \(inFormat)"])
        }
        let debugSilent = UserDefaults.standard.bool(forKey: "debugMicSilent")
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.lock(); let on = self.capturing; self.lock.unlock()
            guard on else { return }
            if debugSilent, let fc = buffer.floatChannelData {
                for c in 0..<Int(buffer.format.channelCount) { fc[c].update(repeating: 0, count: Int(buffer.frameLength)) }
            }
            if let fc = buffer.floatChannelData {
                var p: Float = 0
                for c in 0..<Int(buffer.format.channelCount) {
                    for i in 0..<Int(buffer.frameLength) { p = max(p, abs(fc[c][i])) }
                }
                self.lock.lock(); self.buffers += 1; self.rawPeak = max(self.rawPeak, p); self.lock.unlock()
            }
            guard let src = buffer.floatChannelData,
                  let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
                  let dst = mono.floatChannelData else { return }
            mono.frameLength = buffer.frameLength
            dst[0].update(from: src[0], count: Int(buffer.frameLength))
            let ratio = Recorder.sampleRate / inFormat.sampleRate
            let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
            var fed = false
            converter.convert(to: out, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return mono
            }
            guard let ch = out.int16ChannelData else { return }
            let chunk = UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength))
            var sum = 0.0
            for v in chunk { let d = Double(v); sum += d * d }
            let rms = chunk.isEmpty ? 0 : (sum / Double(chunk.count)).squareRoot()
            let target = min(1, rms / 4000)
            self.lock.lock()
            let since = Int(Date().timeIntervalSince(self.startedAt) * 1000)
            if self.firstBufferMs == nil { self.firstBufferMs = since }
            self.engineBuffers += 1
            let wentLive = !self.live && (rms > 0 || self.engineBuffers >= Recorder.liveBuffers)
            if wentLive { self.live = true }
            if self.firstSoundMs == nil, rms > 50 { self.firstSoundMs = since }
            self.samples.append(contentsOf: chunk)
            self.smoothedLevel += (target - self.smoothedLevel) * (target > self.smoothedLevel ? 0.6 : 0.25)
            self.lock.unlock()
            if wentLive { self.onLive?() }
        }
        engine.prepare()
        try engine.start()
    }

    /// macOS stops the engine when the mic changes under it: AirPods drop from 48 to 24 kHz as their
    /// mic opens, or the default input switches. Restart on the new format and keep the samples so far.
    private func configChanged(_ changed: AVAudioEngine) {
        guard changed === engine, !engine.isRunning else { return }
        lock.lock(); let recording = capturing; live = false; lock.unlock()
        guard recording || coolDown != nil else { return }
        if recording { onInterrupted?() }
        restart()
    }

    private func restart() {
        lock.lock(); let recording = capturing; lock.unlock()
        // A press or release may have started or shut down the engine while a retry was waiting.
        guard !engine.isRunning, recording || coolDown != nil else { return }
        let device = Recorder.defaultInput()
        let bluetooth = Recorder.isBluetooth(device)
        // Idle: keep only a Bluetooth mic warm, never open another mic nobody asked for.
        guard restarts < Recorder.maxRestarts, recording || bluetooth else {
            NSLog("KehDo: not restarting the mic (restarts: \(restarts), recording: \(recording))")
            if !recording { coolDown?.cancel(); shutDown() }
            return
        }
        restarts += 1
        do {
            try startEngine(voiceProcessing: voiceProcessing)
            warmDevice = bluetooth ? device : AudioObjectID(kAudioObjectUnknown)
        } catch {
            NSLog("KehDo: mic restart failed: \(error)")
            queue.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.restart() }
        }
    }

    /// Stops and returns the trimmed clip, or nil if it held no speech.
    func stop() -> (wav: Data, seconds: Double, rawSeconds: Double)? {
        lock.lock(); capturing = false; let all = samples; let seen = buffers; let peak = rawPeak; lock.unlock()
        let raw = Double(all.count) / Recorder.sampleRate
        sentSilence = Recorder.isDigitalSilence(rawPeak: peak, seconds: raw)
        // A warm engine that delivered nothing, or only zeros, has lost its mic, so the next press starts fresh.
        if engine.isRunning, warmDevice != AudioObjectID(kAudioObjectUnknown), !(warmStart && seen == 0), !sentSilence {
            let item = DispatchWorkItem { [weak self] in self?.shutDown() }
            coolDown = item
            queue.asyncAfter(deadline: .now() + Recorder.keepWarmSeconds, execute: item)
        } else {
            shutDown()
        }
        peakRMS = Recorder.peakRMS(all)
        guard let trimmed = Recorder.trimSilence(all) else { return nil }
        let secs = Double(trimmed.count) / Recorder.sampleRate
        return (Recorder.wav(trimmed), secs, raw)
    }

    /// Even a quiet room has some noise, so a peak this low means no signal at all. (A stuck AirPods link
    /// gave 0 or about 1e-42.) Under a second proves nothing: a waking Bluetooth mic starts with zeros.
    static func isDigitalSilence(rawPeak: Float, seconds: Double) -> Bool { seconds >= 1 && rawPeak < 1e-6 }

    private func shutDown() {
        coolDown = nil
        warmDevice = AudioObjectID(kAudioObjectUnknown)
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private static func defaultInput() -> AudioObjectID {
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id)
        return id
    }

    private static func isBluetooth(_ device: AudioObjectID) -> Bool {
        var transport: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &transport) == noErr else { return false }
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// Energy-based voice activity detection on 20 ms frames.
    /// shortcut: energy VAD is fooled by steady noise; swap for Silero VAD if the harness shows false trims.
    static func trimSilence(_ s: [Int16], threshold: Double = 500, padFrames: Int = 10) -> [Int16]? {
        let frame = Int(sampleRate * 0.02)
        guard s.count >= frame else { return nil }
        let frames = s.count / frame
        var voiced: [Int] = []
        for f in 0..<frames {
            var sum = 0.0
            for i in (f * frame)..<((f + 1) * frame) { let v = Double(s[i]); sum += v * v }
            if (sum / Double(frame)).squareRoot() > threshold { voiced.append(f) }
        }
        // Under ~0.25 s of speech is a stray tap or a cough, not dictation.
        guard voiced.count >= 12, let first = voiced.first, let last = voiced.last else { return nil }
        let a = max(0, first - padFrames) * frame
        let b = min(frames, last + 1 + padFrames) * frame
        return Array(s[a..<b])
    }

    static func peakRMS(_ s: [Int16]) -> Double {
        let frame = Int(sampleRate * 0.02)
        var peak = 0.0
        var f = 0
        while (f + 1) * frame <= s.count {
            var sum = 0.0
            for i in (f * frame)..<((f + 1) * frame) { let v = Double(s[i]); sum += v * v }
            peak = max(peak, (sum / Double(frame)).squareRoot())
            f += 1
        }
        return peak
    }

    static func wav(_ s: [Int16]) -> Data {
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        let bytes = UInt32(s.count * 2), rate = UInt32(sampleRate)
        d.append("RIFF".data(using: .ascii)!); u32(36 + bytes)
        d.append("WAVEfmt ".data(using: .ascii)!); u32(16); u16(1); u16(1)
        u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append("data".data(using: .ascii)!); u32(bytes)
        s.withUnsafeBufferPointer { d.append(Data(buffer: $0)) }
        return d
    }

    /// The stretches of speech between pauses, with how many seconds of each are speech and how long the pause before
    /// it was. Together they cover the whole clip.
    static func phrases(_ s: [Int16], pause: Double = 0.45, threshold: Double = 500) -> [(range: Range<Int>, speech: Double, pauseBefore: Double)] {
        let frame = Int(sampleRate * 0.02), limit = Int(pause / 0.02)
        var loud: [ClosedRange<Int>] = []
        for f in 0..<(s.count / frame) {
            var sum = 0.0
            for i in (f * frame)..<((f + 1) * frame) { sum += Double(s[i]) * Double(s[i]) }
            guard (sum / Double(frame)).squareRoot() > threshold else { continue }
            if let last = loud.last, f - last.upperBound <= limit { loud[loud.count - 1] = last.lowerBound...f } else { loud.append(f...f) }
        }
        // Cut in the middle of each pause, so quiet word endings are never lost.
        let cuts = [0] + zip(loud, loud.dropFirst()).map { ($0.upperBound + $1.lowerBound) / 2 * frame } + [s.count]
        return loud.enumerated().map { i, l in
            (cuts[i]..<cuts[i + 1], Double(l.count) * 0.02, i == 0 ? 0 : Double(l.lowerBound - loud[i - 1].upperBound) * 0.02)
        }
    }

    /// Splits a WAV written by `wav(_:)` into chunks of at most `maxSeconds` each, cutting at the
    /// quietest 20 ms frame in the last `searchSeconds` before each boundary. A clip that fits comes back as is.
    /// Groq's free tier rejects uploads over 25 MB; 10 min of 16 kHz Int16 is about 19 MB.
    static func splitWav(_ input: Data, maxSeconds: Double, searchSeconds: Double = 5) -> [Data] {
        guard let s = samples(fromWav: input) else { return [input] }
        let maxN = Int(maxSeconds * sampleRate)
        guard maxN > 0, s.count > maxN else { return [input] }
        let frame = Int(sampleRate * 0.02)
        let window = Int(searchSeconds * sampleRate)
        var chunks: [Data] = []
        var pos = 0
        while s.count - pos > maxN {
            let boundary = pos + maxN
            var cut = boundary
            let lo = max(pos, boundary - window)
            var best = Double.infinity
            var f = lo
            while f + frame <= boundary {
                var sum = 0.0
                for i in f..<(f + frame) { let v = Double(s[i]); sum += v * v }
                if sum <= best { best = sum; cut = f + frame / 2 }
                f += frame
            }
            if cut <= pos { cut = boundary }
            chunks.append(wav(Array(s[pos..<cut])))
            pos = cut
        }
        chunks.append(wav(Array(s[pos...])))
        return chunks
    }

    /// Reads the Int16 samples of a 16-bit mono PCM WAV by walking its chunks (so extra chunks are fine).
    static func samples(fromWav d: Data) -> [Int16]? {
        guard d.count >= 44, d.prefix(4) == Data("RIFF".utf8), d.dropFirst(8).prefix(4) == Data("WAVE".utf8) else { return nil }
        func u32(_ o: Int) -> Int { Int(d[o]) | Int(d[o + 1]) << 8 | Int(d[o + 2]) << 16 | Int(d[o + 3]) << 24 }
        var o = 12
        while o + 8 <= d.count {
            let id = String(decoding: d[o..<(o + 4)], as: UTF8.self)
            let size = u32(o + 4)
            if id == "data" {
                let end = min(d.count, o + 8 + size)
                let n = (end - (o + 8)) / 2
                var out = [Int16](repeating: 0, count: n)
                d.withUnsafeBytes { raw in
                    for i in 0..<n { out[i] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: o + 8 + i * 2, as: Int16.self)) }
                }
                return out
            }
            o += 8 + size + (size & 1)
        }
        return nil
    }
}
