import Cocoa
import AVFoundation

/// Reads selected text aloud. Gemini (natural, online) when chosen and a key is saved; Apple's on-device
/// voice otherwise, and as the backup when Gemini fails partway (no internet, both free limits used).
final class Speaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synth = AVSpeechSynthesizer()
    private let gemini = GeminiSpeech()
    var onStart: (() -> Void)?
    var onFinish: (() -> Void)?
    /// Short status for the pill when the backup voice takes over.
    var onNotice: ((String) -> Void)?
    /// Engine used, first-audio time and fallback, for the timings log (no text).
    var onReport: (([String: Any]) -> Void)?

    var isSpeaking: Bool { synth.isSpeaking || gemini.isActive }

    override init() {
        super.init()
        synth.delegate = self
        gemini.onStart = { [weak self] in self?.onStart?() }
        gemini.onFinish = { [weak self] in
            guard let self else { return }
            self.onReport?(["engine": "gemini", "model": self.gemini.modelUsed ?? "?", "first_audio_ms": self.gemini.firstAudioMs ?? -1])
            self.onFinish?()
        }
        gemini.onFallback = { [weak self] rest, error in
            guard let self else { return }
            self.onReport?(["engine": "gemini", "fallback": String(String(describing: error).prefix(80))])
            self.onNotice?(Self.reason(error))
            self.speakApple(rest)
        }
    }

    func speak(_ text: String) {
        stop()
        if Settings.speechEngine == "gemini", GeminiSpeech.anyAvailable, let key = Keychain.get(Keychain.gemini) {
            gemini.speak(text, key: key)
        } else {
            speakApple(text)
        }
    }

    private func speakApple(_ text: String) {
        let u = AVSpeechUtterance(string: text)
        u.voice = Self.voice(Settings.speechVoice)
        u.rate = Settings.speechRate
        synth.speak(u)
    }

    func stop() {
        gemini.stop()
        if synth.isSpeaking { synth.stopSpeaking(at: .immediate) }
    }

    private static func reason(_ error: Error) -> String {
        if case GeminiSpeech.Failure.allLimited = error { return "Gemini daily limit used, offline voice" }
        if case GeminiSpeech.Failure.http(let c) = error, c == 400 || c == 403 { return "Gemini key problem, offline voice" }
        if error is URLError { return "No internet, offline voice" }
        return "Gemini error, offline voice"
    }

    func speechSynthesizer(_ s: AVSpeechSynthesizer, didStart u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.onStart?() }
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.onFinish?() }
    }
    func speechSynthesizer(_ s: AVSpeechSynthesizer, didCancel u: AVSpeechUtterance) {
        DispatchQueue.main.async { self.onFinish?() }
    }

    /// Saved voice identifier, else Rishi (Indian English), else the system default.
    static func voice(_ id: String?) -> AVSpeechSynthesisVoice? {
        if let id, let v = AVSpeechSynthesisVoice(identifier: id) { return v }
        let all = AVSpeechSynthesisVoice.speechVoices()
        return all.filter { $0.name == "Rishi" }.max { $0.quality.rawValue < $1.quality.rawValue }
            ?? AVSpeechSynthesisVoice(language: "en-IN")
    }

    /// English and Hindi voices for the picker, best quality first. Novelty voices are left out.
    static var choices: [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices()
            .filter { ($0.language.hasPrefix("en") || $0.language.hasPrefix("hi")) && !isNovelty($0) }
            .sorted { a, b in
                let ai = a.language.hasSuffix("IN"), bi = b.language.hasSuffix("IN")
                if ai != bi { return ai }
                if a.quality != b.quality { return a.quality.rawValue > b.quality.rawValue }
                return a.name < b.name
            }
    }

    private static func isNovelty(_ v: AVSpeechSynthesisVoice) -> Bool {
        if #available(macOS 14.0, *) { return v.voiceTraits.contains(.isNoveltyVoice) }
        return false
    }

    static func label(_ v: AVSpeechSynthesisVoice) -> String {
        let q: String
        switch v.quality {
        case .premium: q = " · Premium"
        case .enhanced: q = " · Enhanced"
        default: q = ""
        }
        return "\(v.name) (\(v.language))\(q)"
    }
}

/// Notes when something else copied to the clipboard, so a tap with no selection can read what was just
/// copied. Terminal apps like Claude Code draw their own selection and copy it on select, so there is
/// no selection to ask for. KehDo's own clipboard writes (paste, restore) are marked and ignored.
enum ClipboardWatch {
    private static var seen = NSPasteboard.general.changeCount
    private static var lastExternal: Date?
    private static var timer: Timer?

    static func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
            let c = NSPasteboard.general.changeCount
            if c != seen { seen = c; lastExternal = Date() }
        }
    }

    /// Call right after KehDo itself writes to the clipboard.
    static func ownChange() { seen = NSPasteboard.general.changeCount }

    /// Text copied by another app within the last `seconds`.
    static func recent(_ seconds: TimeInterval = 20) -> String? {
        let c = NSPasteboard.general.changeCount
        if c != seen { seen = c; lastExternal = Date() }  // copied since the last poll
        guard let t = lastExternal, Date().timeIntervalSince(t) < seconds else { return nil }
        return NSPasteboard.general.string(forType: .string)
    }
}

/// Gets the text selected in the frontmost app. Accessibility first; apps that don't expose it
/// (Chrome pages, Electron, some terminals) get a synthetic Cmd-C, and the clipboard is restored after.
/// Last resort: text copied in the last 20 seconds (copy-on-select terminals, or Cmd-C then tap).
enum Selection {
    static func read(_ done: @escaping (String?) -> Void) {
        if let t = viaAccessibility(), !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            Timings.log(["event": "selection", "via": "ax", "chars": t.count])
            done(t); return
        }
        viaCopy(done)
    }

    /// Asks the frontmost app first: the system-wide lookup fails in some apps (Terminal returns
    /// kAXErrorCannotComplete), while the app's own focused element answers.
    private static func viaAccessibility() -> String? {
        var roots: [AXUIElement] = []
        if let app = NSWorkspace.shared.frontmostApplication { roots.append(AXUIElementCreateApplication(app.processIdentifier)) }
        roots.append(AXUIElementCreateSystemWide())
        for root in roots {
            var focused: CFTypeRef?
            guard AXUIElementCopyAttributeValue(root, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
                  let el = focused else { continue }
            var value: CFTypeRef?
            if AXUIElementCopyAttributeValue(el as! AXUIElement, kAXSelectedTextAttribute as CFString, &value) == .success,
               let t = value as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return t }
        }
        return nil
    }

    private static func viaCopy(_ done: @escaping (String?) -> Void) {
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        let recent = ClipboardWatch.recent()
        let before = pb.changeCount
        let src = CGEventSource(stateID: .combinedSessionState)
        let c: CGKeyCode = 8
        let down = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: c, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard pb.changeCount != before else { // nothing selected: use a fresh copy, if any
                Timings.log(["event": "selection", "via": "recent_copy", "chars": recent?.count ?? -1])
                done(recent); return
            }
            let text = pb.string(forType: .string)
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
            ClipboardWatch.ownChange()
            Timings.log(["event": "selection", "via": "cmd_c", "chars": text?.count ?? -1])
            done(text)
        }
    }
}
