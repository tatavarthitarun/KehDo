import Cocoa
import AVFoundation
import ServiceManagement

/// Small floating pill at the bottom of the screen: shows the user we heard them.
final class Pill {
    private let panel: NSPanel
    private let label = NSTextField(labelWithString: "")

    init() {
        panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 170, height: 36),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.level = .statusBar
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let bg = NSVisualEffectView(frame: panel.contentView!.bounds)
        bg.material = .hudWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 18
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 9, width: 170, height: 18)
        bg.addSubview(label)
        panel.contentView = bg
    }

    func show(_ text: String) {
        label.stringValue = text
        if let screen = NSScreen.main {
            let f = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: f.midX - 85, y: f.minY + 40))
        }
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let hotkey = Hotkey()
    private let recorder = Recorder()
    private let groq = Groq(apiKey: { Keychain.get() })
    private let pill = Pill()
    private var recordingSince: Date?
    private var hotkeyRetry: Timer?

    private var cleanupOn: Bool {
        get { UserDefaults.standard.object(forKey: "cleanup") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "cleanup") }
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        setIcon(recording: false)
        installEditMenu()
        buildMenu()
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        hotkey.onStart = { [weak self] mode in self?.begin(mode) }
        hotkey.onStop = { [weak self] mode in self?.finish(mode) }
        hotkey.onCancel = { [weak self] in self?.cancel() }
        startHotkey()
        if !UserDefaults.standard.bool(forKey: "loginItemSet") {
            try? SMAppService.mainApp.register()
            UserDefaults.standard.set(true, forKey: "loginItemSet")
            buildMenu()
        }
        if Keychain.get() == nil { DispatchQueue.main.async { self.askForKey() } }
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

    private func begin(_ mode: Hotkey.Mode) {
        do {
            try recorder.start()
            recordingSince = Date()
            groq.warm()
            setIcon(recording: true)
            pill.show(EvalClips.on ? "● Eval clip \(EvalClips.next)" : mode == .paste ? "● Listening" : "● Note for LifeOS")
        } catch {
            fail("Mic error: \(error.localizedDescription)")
        }
    }

    private func cancel() {
        _ = recorder.stop()
        recordingSince = nil
        setIcon(recording: false)
        pill.hide()
    }

    private func finish(_ mode: Hotkey.Mode) {
        setIcon(recording: false)
        guard recordingSince != nil else { return }
        recordingSince = nil
        let released = Date()
        guard let clip = recorder.stop() else {
            // Logged so a dead or wrong mic shows up as a pattern instead of failing silently.
            Timings.log(["event": "no_speech", "peak_rms": Int(recorder.peakRMS), "mic": AVCaptureDevice.default(for: .audio)?.localizedName ?? "?"])
            flash(recorder.peakRMS < 50 ? "No sound from mic" : "Didn't catch that")
            return
        }
        pill.show("Thinking…")
        let useCleanup = cleanupOn

        Task {
            var log: [String: Any] = ["mode": mode == .paste ? "paste" : "note",
                                      "audio_s": round(clip.seconds * 100) / 100,
                                      "raw_audio_s": round(clip.rawSeconds * 100) / 100,
                                      "stt_model": groq.sttModel]
            do {
                let t0 = Date()
                let raw = try await groq.transcribe(wav: clip.wav)
                log["stt_ms"] = ms(since: t0)
                log["raw_chars"] = raw.count
                var text = raw
                if useCleanup, !raw.isEmpty {
                    let t1 = Date()
                    do {
                        text = try await groq.cleanup(raw)
                        log["cleanup_ms"] = ms(since: t1)
                        log["cleanup_model"] = groq.lastCleanupModel
                    } catch {
                        // Fallback: raw transcript is better than nothing.
                        log["cleanup_error"] = String(error.localizedDescription.prefix(160))
                    }
                }
                log["out_chars"] = text.count
                if EvalClips.on { EvalClips.save(wav: clip.wav, raw: raw, cleaned: text) }
                if groq.retries > 0 { log["retries"] = groq.retries; log["retry_reason"] = groq.lastRetryReason }
                groq.retries = 0; groq.lastRetryReason = nil
                let final = text
                await MainActor.run {
                    self.pill.hide()
                    guard !final.isEmpty else { return }
                    if mode == .paste {
                        Paster.paste(final)
                    } else {
                        do { try NoteWriter.append(final); self.flash("Saved to notes") }
                        catch { self.fail("Could not save note: \(error.localizedDescription)") }
                    }
                }
                log["total_ms"] = ms(since: released)
            } catch {
                log["error"] = error.localizedDescription
                await MainActor.run { self.fail(error.localizedDescription) }
            }
            Timings.log(log)
        }
    }

    private func ms(since d: Date) -> Int { Int(Date().timeIntervalSince(d) * 1000) }

    private func flash(_ text: String) {
        pill.show(text)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { self.pill.hide() }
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
        let name = recording ? "mic.fill" : "waveform"
        status.button?.image = NSImage(systemSymbolName: name, accessibilityDescription: "KehDo")
    }

    private func buildMenu() {
        let m = NSMenu()
        let hint = NSMenuItem(title: "Hold right Alt/⌥ to dictate · right Ctrl for a note", action: nil, keyEquivalent: "")
        hint.isEnabled = false
        m.addItem(hint)
        if !AXIsProcessTrusted() {
            let warn = NSMenuItem(title: "⚠︎ Grant Accessibility + Input Monitoring…", action: #selector(openPrivacy), keyEquivalent: "")
            warn.target = self
            m.addItem(warn)
        }
        m.addItem(.separator())
        let clean = NSMenuItem(title: "AI cleanup", action: #selector(toggleCleanup), keyEquivalent: "")
        clean.state = cleanupOn ? .on : .off
        clean.target = self
        m.addItem(clean)
        let login = NSMenuItem(title: "Open at login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        login.target = self
        m.addItem(login)
        let eval = NSMenuItem(title: "Record evaluation clips", action: #selector(toggleEval), keyEquivalent: "")
        eval.state = EvalClips.on ? .on : .off
        eval.target = self
        m.addItem(eval)
        for (title, sel) in [("Set Groq API key…", #selector(askForKey)),
                             ("Open notes folder", #selector(openNotes)),
                             ("Open timings log", #selector(openTimings))] {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: ""); i.target = self; m.addItem(i)
        }
        m.addItem(.separator())
        m.addItem(NSMenuItem(title: "Quit KehDo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        status.menu = m
    }

    @objc private func toggleCleanup() { cleanupOn.toggle(); buildMenu() }

    @objc private func toggleLogin() {
        let svc = SMAppService.mainApp
        do { if svc.status == .enabled { try svc.unregister() } else { try svc.register() } }
        catch { fail("Could not change login item: \(error.localizedDescription)") }
        buildMenu()
    }

    @objc private func toggleEval() { EvalClips.on.toggle(); buildMenu() }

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

    @objc private func askForKey() {
        let a = NSAlert()
        a.messageText = "Groq API key"
        a.informativeText = "Free at console.groq.com/keys. Stored in your macOS Keychain, never in a file."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        field.placeholderString = "gsk_…"
        a.accessoryView = field
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        a.window.initialFirstResponder = field
        if a.runModal() == .alertFirstButtonReturn {
            let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty { Keychain.set(key) }
        }
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
