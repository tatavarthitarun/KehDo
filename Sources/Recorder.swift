import AVFoundation

/// Records the default mic as 16 kHz mono 16-bit PCM — the format Whisper wants —
/// and trims leading/trailing silence before upload.
final class Recorder {
    static let sampleRate = 16_000.0

    // A fresh engine per recording follows the current default mic. A long-lived engine keeps
    // listening to the old device after AirPods connect or disconnect, and records silence.
    private var engine = AVAudioEngine()
    private(set) var peakRMS = 0.0
    private var samples: [Int16] = []
    private let lock = NSLock()
    private var smoothedLevel = 0.0

    /// Current mic level, 0...1, smoothed (fast attack, slow decay). Safe to read from any thread.
    var level: Double { lock.lock(); defer { lock.unlock() }; return smoothedLevel }

    func start() throws {
        lock.lock(); samples.removeAll(keepingCapacity: true); smoothedLevel = 0; lock.unlock()
        if engine.isRunning { engine.stop() }
        engine = AVAudioEngine()
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        let outFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Recorder.sampleRate,
                                      channels: 1, interleaved: true)!
        guard let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw NSError(domain: "KehDo", code: 1, userInfo: [NSLocalizedDescriptionKey: "No audio converter for \(inFormat)"])
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 4096, format: inFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let ratio = Recorder.sampleRate / inFormat.sampleRate
            let cap = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
            guard let out = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: cap) else { return }
            var fed = false
            converter.convert(to: out, error: nil) { _, status in
                if fed { status.pointee = .noDataNow; return nil }
                fed = true; status.pointee = .haveData; return buffer
            }
            guard let ch = out.int16ChannelData else { return }
            let chunk = UnsafeBufferPointer(start: ch[0], count: Int(out.frameLength))
            var sum = 0.0
            for v in chunk { let d = Double(v); sum += d * d }
            let rms = chunk.isEmpty ? 0 : (sum / Double(chunk.count)).squareRoot()
            let target = min(1, rms / 4000)
            self.lock.lock()
            self.samples.append(contentsOf: chunk)
            self.smoothedLevel += (target - self.smoothedLevel) * (target > self.smoothedLevel ? 0.6 : 0.25)
            self.lock.unlock()
        }
        engine.prepare()
        try engine.start()
    }

    /// Stops and returns the trimmed clip, or nil if it held no speech.
    func stop() -> (wav: Data, seconds: Double, rawSeconds: Double)? {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        lock.lock(); let all = samples; lock.unlock()
        let raw = Double(all.count) / Recorder.sampleRate
        peakRMS = Recorder.peakRMS(all)
        guard let trimmed = Recorder.trimSilence(all) else { return nil }
        let secs = Double(trimmed.count) / Recorder.sampleRate
        return (Recorder.wav(trimmed), secs, raw)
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
}
