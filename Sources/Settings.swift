import Foundation

/// User preferences over UserDefaults. Read at call time so changes in the Settings window apply to the next dictation.
enum Settings {
    private static let d = UserDefaults.standard

    static var cleanup: Bool {
        get { d.object(forKey: "cleanup") as? Bool ?? true }
        set { d.set(newValue, forKey: "cleanup") }
    }
    /// Apple voice processing on the mic: noise suppression, echo cancellation, auto gain.
    static var noiseReduction: Bool {
        get { d.object(forKey: "noiseReduction") as? Bool ?? false }
        set { d.set(newValue, forKey: "noiseReduction") }
    }
    static var notesFolder: String? {
        get { d.string(forKey: "notesFolder") }
        set { d.set(newValue, forKey: "notesFolder") }
    }
    static var vocabulary: String {
        get { d.string(forKey: "vocabulary") ?? "" }
        set { d.set(newValue, forKey: "vocabulary") }
    }
    /// Where dictation runs. Auto uses Groq and switches to this Mac when Groq is unreachable or out of quota.
    enum Mode: String, CaseIterable {
        case online, auto, local
        var title: String {
            switch self {
            case .online: return "Online (Groq)"
            case .auto: return "Auto (Groq, then this Mac)"
            case .local: return "Local (this Mac only)"
            }
        }
    }
    static var mode: Mode {
        get { d.string(forKey: "mode").flatMap(Mode.init) ?? .online }
        set { d.set(newValue.rawValue, forKey: "mode") }
    }
    /// The language spoken alongside English. A speech model hears the other one as nonsense, so Auto picks one per phrase.
    enum Language: String, CaseIterable {
        case hindi, telugu, auto
        var title: String {
            switch self {
            case .hindi: return "Hindi + English"
            case .telugu: return "Telugu + English"
            case .auto: return "Auto (Hindi, Telugu, English)"
            }
        }
    }
    static var language: Language {
        get { d.string(forKey: "language").flatMap(Language.init) ?? .hindi }
        set { d.set(newValue.rawValue, forKey: "language") }
    }
    /// `sttModel` value for speech-to-text on this Mac; any other value is a Groq model.
    static let onMac = "tinyasr"
    static var sttModel: String {
        get { d.string(forKey: "sttModel") ?? onMac }
        set { d.set(newValue, forKey: "sttModel") }
    }
    static var cleanupModel: String {
        get { d.string(forKey: "cleanupModel") ?? "qwen/qwen3.8-27b" }
        set { d.set(newValue, forKey: "cleanupModel") }
    }
    /// Read-aloud voice identifier; nil means Rishi (Indian English).
    static var speechVoice: String? {
        get { d.string(forKey: "speechVoice") }
        set { d.set(newValue, forKey: "speechVoice") }
    }
    /// AVSpeechUtterance rate, 0...1; 0.5 is normal speed (shown as 1.0×).
    static var speechRate: Float {
        get { d.object(forKey: "speechRate") as? Float ?? 0.5 }
        set { d.set(newValue, forKey: "speechRate") }
    }
    /// "gemini" (natural, online) or "apple" (offline). Apple is also the backup when Gemini can't answer.
    static var speechEngine: String {
        get { d.string(forKey: "speechEngine") ?? "gemini" }
        set { d.set(newValue, forKey: "speechEngine") }
    }
    static var geminiVoice: String {
        get { d.string(forKey: "geminiVoice") ?? "Puck" }
        set { d.set(newValue, forKey: "geminiVoice") }
    }
    static var onboarded: Bool {
        get { d.bool(forKey: "onboarded") }
        set { d.set(newValue, forKey: "onboarded") }
    }

    /// Comma or newline separated, trimmed, deduped, capped so the STT prompt stays small.
    static var vocabularyWords: [String] {
        var seen = Set<String>(), out: [String] = []
        for w in vocabulary.split(whereSeparator: { $0 == "," || $0.isNewline }) {
            let t = w.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty, seen.insert(t).inserted { out.append(t) }
            if out.count == 60 { break }
        }
        return out
    }
}
