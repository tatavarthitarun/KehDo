import Cocoa
import AVFoundation
import ServiceManagement

/// Quiet orb: a 44pt dark glass circle at the bottom of the screen. Live level bars while listening,
/// three bouncing dots while thinking, and it only widens to say "Pasted" or to show a problem.
final class Pill {
    private enum State { case listening, thinking, done, message }

    private let panel: NSPanel
    private let bg = NSVisualEffectView()
    private let content = NSView()
    private let barHost = NSView()
    private var bars: [CALayer] = []
    private let dotHost = NSView()
    private var dots: [CALayer] = []
    private let symbol = NSImageView()
    private let label = NSTextField(labelWithString: "")

    /// Reads the live mic level (0...1); set by the app delegate.
    var levelProvider: (() -> Double)?
    private var levels = [Double](repeating: 0, count: Pill.barCount)
    private var levelTimer: Timer?
    private var generation = 0

    private static let barCount = 9
    private static let barsW = CGFloat(barCount) * 3 + CGFloat(barCount - 1) * 3
    private static let dotsW: CGFloat = 5 * 3 + 4 * 2
    private static let height: CGFloat = 44
    private static let accent = NSColor(srgbRed: 0xE8 / 255, green: 0x59 / 255, blue: 0x0C / 255, alpha: 1)

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Pill.height, height: Pill.height),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        bg.material = .hudWindow
        bg.appearance = NSAppearance(named: .vibrantDark)
        bg.state = .active
        bg.blendingMode = .behindWindow
        bg.wantsLayer = true
        bg.layer?.cornerRadius = Pill.height / 2
        bg.layer?.masksToBounds = true
        bg.layer?.borderWidth = 0.5
        bg.layer?.borderColor = NSColor.white.withAlphaComponent(0.12).cgColor
        panel.contentView = bg

        content.wantsLayer = true
        content.autoresizingMask = [] // layout() moves it: margins drift when the text is wider than the old pill
        bg.addSubview(content)

        barHost.wantsLayer = true
        content.addSubview(barHost)
        for _ in 0..<Pill.barCount {
            let l = CALayer()
            l.backgroundColor = Pill.accent.cgColor
            l.cornerRadius = 1.5
            barHost.layer?.addSublayer(l)
            bars.append(l)
        }

        dotHost.wantsLayer = true
        content.addSubview(dotHost)
        for i in 0..<3 {
            let l = CALayer()
            l.backgroundColor = Pill.accent.cgColor
            l.cornerRadius = 2.5
            l.frame = CGRect(x: CGFloat(i) * 9, y: (Pill.height - 5) / 2, width: 5, height: 5)
            dotHost.layer?.addSublayer(l)
            dots.append(l)
        }

        symbol.imageScaling = .scaleProportionallyUpOrDown
        content.addSubview(symbol)

        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        label.lineBreakMode = .byTruncatingTail
        content.addSubview(label)
    }

    // MARK: states

    /// `text` is only for eval-clip mode (the clip number); normally the orb shows bars and no words.
    func showListening(_ text: String?) {
        levels = [Double](repeating: 0, count: Pill.barCount)
        layout(.listening, text: text ?? "")
        applyBars()
        levelTimer?.invalidate()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        present(autoHide: nil)
    }

    func showThinking() {
        stopLevels()
        layout(.thinking, text: "")
        startDots()
        present(autoHide: nil)
    }

    func showDone(_ text: String) {
        stopLevels()
        setSymbol("checkmark", color: .systemGreen)
        layout(.done, text: text)
        present(autoHide: 0.9)
    }

    func showSpeaking(_ text: String = "Reading · Esc to stop") {
        stopLevels()
        setSymbol("speaker.wave.2.fill", color: Pill.accent)
        layout(.done, text: text)
        present(autoHide: nil)
    }

    func showMessage(_ text: String, seconds: TimeInterval = 1.5) {
        stopLevels()
        setSymbol("exclamationmark.circle", color: .systemOrange)
        layout(.message, text: text)
        present(autoHide: seconds)
    }

    func hide() {
        stopLevels()
        generation += 1
        let gen = generation
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            guard let self, self.generation == gen else { return }
            self.panel.orderOut(nil)
            self.stopDots()
        })
    }

    // MARK: internals

    private func stopLevels() { levelTimer?.invalidate(); levelTimer = nil }

    private func tick() {
        levels.removeFirst()
        levels.append(levelProvider?() ?? 0)
        applyBars()
    }

    private func applyBars() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let midY = barHost.bounds.midY
        for (i, l) in bars.enumerated() {
            let h = 4 + CGFloat(min(1, levels[i])) * 18
            l.frame = CGRect(x: CGFloat(i) * 6, y: midY - h / 2, width: 3, height: h)
        }
        CATransaction.commit()
    }

    private func startDots() {
        stopDots()
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        for (i, l) in dots.enumerated() {
            let bounce = CAKeyframeAnimation(keyPath: "transform.translation.y")
            bounce.values = [0, 5, 0, 0]       // +y is up in this layer space
            bounce.keyTimes = [0, 0.4, 0.8, 1]
            let fade = CAKeyframeAnimation(keyPath: "opacity")
            fade.values = [0.5, 1, 0.5, 0.5]
            fade.keyTimes = [0, 0.4, 0.8, 1]
            let g = CAAnimationGroup()
            g.animations = [bounce, fade]
            g.duration = 0.9
            g.repeatCount = .infinity
            g.beginTime = CACurrentMediaTime() + Double(i) * 0.15
            g.fillMode = .backwards
            l.add(g, forKey: "bounce")
        }
    }

    private func stopDots() { dots.forEach { $0.removeAllAnimations() } }

    private func setSymbol(_ name: String, color: NSColor) {
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .bold).applying(.init(paletteColors: [color]))
        symbol.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg)
    }

    /// Sizes the content for the state and animates the orb to the width that fits it, staying centered.
    private func layout(_ state: State, text: String) {
        let h = Pill.height
        let hasText = !text.isEmpty
        label.stringValue = text
        label.font = .systemFont(ofSize: state == .listening ? 11 : 13, weight: .medium)
        label.sizeToFit()
        let labelW = hasText ? min(label.frame.width, 300) : 0
        let labelH = label.frame.height

        barHost.isHidden = state != .listening
        dotHost.isHidden = state != .thinking
        symbol.isHidden = state != .done && state != .message
        label.isHidden = !hasText

        var total: CGFloat
        var width = Pill.height
        switch state {
        case .listening:
            total = Pill.barsW + (hasText ? 8 + labelW : 0)
            if hasText { width = total + 32 }
            barHost.frame = NSRect(x: 0, y: (h - 24) / 2, width: Pill.barsW, height: 24)
            label.frame = NSRect(x: Pill.barsW + 8, y: (h - labelH) / 2, width: labelW, height: labelH)
        case .thinking:
            total = Pill.dotsW
            dotHost.frame = NSRect(x: 0, y: 0, width: Pill.dotsW, height: h)
        case .done, .message:
            total = 16 + 6 + labelW
            width = total + 32
            symbol.frame = NSRect(x: 0, y: (h - 16) / 2, width: 16, height: 16)
            label.frame = NSRect(x: 22, y: (h - labelH) / 2, width: labelW, height: labelH)
        }
        width = max(Pill.height, width)

        // Content is centered in the current width; and moves with the panel as it animates.
        content.frame = NSRect(x: (bg.bounds.width - total) / 2, y: 0, width: total, height: h)
        let frame = targetFrame(width: width)
        if panel.isVisible && abs(panel.frame.width - width) > 0.5 {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(frame, display: true)
                content.animator().setFrameOrigin(NSPoint(x: (width - total) / 2, y: 0))
            }
        } else {
            panel.setFrame(frame, display: true)
            content.frame = NSRect(x: (width - total) / 2, y: 0, width: total, height: h)
        }
    }

    private func targetFrame(width: CGFloat) -> NSRect {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let f = screen?.visibleFrame ?? .zero
        return NSRect(x: f.midX - width / 2, y: f.minY + 40, width: width, height: Pill.height)
    }

    private func present(autoHide: TimeInterval?) {
        generation += 1
        let gen = generation
        if !panel.isVisible { panel.alphaValue = 0 }
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.15
            panel.animator().alphaValue = 1
        }
        if let t = autoHide {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in
                guard let self, self.generation == gen else { return }
                self.hide()
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let hotkey = Hotkey()
    private let recorder = Recorder()
    private let groq = Groq(apiKey: { Keychain.get() })
    private let local = Local()
    private let pill = Pill()
    private let speaker = Speaker()
    private var recordingSince: Date?
    private var hotkeyRetry: Timer?

    private var cleanItem: NSMenuItem?
    private var retryItem: NSMenuItem?
    private var modeItems: [NSMenuItem] = []
    private var languageItems: [NSMenuItem] = []

    func applicationDidFinishLaunching(_ note: Notification) {
        setIcon(recording: false)
        pill.levelProvider = { [weak self] in self?.recorder.level ?? 0 }
        recorder.onLive = { [weak self] in DispatchQueue.main.async { self?.micAwake() } }
        recorder.onInterrupted = { [weak self] in DispatchQueue.main.async { self?.micInterrupted() } }
        installEditMenu()
        buildMenu()
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        // Hop out of the event-tap callback before touching audio: starting the engine inside it
        // blocked for ~3 s on AirPods, so the first words were never recorded. The main queue keeps
        // start/stop in order.
        hotkey.onStart = { [weak self] mode in DispatchQueue.main.async { self?.begin(mode) } }
        hotkey.onStop = { [weak self] mode in DispatchQueue.main.async { self?.finish(mode) } }
        hotkey.onCancel = { [weak self] in DispatchQueue.main.async { self?.cancel() } }
        hotkey.onSpeak = { [weak self] in DispatchQueue.main.async { self?.readSelection() } }
        hotkey.onEscape = { [weak self] in DispatchQueue.main.async { self?.speaker.stop() } }
        speaker.onStart = { [weak self] in
            guard let self else { return }
            if let n = self.speakNotice { self.pill.showSpeaking(n) } else { self.pill.showSpeaking() }
        }
        speaker.onFinish = { [weak self] in self?.pill.hide() }
        speaker.onNotice = { [weak self] in self?.speakNotice = $0 }
        speaker.onReport = { [weak self] fields in
            Timings.log(["event": "read_aloud", "chars": self?.speakChars ?? 0].merging(fields) { a, _ in a })
        }
        startHotkey()
        ClipboardWatch.start()
        if !UserDefaults.standard.bool(forKey: "loginItemSet") {
            try? SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: "loginItemSet")
            buildMenu()
        }
        if !Settings.onboarded || (Keychain.get() == nil && Settings.mode != .local) || !AXIsProcessTrusted() || !CGPreflightListenEventAccess() {
            DispatchQueue.main.async { WindowController.welcome.show() }
        }
    }

    // MARK: permissions

    /// The key listener needs Input Monitoring; pasting needs Accessibility. Keep retrying until both are granted.
    private func startHotkey() {
        _ = CGRequestListenEventAccess()
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        Timings.log(["event": "launch", "ax_trusted": AXIsProcessTrusted(), "listen_access": CGPreflightListenEventAccess()])
        if hotkey.start() { Timings.log(["event": "hotkey_started"]); buildMenu(); return }
        Timings.log(["event": "hotkey_failed"])
        hotkeyRetry = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if self.hotkey.start() { t.invalidate(); self.buildMenu() }
        }
    }

    // MARK: pipeline

    private var pressedAt = Date()
    private var startBlockMs = 0
    private var startFailed = false
    private var restarting = false
    private var micWaking = false
    /// Long enough for a slow Bluetooth mic, which can take ~3 s to start.
    private static let audioTimeout = 8.0

    /// AVAudioEngine can hang inside CoreAudio, and on the main thread that froze the menu and the
    /// hotkeys until a manual restart. Audio work runs on the recorder's queue; a step that never
    /// returns restarts the app, because a thread stuck in CoreAudio cannot be recovered.
    private func onAudio(_ step: String, _ work: @escaping () -> Void) {
        let watchdog = DispatchWorkItem { [weak self] in self?.micHung(step) }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.audioTimeout, execute: watchdog)
        recorder.queue.async { work(); watchdog.cancel() }
    }

    private func micHung(_ step: String) {
        guard !restarting else { return }
        restarting = true
        Timings.log(["event": "mic_hang", "step": step])
        pill.showMessage("Mic stuck, restarting KehDo")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            let relaunch = Process()
            relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
            relaunch.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
            try? relaunch.run()
            exit(0)
        }
    }

    // MARK: read aloud

    /// Tap right Cmd: read the selected text aloud; tap again while reading to stop.
    private func readSelection() {
        if speaker.isSpeaking { speaker.stop(); return }
        // A right Ctrl tap starts a note first, which already stopped the speech: that tap meant "stop".
        if let t = speechStoppedAt, Date().timeIntervalSince(t) < 1 { speechStoppedAt = nil; return }
        guard recordingSince == nil else { return }
        Selection.read { [weak self] text in
            guard let self else { return }
            let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if t.isEmpty { self.flash("Select some text first"); return }
            self.speakNotice = nil
            self.speakChars = t.count
            self.pill.showThinking()
            self.speaker.speak(t)
        }
    }

    private var speechStoppedAt: Date?
    private var speakNotice: String?
    private var speakChars = 0

    private func begin(_ mode: Hotkey.Mode) {
        if speaker.isSpeaking { speaker.stop(); speechStoppedAt = Date() } // the mic must not hear KehDo reading
        pressedAt = Date()
        let pressed = pressedAt
        let since = Date()
        recordingSince = since
        micWaking = false
        setIcon(recording: true)
        pill.showListening(listeningText)
        // Tell the user when the mic is not live yet, so nothing is said into a sleeping Bluetooth mic.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, self.recordingSince == since, !self.recorder.hasAudio else { return }
            self.micWaking = true
            self.pill.showListening("Waking mic...")
        }
        onAudio("start") { [self] in
            do {
                startFailed = false
                try recorder.start()
                startBlockMs = ms(since: pressed)
                DispatchQueue.main.async { self.warmModels() }
            } catch {
                startFailed = true
                Timings.log(["event": "mic_error", "error": String(error.localizedDescription.prefix(160))])
                DispatchQueue.main.async {
                    self.recordingSince = nil
                    self.setIcon(recording: false)
                    self.fail("Mic error: \(error.localizedDescription)")
                }
            }
        }
    }

    /// After Groq fails in Auto mode, skip it for a while instead of waiting for the same error on every dictation.
    private var skipGroqUntil = Date.distantPast
    private var useLocalOnly: Bool {
        Settings.mode == .local || (Settings.mode == .auto && Date() < skipGroqUntil)
    }

    /// Runs while the user is still talking. Online mode never touches the local models.
    private func warmModels() {
        if Settings.mode != .local { groq.warm() }
        if useLocalOnly && Settings.cleanup { local.warmCleanup() }
    }

    /// Speech to text on Groq or on this Mac, by mode.
    /// `onDevice` means Groq is out of the picture for this dictation, so cleanup happens here too.
    private func transcribe(_ parts: [Data]) async throws -> (heard: Transcript, model: String, onDevice: Bool) {
        func onMac() async throws -> Transcript {
            var all = Transcript(parts: [])
            for part in parts { all.parts += try await local.transcribe(wav: part).parts }
            return all
        }
        let localOnly = await MainActor.run { useLocalOnly }
        if localOnly || groq.sttModel == Settings.onMac { return (try await onMac(), Settings.onMac, localOnly) }
        do {
            var pieces: [String] = []
            for part in parts { pieces.append(try await groq.transcribe(wav: part)) }
            return (Transcript(whisper: pieces.filter { !$0.isEmpty }.joined(separator: " ")), groq.sttModel, false)
        } catch where Settings.mode == .auto && error.groqUnavailable {
            await MainActor.run { groqFailed() }
            return (try await onMac(), Settings.onMac, true)
        }
    }

    private func groqFailed() {
        skipGroqUntil = Date().addingTimeInterval(300)
        if Settings.cleanup { local.warmCleanup() }
    }

    private func clean(_ heard: Transcript, onDevice: Bool) async throws -> (text: String, model: String) {
        if !onDevice {
            do { return (try await groq.cleanup(heard), groq.lastCleanupModel) }
            catch where Settings.mode == .auto && error.groqUnavailable { await MainActor.run { groqFailed() } }
        }
        return (try await local.cleanup(heard), Local.cleanupModel)
    }

    private var listeningText: String? { EvalClips.on ? "Eval clip \(EvalClips.next)" : nil }

    private func micAwake() {
        guard micWaking else { return }
        micWaking = false
        if recordingSince != nil { pill.showListening(listeningText) }
    }

    private func micInterrupted() {
        guard recordingSince != nil, !recorder.hasAudio else { return }
        micWaking = true
        pill.showListening("Waking mic...")
    }

    private func cancel() {
        if recordingSince != nil { Timings.log(["event": "cancelled", "hold_ms": ms(since: pressedAt)]) }
        onAudio("cancel") { [self] in _ = recorder.stop() }
        recordingSince = nil
        setIcon(recording: false)
        pill.hide()
    }

    private func finish(_ mode: Hotkey.Mode) {
        setIcon(recording: false)
        guard recordingSince != nil else { return }
        recordingSince = nil
        let released = Date()
        let holdMs = ms(since: pressedAt)
        onAudio("stop") { [self] in
            guard !startFailed else { return }
            // Snapshot now: the log is written after transcription, by when a new press may have reset these.
            let mic: [String: Any] = ["hold_ms": holdMs, "start_block_ms": startBlockMs,
                                      "first_buffer_ms": recorder.firstBufferMs ?? -1, "first_sound_ms": recorder.firstSoundMs ?? -1,
                                      "voice_processing": recorder.voiceProcessing, "warm_start": recorder.warmStart,
                                      "engine_restarts": recorder.restarts,
                                      "mic": AVCaptureDevice.default(for: .audio)?.localizedName ?? "?"]
            guard let clip = recorder.stop() else {
                // Logged so a dead or wrong mic shows up as a pattern instead of failing silently.
                Timings.log(["event": "no_speech", "peak_rms": Int(recorder.peakRMS),
                             "input_format": recorder.inputFormat, "buffers": recorder.buffers, "raw_peak": Double(recorder.rawPeak),
                             "sent_silence": recorder.sentSilence]
                            .merging(mic) { a, _ in a })
                let wokeLate = !recorder.hasAudio && recorder.isWarm
                let airPods = (mic["mic"] as? String)?.localizedCaseInsensitiveContains("AirPods") == true
                let message = recorder.sentSilence
                    ? (airPods ? "AirPods mic is sending silence, reconnect them" : "Mic is sending silence, check or reconnect it")
                    : wokeLate ? "Mic ready now, try again" : recorder.peakRMS < 50 ? "No sound from mic" : "Didn't catch that"
                let seconds = recorder.sentSilence ? 4 : 1.5 // longer: it tells the user what to do
                DispatchQueue.main.async { self.flash(message, seconds: seconds) }
                return
            }
            DispatchQueue.main.async { self.process(clip, mode: mode, mic: mic, released: released) }
        }
    }

    private func process(_ clip: (wav: Data, seconds: Double, rawSeconds: Double), mode: Hotkey.Mode,
                         mic: [String: Any], released: Date, retryOf: URL? = nil) {
        pill.showThinking()
        let useCleanup = Settings.cleanup

        Task {
            var log: [String: Any] = ["mode": mode == .paste ? "paste" : "note",
                                      "audio_s": round(clip.seconds * 100) / 100,
                                      "raw_audio_s": round(clip.rawSeconds * 100) / 100,
                                      "run_mode": Settings.mode.rawValue, "language": Settings.language.rawValue].merging(mic) { a, _ in a }
            do {
                let t0 = Date()
                // Groq's free tier caps uploads at 25 MB; a clip over 10 min is sent in quiet-cut chunks.
                let parts = Recorder.splitWav(clip.wav, maxSeconds: 600)
                if parts.count > 1 { log["chunks"] = parts.count }
                let (heard, sttModel, onDevice) = try await transcribe(parts)
                let raw = heard.text
                log["stt_model"] = sttModel
                log["stt_ms"] = ms(since: t0)
                var note = onDevice ? " · Local" : ""
                log["raw_chars"] = raw.count
                var text = raw
                if useCleanup, !raw.isEmpty {
                    let t1 = Date()
                    do {
                        let (cleaned, model) = try await clean(heard, onDevice: onDevice)
                        text = cleaned
                        log["cleanup_ms"] = ms(since: t1)
                        log["cleanup_model"] = model
                        if model == Local.cleanupModel { note = " · Local" }
                    } catch {
                        // Fallback: raw transcript is better than nothing.
                        log["cleanup_error"] = String(error.localizedDescription.prefix(160))
                        note += onDevice ? ", not cleaned" : " · not cleaned"
                    }
                }
                log["out_chars"] = text.count
                if EvalClips.on { EvalClips.save(wav: clip.wav, raw: raw, cleaned: text) }
                if groq.retries > 0 { log["retries"] = groq.retries; log["retry_reason"] = groq.lastRetryReason }
                groq.retries = 0; groq.lastRetryReason = nil
                let final = text, suffix = note
                await MainActor.run {
                    guard !final.isEmpty else { self.pill.hide(); return }
                    if mode == .paste {
                        Paster.paste(final)
                        self.pill.showDone("Pasted" + suffix)
                    } else {
                        do { try NoteWriter.append(final); self.pill.showDone("Saved to notes" + suffix) }
                        catch { self.pill.showMessage("Could not save note") }
                    }
                }
                log["total_ms"] = ms(since: released)
                if let retryOf { FailedClips.delete(retryOf); log["retried_ok"] = true }
            } catch {
                log["error"] = error.localizedDescription
                // Never lose audio: keep the full clip (a retry already has its file).
                let saved = retryOf != nil || FailedClips.save(wav: clip.wav, mode: mode == .paste ? "paste" : "note") != nil
                if saved { log["saved_failed"] = true }
                await MainActor.run { self.pill.showMessage(Self.shortMessage(for: error, saved: saved)) }
            }
            Timings.log(log)
        }
    }

    private func ms(since d: Date) -> Int { Int(Date().timeIntervalSince(d) * 1000) }

    private func flash(_ text: String, seconds: TimeInterval = 1.5) { pill.showMessage(text, seconds: seconds) }

    /// Short pill text for a pipeline error; the full text still goes to the timings log.
    private static func shortMessage(for error: Error, saved: Bool) -> String {
        let hint = saved ? " · saved, retry from menu" : ""
        if let g = error as? GroqError {
            if case .noKey = g { return "Add your Groq key" + hint }
            if g.isRateLimit { return "Rate limited" + hint }
            return "Groq error" + hint
        }
        if error is URLError { return saved ? "Upload failed — saved, retry from menu" : "No connection" }
        return "Something went wrong" + hint
    }

    private func fail(_ message: String) {
        pill.hide()
        NSSound.beep()
        let n = NSAlert()
        n.messageText = "KehDo"
        n.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        n.runModal()
    }

    // MARK: menu

    /// A menu-bar app has no menus of its own, so Cmd-C/V/X/A would do nothing in text fields without this.
    private func installEditMenu() {
        let main = NSMenu(), appItem = NSMenuItem(), editItem = NSMenuItem()
        main.addItem(appItem); main.addItem(editItem)
        appItem.submenu = NSMenu()
        let edit = NSMenu(title: "Edit")
        for (t, sel, k) in [("Cut", #selector(NSText.cut(_:)), "x"), ("Copy", #selector(NSText.copy(_:)), "c"),
                            ("Paste", #selector(NSText.paste(_:)), "v"), ("Select All", #selector(NSText.selectAll(_:)), "a")] {
            edit.addItem(NSMenuItem(title: t, action: sel, keyEquivalent: k))
        }
        editItem.submenu = edit
        NSApp.mainMenu = main
    }

    private func setIcon(recording: Bool) {
        if recording {
            status.button?.image = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "KehDo")
        } else {
            status.button?.image = Self.menuBarGlyph
        }
    }

    /// Template image of the Devanagari "क", so it follows light/dark menu bars.
    private static let menuBarGlyph: NSImage = {
        let font = NSFont(name: "KohinoorDevanagari-Bold", size: 15) ?? NSFont.systemFont(ofSize: 15, weight: .bold)
        let str = NSAttributedString(string: "\u{0915}", attributes: [.font: font, .foregroundColor: NSColor.black])
        let size = NSSize(width: ceil(str.size().width) + 2, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let s = str.size()
            str.draw(at: NSPoint(x: (rect.width - s.width) / 2, y: (rect.height - s.height) / 2))
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "KehDo"
        return img
    }()

    private func buildMenu() {
        let m = NSMenu()
        let hint = NSMenuItem(title: "Hold right Alt/⌥ to dictate · right Ctrl for a note · tap right ⌘ or right Ctrl to read aloud", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        m.addItem(hint)
        if !AXIsProcessTrusted() {
            let warn = NSMenuItem(title: "⚠︎ Grant Accessibility + Input Monitoring…", action: #selector(openPrivacy), keyEquivalent: "")
            warn.target = self
            m.addItem(warn)
        }
        m.addItem(.separator())
        let prefs = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        prefs.target = self
        m.addItem(prefs)
        m.addItem(.separator())
        let clean = NSMenuItem(title: "AI cleanup", action: #selector(toggleCleanup), keyEquivalent: "")
        clean.state = Settings.cleanup ? .on : .off
        clean.target = self
        m.addItem(clean)
        cleanItem = clean
        let mode = NSMenuItem(title: "Mode", action: nil, keyEquivalent: ""), modes = NSMenu()
        modeItems = Settings.Mode.allCases.map { m in
            let i = NSMenuItem(title: m.title, action: #selector(setMode), keyEquivalent: "")
            i.target = self
            i.representedObject = m.rawValue
            i.state = Settings.mode == m ? .on : .off
            modes.addItem(i)
            return i
        }
        mode.submenu = modes
        m.addItem(mode)
        let language = NSMenuItem(title: "Language", action: nil, keyEquivalent: ""), languages = NSMenu()
        languageItems = Settings.Language.allCases.map { l in
            let i = NSMenuItem(title: l.title, action: #selector(setLanguage), keyEquivalent: "")
            i.target = self
            i.representedObject = l.rawValue
            i.state = Settings.language == l ? .on : .off
            languages.addItem(i)
            return i
        }
        language.submenu = languages
        m.addItem(language)
        let eval = NSMenuItem(title: "Record evaluation clips", action: #selector(toggleEval), keyEquivalent: "")
        eval.state = EvalClips.on ? .on : .off
        eval.target = self
        m.addItem(eval)
        for (title, sel) in [("Open notes folder", #selector(openNotes)),
                             ("Open timings log", #selector(openTimings)),
                             ("Open Failed Recordings Folder", #selector(openFailed))] {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; m.addItem(i)
        }
        let retry = NSMenuItem(title: "Retry Last Failed Recording", action: #selector(retryFailed), keyEquivalent: "")
        retry.target = self
        retry.isEnabled = FailedClips.newest != nil
        m.addItem(retry)
        retryItem = retry
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit KehDo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        m.autoenablesItems = false  // so the Retry item really greys out
        m.delegate = self
        status.menu = m
    }

    /// The Settings window can change these while the menu is closed.
    func menuNeedsUpdate(_ menu: NSMenu) {
        for i in languageItems { i.state = i.representedObject as? String == Settings.language.rawValue ? .on : .off }
        for i in modeItems { i.state = i.representedObject as? String == Settings.mode.rawValue ? .on : .off }
        cleanItem?.state = Settings.cleanup ? .on : .off
        retryItem?.isEnabled = FailedClips.newest != nil
    }

    @objc private func retryFailed() {
        guard recordingSince == nil, let url = FailedClips.newest,
              let wav = try? Data(contentsOf: url), let s = Recorder.samples(fromWav: wav) else { return }
        let secs = Double(s.count) / Recorder.sampleRate
        let mode: Hotkey.Mode = FailedClips.mode(of: url) == "note" ? .note : .paste
        process((wav, secs, secs), mode: mode, mic: ["retry": true], released: Date(), retryOf: url)
    }

    @objc private func openFailed() {
        try? FileManager.default.createDirectory(at: FailedClips.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(FailedClips.folder)
    }

    @objc private func openSettings() { WindowController.settings.show() }

    @objc private func setLanguage(_ item: NSMenuItem) {
        if let l = (item.representedObject as? String).flatMap(Settings.Language.init) { Settings.language = l }
    }

    @objc private func setMode(_ item: NSMenuItem) {
        if let m = (item.representedObject as? String).flatMap(Settings.Mode.init) { Settings.mode = m }
    }

    @objc private func toggleCleanup() { Settings.cleanup.toggle(); buildMenu() }

    /// Turning clips on always explains what gets saved and where; the folder is the user's choice.
    @objc private func toggleEval() {
        defer { buildMenu() }
        if EvalClips.on { EvalClips.on = false; return }
        let a = NSAlert()
        a.messageText = "Record evaluation clips?"
        var info = "This is for testing KehDo's accuracy with the harness in the KehDo repo. " +
            "While it is on, every dictation also saves its audio and both transcripts (raw and cleaned) " +
            "as numbered files in a folder on this Mac. Turn it off when you are done."
        if let f = EvalClips.folder { info += "\n\nFolder: \(f.path)" }
        a.informativeText = info
        if EvalClips.folder != nil { a.addButton(withTitle: "Turn On") }
        a.addButton(withTitle: "Choose Folder…")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        let i = a.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        switch a.buttons[i].title {
        case "Turn On":
            EvalClips.on = true
        case "Choose Folder…":
            let p = NSOpenPanel()
            p.canChooseDirectories = true
            p.canChooseFiles = false
            p.canCreateDirectories = true
            p.directoryURL = EvalClips.folder
            p.prompt = "Use This Folder"
            p.message = "Choose where evaluation clips are saved."
            guard p.runModal() == .OK, let url = p.url else { return }
            EvalClips.folder = url
            EvalClips.on = true
        default:
            return
        }
    }

    @objc private func openPrivacy() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openNotes() {
        try? FileManager.default.createDirectory(at: NoteWriter.folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(NoteWriter.folder)
    }

    @objc private func openTimings() {
        if !FileManager.default.fileExists(atPath: Timings.file.path) { try? Data().write(to: Timings.file) }
        NSWorkspace.shared.open(Timings.file)
    }
}

LocalEval.runIfAsked()
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
