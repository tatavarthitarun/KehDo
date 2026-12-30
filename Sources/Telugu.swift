import Foundation

/// What was heard, split where the language changes. English counts as part of the language around it.
struct Transcript {
    enum Language { case hindi, telugu }
    var parts: [(text: String, language: Language)]
    var text: String { parts.map(\.text).filter { !$0.isEmpty }.joined(separator: " ") }

    init(parts: [(text: String, language: Language)]) { self.parts = parts }
    /// Whisper returns one text; its script tells which language it heard.
    init(whisper text: String) {
        parts = [(Telugu.romanize(text), Settings.language == .telugu || Telugu.isWritten(in: text) ? .telugu : .hindi)]
    }
}

/// Telugu script to everyday Roman spelling ("నేను రేపు వస్తాను" -> "nenu repu vastaanu"). Telugu is written as it
/// sounds, so rules get this right where the small cleanup model misspells words.
enum Telugu {
    static func isWritten(in text: String) -> Bool { text.unicodeScalars.contains { (0x0C00...0x0C7F).contains($0.value) } }

    static func romanize(_ text: String) -> String {
        guard isWritten(in: text) else { return text }
        return text.split(separator: " ", omittingEmptySubsequences: false).map { word(String($0)) }.joined(separator: " ")
    }

    private static func word(_ w: String) -> String {
        guard isWritten(in: w),
              let latin = w.replacingOccurrences(of: "\u{200C}", with: "")
                .applyingTransform(StringTransform("Telugu-Latin"), reverse: false)?.precomposedStringWithCanonicalMapping else { return w }
        var out = ""
        let letters = Array(latin)
        for (i, c) in letters.enumerated() {
            let next = i + 1 < letters.count ? letters[i + 1] : nil
            // People shorten a long vowel at the end ("vasta"), except in one-syllable words ("nee", "naa").
            let short = (next == nil || !next!.isLetter) && out.contains { "aeiou".contains($0) }
            switch c {
            case "ā": out += short ? "a" : "aa"
            case "ī": out += short ? "i" : "ee"
            case "ū": out += short ? "u" : "oo"
            case "'": break  // added by the transform ("am'ma") or left over from TinyASR
            case "ē": out += "e"
            case "ō": out += "o"
            // The nasal dot takes the sound of the letter after it.
            case "ṁ", "ṃ": out += next == nil || !next!.isLetter || "pbm".contains(next!) ? "m" : "n"
            case "c": out += next == "c" ? "c" : next == "h" ? "c" : "ch"
            case "ś", "ṣ": out += "sh"
            case "r̥", "ṛ": out += "ru"
            default: out += String(c).folding(options: .diacriticInsensitive, locale: nil)
            }
        }
        return out
    }
}
