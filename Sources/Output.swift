import Cocoa
import Security

/// Puts text into the focused app: clipboard + synthetic Cmd-V, then restores the old clipboard.
enum Paster {
    /// The app that got the last paste, until the user types or clicks: the cursor is then still right after our text.
    private static var cursorAfterPaste: pid_t?
    static func userActed() { cursorAfterPaste = nil }

    static func paste(_ dictated: String) {
        let target = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // Back-to-back dictations would otherwise run together: "theek hai.Kal milte hain."
        let text = target != nil && target == cursorAfterPaste ? " " + dictated : dictated
        cursorAfterPaste = target
        let pb = NSPasteboard.general
        let saved: [NSPasteboardItem] = (pb.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for t in item.types { if let d = item.data(forType: t) { copy.setData(d, forType: t) } }
            return copy
        }
        pb.clearContents()
        pb.setString(text, forType: .string)
        let changeAfterOurs = pb.changeCount
        ClipboardWatch.ownChange()

        let src = CGEventSource(stateID: .combinedSessionState)
        let v: CGKeyCode = 9
        let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)

        // Give the target app time to read the clipboard before we put the old contents back.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            guard pb.changeCount == changeAfterOurs else { return } // user copied something meanwhile
            pb.clearContents()
            if !saved.isEmpty { pb.writeObjects(saved) }
            ClipboardWatch.ownChange()
        }
    }
}

/// Appends a cleaned note to today's file in the notes folder (LifeOS inbox by default).
enum NoteWriter {
    static var folder: URL {
        if let custom = Settings.notesFolder {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let lifeos = home.appendingPathComponent("LifeOS/00_Inbox")
        if FileManager.default.fileExists(atPath: lifeos.path) { return lifeos.appendingPathComponent("voice") }
        return home.appendingPathComponent("Documents/KehDo Notes")
    }

    @discardableResult
    static func append(_ text: String, date: Date = Date()) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let day = DateFormatter(); day.dateFormat = "yyyy-MM-dd"
        let time = DateFormatter(); time.dateFormat = "HH:mm"
        let file = folder.appendingPathComponent("\(day.string(from: date)).md")
        var entry = "\n### \(time.string(from: date))\n\n\(text)\n"
        if !fm.fileExists(atPath: file.path) { entry = "# Voice notes — \(day.string(from: date))\n" + entry }
        let h = try? FileHandle(forWritingTo: file)
        if let h { h.seekToEndOfFile(); h.write(entry.data(using: .utf8)!); h.closeFile() }
        else { try entry.write(to: file, atomically: true, encoding: .utf8) }
        return file
    }
}

enum Keychain {
    static let service = "com.tatavarthitarun.KehDo"
    static let groq = "groq-api-key", gemini = "gemini-api-key"
    private static var cached: [String: String] = [:]

    static func get(_ account: String = groq) -> String? {
        // Shows the app as a new user sees it: `defaults write com.tatavarthitarun.KehDo debugNoKey -bool true`.
        if UserDefaults.standard.bool(forKey: "debugNoKey") { return nil }
        if let v = cached[account] { return v }
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                kSecAttrAccount as String: account, kSecReturnData as String: true]
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        let v = String(decoding: d, as: UTF8.self)
        cached[account] = v
        return v
    }

    static func set(_ key: String, account: String = groq) {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
                                   kSecAttrAccount as String: account]
        SecItemDelete(base as CFDictionary)
        var add = base; add[kSecValueData as String] = Data(key.utf8)
        SecItemAdd(add as CFDictionary, nil)
        cached[account] = key
    }
}

/// One JSON line per dictation: how long each stage took. No text is logged, only lengths.
enum Timings {
    static let file: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/KehDo")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("timings.jsonl")
    }()

    static func log(_ fields: [String: Any]) {
        var f = fields; f["at"] = ISO8601DateFormatter().string(from: Date())
        guard var line = try? JSONSerialization.data(withJSONObject: f, options: [.sortedKeys]) else { return }
        line.append(0x0A)
        if let h = try? FileHandle(forWritingTo: file) { h.seekToEndOfFile(); h.write(line); h.closeFile() }
        else { try? line.write(to: file) }
    }
}

/// While on, every dictation also saves its audio and both transcripts for the harness.
/// Clips are numbered in order so they line up with the lines of harness/script.txt.
enum EvalClips {
    static var on: Bool {
        get { UserDefaults.standard.bool(forKey: "evalClips") && folder != nil }
        set { UserDefaults.standard.set(newValue, forKey: "evalClips") }
    }

    /// Chosen by the user the first time clips are turned on; there is no default folder.
    static var folder: URL? {
        get {
            guard let p = UserDefaults.standard.string(forKey: "evalFolder"), !p.isEmpty else { return nil }
            return URL(fileURLWithPath: (p as NSString).expandingTildeInPath)
        }
        set { UserDefaults.standard.set(newValue?.path, forKey: "evalFolder") }
    }

    static var next: Int {
        guard let folder else { return 1 }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return files.filter { $0.hasSuffix(".wav") }.count + 1
    }

    static func save(wav: Data, raw: String, cleaned: String) {
        guard let folder else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let id = String(format: "%03d", next)
        try? wav.write(to: folder.appendingPathComponent("\(id).wav"))
        let meta: [String: Any] = ["raw": raw, "cleaned": cleaned]
        if let d = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted]) {
            try? d.write(to: folder.appendingPathComponent("\(id).app.json"))
        }
    }
}

/// Dictations whose upload failed, kept so the audio is never lost. Audio and mode only, no text.
enum FailedClips {
    static let maxKept = 5
    static let folder: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/KehDo/failed")

    static func save(wav: Data, mode: String) -> URL? {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let url = folder.appendingPathComponent("\(stamp).wav")
            try wav.write(to: url)
            try? JSONSerialization.data(withJSONObject: ["mode": mode]).write(to: sidecar(url))
            prune()
            return url
        } catch { return nil }
    }

    static func sidecar(_ wav: URL) -> URL { wav.deletingPathExtension().appendingPathExtension("json") }

    /// Newest first (timestamp names sort chronologically).
    static func all() -> [URL] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "wav" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static var newest: URL? { all().first }

    static func mode(of wav: URL) -> String {
        guard let d = try? Data(contentsOf: sidecar(wav)),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let m = j["mode"] as? String else { return "paste" }
        return m
    }

    static func delete(_ wav: URL) {
        try? FileManager.default.removeItem(at: wav)
        try? FileManager.default.removeItem(at: sidecar(wav))
    }

    private static func prune() { for old in all().dropFirst(maxKept) { delete(old) } }
}
