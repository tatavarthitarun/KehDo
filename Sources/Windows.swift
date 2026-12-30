import SwiftUI
import AVFoundation
import ServiceManagement

private let accent = Color(red: 0xE8 / 255, green: 0x59 / 255, blue: 0x0C / 255)

/// Brand ink. `inkText` is the lighter variant for ink-coloured text on the window background in dark mode.
private let ink = Color(red: 0x1F / 255, green: 0x3A / 255, blue: 0x93 / 255)
private let inkText = Color(nsColor: NSColor(name: nil) { a in
    a.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(srgbRed: 0x7D / 255, green: 0x9B / 255, blue: 0xFF / 255, alpha: 1)
        : NSColor(srgbRed: 0x1F / 255, green: 0x3A / 255, blue: 0x93 / 255, alpha: 1)
})

private func openPrivacy(_ pane: String) {
    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
}

/// Live permission state, polled while a window is open because macOS gives no callback when the user flips a switch.
final class PermissionStatus: ObservableObject {
    static let shared = PermissionStatus()
    @Published var mic = false
    @Published var accessibility = false
    @Published var inputMonitoring = false
    @Published var keySaved = false
    private var timer: Timer?


    func refresh() {
        mic = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        accessibility = AXIsProcessTrusted()
        inputMonitoring = CGPreflightListenEventAccess()
        keySaved = Keychain.get() != nil
    }

    func startPolling() {
        refresh()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            if WindowController.anyVisible { self.refresh() } else { t.invalidate(); self.timer = nil }
        }
    }

    func fixMic() {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { _ in DispatchQueue.main.async { self.refresh() } }
        } else {
            openPrivacy("Privacy_Microphone")
        }
    }
    func fixAccessibility() { openPrivacy("Privacy_Accessibility") }
    func fixInputMonitoring() { _ = CGRequestListenEventAccess(); openPrivacy("Privacy_ListenEvent") }
}

/// Creates its window once and reuses it. The app is an accessory (no Dock icon), so it must activate itself to take keyboard focus.
final class WindowController {
    static let welcome = WindowController(title: "Welcome to KehDo", view: AnyView(WelcomeView()), size: nil)
    static let settings = WindowController(title: "KehDo Settings", view: AnyView(SettingsView()), size: NSSize(width: 680, height: 460))
    private static let all = [welcome, settings]
    /// Keeps the Settings "Test" voice alive while it speaks.
    static var testSpeaker: Speaker?
    static var anyVisible: Bool { all.contains { $0.window?.isVisible == true } }

    private let title: String, view: AnyView, size: NSSize?
    private var window: NSWindow?

    private init(title: String, view: AnyView, size: NSSize?) { self.title = title; self.view = view; self.size = size }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: view)
            if size == nil { host.sizingOptions = [.preferredContentSize] }  // the window follows its content
            let w = NSWindow(contentViewController: host)
            w.title = title
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.setContentSize(size ?? NSSize(width: 520, height: host.view.fittingSize.height))
            w.center()
            window = w
        }
        PermissionStatus.shared.startPolling()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func close() { window?.close() }
}

// MARK: shared pieces

/// Solid accent button. Drawn by hand so it stays orange whether or not the window is key
/// (system prominent buttons turn grey in an inactive window, and this app is an accessory).
private struct AccentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .foregroundColor(.white)
            .padding(.horizontal, 12).padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 6).fill(accent.opacity(enabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)))
    }
}

private struct AppIconImage: View {
    let size: CGFloat
    var body: some View {
        Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: size, height: size)
    }
}

private struct StatusRow: View {
    let title: String, ok: Bool, button: String, prominent: Bool, action: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle")
                .foregroundColor(ok ? .green : .orange)
            Text(title).font(.system(size: 13))
            Spacer()
            if !ok {
                if prominent { Button(button, action: action).buttonStyle(AccentButtonStyle()) }
                else { Button(button, action: action).buttonStyle(.bordered) }
            }
        }
    }
}

private struct Box<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.system(size: 13, weight: .semibold))
            VStack(alignment: .leading, spacing: 8) { content }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .controlBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color(nsColor: .separatorColor)))
        }
    }
}

private struct Hint: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 11)).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true) }
}

private struct KeyEntry: View {
    @ObservedObject var status = PermissionStatus.shared
    let prominent: Bool
    var saved: () -> Void = {}
    @State private var key = ""
    @State private var checking = false
    @State private var problem: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                Text("1. Open")
                Link("console.groq.com/keys", destination: URL(string: "https://console.groq.com/keys")!)
                Text("and sign in or make a free account.")
            }
            Text("2. Click Create API Key, give it any name, such as KehDo, and create it.")
            Text("3. Copy the key straight away, because Groq shows it only once. It starts with gsk_.")
            Text("4. Paste it here:")
            HStack {
                SecureField("gsk_…", text: $key).textFieldStyle(.roundedBorder).onSubmit(save)
                if prominent { Button(label, action: save).buttonStyle(AccentButtonStyle()).disabled(blocked) }
                else { Button(label, action: save).buttonStyle(.bordered).disabled(blocked) }
            }
            if let problem { Text(problem).font(.system(size: 11)).foregroundColor(.orange) }
            Hint("The key is kept in your Mac's Keychain. Never share it with anyone.")
        }
        .font(.system(size: 12))
        .fixedSize(horizontal: false, vertical: true)
    }
    private var label: String { checking ? "Checking…" : "Save" }
    private var trimmed: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var blocked: Bool { trimmed.isEmpty || checking }
    private func save() {
        guard !blocked else { return }
        let entered = trimmed
        checking = true
        problem = nil
        Task { @MainActor in
            problem = await Groq.problem(with: entered)
            checking = false
            guard problem == nil else { return }
            Keychain.set(entered)
            key = ""
            status.refresh()
            saved()
        }
    }
}

/// Download, progress and state of the on-device cleanup model.
private struct LocalCleanup: View {
    @ObservedObject private var gemma = GemmaDownload.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
    }
    @ViewBuilder private var content: some View {
        let size = ByteCountFormatter.string(fromByteCount: GemmaFiles.totalBytes, countStyle: .file)
        if let f = gemma.fraction {
            HStack {
                ProgressView(value: f).tint(accent)
                Text("\(Int(f * 100))%").font(.system(size: 12).monospacedDigit()).frame(width: 40)
                Button("Cancel") { gemma.cancel() }
            }
            Hint("Downloading the cleanup model (\(size)). You can close this window.")
        } else if gemma.ready {
            HStack {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                Text("Local cleanup is ready").font(.system(size: 13))
                Spacer()
                Button("Delete model") { gemma.delete() }
            }
            Hint("Uses about 5 GB of memory while you dictate on this Mac and frees it after \(Local.idleMinutes) idle minutes. When memory is short, KehDo pastes the raw text.")
        } else {
            Button("Download cleanup model (\(size))") { gemma.start() }.buttonStyle(AccentButtonStyle())
            Hint(gemma.error ?? "Until it is downloaded, text from this Mac is pasted raw: filler words stay and Hindi comes out in Devanagari.")
        }
    }
}

private struct PermissionRows: View {
    @ObservedObject var s = PermissionStatus.shared
    /// Which row gets the highlighted button; nil in Settings where nothing is highlighted.
    var firstOpen: String? = nil
    var includeMic = true
    var body: some View {
        if includeMic { StatusRow(title: "Microphone", ok: s.mic, button: "Allow", prominent: firstOpen == "mic", action: s.fixMic) }
        StatusRow(title: "Accessibility (to paste)", ok: s.accessibility, button: "Open Settings", prominent: firstOpen == "ax", action: s.fixAccessibility)
        StatusRow(title: "Input Monitoring (to hear the hotkey)", ok: s.inputMonitoring, button: "Open Settings", prominent: firstOpen == "im", action: s.fixInputMonitoring)
        if !s.accessibility || !s.inputMonitoring { Hint("If KehDo is not in the list, click + and choose it from Applications.") }
    }
}

// MARK: welcome

private enum StepState { case done, current, pending }

private struct StepMark: View {
    let state: StepState
    var body: some View {
        switch state {
        case .done: Image(systemName: "checkmark.circle.fill").font(.system(size: 18)).foregroundColor(.green)
        case .current: Circle().stroke(accent, lineWidth: 2).frame(width: 18, height: 18)
        case .pending: Circle().stroke(Color.secondary.opacity(0.45), lineWidth: 2).frame(width: 18, height: 18)
        }
    }
}

/// One checklist row: status mark, title, right-aligned action, optional content underneath.
private struct ChecklistRow<Trailing: View, Extra: View>: View {
    let state: StepState, title: String
    @ViewBuilder let trailing: Trailing
    @ViewBuilder let extra: Extra
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                StepMark(state: state)
                Text(title).font(.system(size: 13))
                Spacer()
                trailing
            }
            extra.padding(.leading, 28)
        }
        .padding(.vertical, 10)
    }
}

private struct WelcomeView: View {
    @ObservedObject var s = PermissionStatus.shared
    @ObservedObject private var gemma = GemmaDownload.shared
    @State private var tryText = ""
    @State private var onMac = Settings.mode == .local

    /// A running download counts: the user can finish the other steps meanwhile.
    private var cleanupDone: Bool { onMac ? gemma.ready || gemma.fraction != nil : s.keySaved }

    /// The first unfinished step; "done" once cleanup and all three permissions are in place.
    private var firstOpen: String {
        if !cleanupDone { return "cleanup" }
        if !s.mic { return "mic" }
        if !s.accessibility { return "ax" }
        if !s.inputMonitoring { return "im" }
        return "done"
    }
    private var allDone: Bool { firstOpen == "done" }

    private func finish() { Settings.onboarded = true; WindowController.welcome.close() }

    private func state(_ id: String, done: Bool) -> StepState { done ? .done : (firstOpen == id ? .current : .pending) }

    @ViewBuilder private func action(_ title: String, id: String, run: @escaping () -> Void) -> some View {
        if firstOpen == id { Button(title, action: run).buttonStyle(AccentButtonStyle()) }
        else { Button(title, action: run).buttonStyle(.bordered) }
    }

    private var devanagari: Font {
        NSFont(name: "KohinoorDevanagari-Semibold", size: 34) != nil
            ? .custom("KohinoorDevanagari-Semibold", size: 34) : .system(size: 34, weight: .semibold)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                AppIconImage(size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\u{0915}\u{0939} \u{0926}\u{094B}").font(devanagari).foregroundColor(.white)
                    Text("KehDo · just say it").font(.system(size: 12)).foregroundColor(.white.opacity(0.8))
                }
                Spacer()
            }
            .padding(20)
            .frame(maxWidth: .infinity)
            .background(ink)

            VStack(alignment: .leading, spacing: 0) {
                ChecklistRow(state: state("cleanup", done: cleanupDone), title: "Text cleanup") {
                    Picker("", selection: Binding(get: { onMac }, set: { onMac = $0; Settings.mode = $0 ? .local : .online })) {
                        Text("Online, free Groq key").tag(false)
                        Text("On this Mac, no account").tag(true)
                    }.pickerStyle(.segmented).labelsHidden().fixedSize()
                } extra: {
                    VStack(alignment: .leading, spacing: 8) {
                        Hint("KehDo hears your voice on this Mac. A second step removes filler words and fixes punctuation: choose where that runs.")
                        if onMac { LocalCleanup() }
                        else if s.keySaved { Text("Groq key saved in your Keychain").font(.system(size: 12)).foregroundColor(.secondary) }
                        else { KeyEntry(prominent: firstOpen == "cleanup") }
                    }
                }
                Divider()
                ChecklistRow(state: state("mic", done: s.mic), title: "Microphone") {
                    if !s.mic { action("Allow", id: "mic", run: s.fixMic) }
                } extra: { EmptyView() }
                Divider()
                ChecklistRow(state: state("ax", done: s.accessibility), title: "Accessibility (to paste)") {
                    if !s.accessibility { action("Open Settings", id: "ax", run: s.fixAccessibility) }
                } extra: { EmptyView() }
                Divider()
                ChecklistRow(state: state("im", done: s.inputMonitoring), title: "Input Monitoring (to hear the hotkey)") {
                    if !s.inputMonitoring { action("Open Settings", id: "im", run: s.fixInputMonitoring) }
                } extra: { EmptyView() }
                Divider()
                ChecklistRow(state: allDone ? .current : .pending, title: "Try it") { EmptyView() } extra: { EmptyView() }
                if !s.accessibility || !s.inputMonitoring {
                    Hint("If KehDo is not in the list, click + and choose it from Applications.").padding(.bottom, 8)
                }
                TextEditor(text: $tryText)
                    .font(.system(size: 13))
                    .frame(height: 60)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                Hint("Click here, hold right Alt and say hello. Hold right Ctrl to save a note.").padding(.top, 6)

                HStack {
                    Hint(onMac ? "Everything stays on this Mac." : "Your voice stays on this Mac. Only the text goes to Groq.")
                    Spacer()
                    if allDone {
                        Button("Done", action: finish).buttonStyle(AccentButtonStyle()).keyboardShortcut(.defaultAction)
                    } else {
                        Button("Done", action: finish).buttonStyle(.bordered)
                    }
                }
                .padding(.top, 14)
            }
            .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 16)
        }
        .frame(width: 520)
        .onAppear { s.refresh() }
    }
}

// MARK: settings

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General", words = "Words", models = "Models", permissions = "Permissions", about = "About"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .words: return "text.book.closed"
        case .models: return "cpu"
        case .permissions: return "lock.shield"
        case .about: return "info.circle"
        }
    }
}

private struct SettingsView: View {
    @ObservedObject var s = PermissionStatus.shared
    @State private var tab: SettingsTab? = .general
    @State private var cleanup = Settings.cleanup
    @State private var noise = Settings.noiseReduction
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var notesPath = NoteWriter.folder.path
    @State private var vocab = Settings.vocabulary
    @State private var mode = Settings.mode
    @State private var language = Settings.language
    @State private var stt = Settings.sttModel
    @State private var cleanupModel = Settings.cleanupModel
    @State private var voice = Speaker.voice(Settings.speechVoice)?.identifier ?? ""
    @State private var rate = Settings.speechRate
    @State private var engine = Settings.speechEngine
    @State private var gVoice = Settings.geminiVoice
    @State private var geminiKey = ""
    @State private var geminiKeySaved = Keychain.get(Keychain.gemini) != nil
    @State private var replacingGemini = false
    @State private var replacingKey = false
    @State private var loginError: String?

    var body: some View {
        HStack(spacing: 0) {
            // Plain buttons, not List(selection:): a data-driven List selects by `id` (String),
            // so a SettingsTab? binding never changed and clicks did nothing.
            VStack(alignment: .leading, spacing: 2) {
                ForEach(SettingsTab.allCases) { t in
                    let on = (tab ?? .general) == t
                    Button { tab = t } label: {
                        Label(t.rawValue, systemImage: t.symbol)
                            .font(.system(size: 13, weight: on ? .semibold : .regular))
                            .foregroundColor(on ? .white : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 6).fill(on ? ink : Color.clear))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                Spacer()
            }
            .padding(10)
            .frame(width: 170)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch tab ?? .general {
                    case .general: general
                    case .words: words
                    case .models: models
                    case .permissions: permissions
                    case .about: about
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .frame(width: 680, height: 460)
        .onAppear { s.refresh(); notesPath = NoteWriter.folder.path; mode = Settings.mode; language = Settings.language }
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 20) {
            Box(title: "Hotkeys") {
                Text("Right Alt / ⌥ — dictate and paste").font(.system(size: 13))
                Text("Hold right Ctrl — save a note to \(URL(fileURLWithPath: notesPath).lastPathComponent)").font(.system(size: 13))
                Text("Tap right ⌘ or right Ctrl — read selected text aloud (tap again or Esc to stop)").font(.system(size: 13))
            }
            Box(title: "Read aloud") {
                Picker("Engine", selection: Binding(get: { engine }, set: { engine = $0; Settings.speechEngine = $0 })) {
                    Text("Gemini — natural, online").tag("gemini")
                    Text("Apple — offline").tag("apple")
                }
                if engine == "gemini" {
                    Picker("Gemini voice", selection: Binding(get: { gVoice }, set: { gVoice = $0; Settings.geminiVoice = $0 })) {
                        ForEach(GeminiSpeech.voices, id: \.self) { Text($0).tag($0) }
                    }
                    if geminiKeySaved && !replacingGemini {
                        HStack {
                            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                            Text("Gemini key saved in your Keychain").font(.system(size: 13))
                            Button("Replace key…") { replacingGemini = true }
                        }
                    } else {
                        HStack {
                            SecureField("Gemini API key", text: $geminiKey).textFieldStyle(.roundedBorder).onSubmit(saveGemini)
                            Button("Save", action: saveGemini).buttonStyle(.bordered)
                                .disabled(geminiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Link("Get a free key", destination: URL(string: "https://aistudio.google.com/apikey")!).font(.system(size: 11))
                        }
                    }
                }
                Picker(engine == "gemini" ? "Offline backup voice" : "Voice",
                       selection: Binding(get: { voice }, set: { voice = $0; Settings.speechVoice = $0 })) {
                    ForEach(Speaker.choices, id: \.identifier) { v in Text(Speaker.label(v)).tag(v.identifier) }
                }
                HStack {
                    Text("Speed").font(.system(size: 13))
                    Slider(value: Binding(get: { rate }, set: { rate = $0; Settings.speechRate = $0 }), in: 0.3...0.7, step: 0.025) {
                        EmptyView()
                    } minimumValueLabel: { Image(systemName: "tortoise") } maximumValueLabel: { Image(systemName: "hare") }
                    .tint(accent)
                    Text(String(format: "%.2f×", rate / 0.5)).font(.system(size: 12).monospacedDigit()).frame(width: 44)
                    Button("Test") {
                        WindowController.testSpeaker?.stop()
                        let s = Speaker()
                        WindowController.testSpeaker = s
                        s.speak("Hello! KehDo will read your selected text like this. Theek hai?")
                    }
                }
                Hint("1.0× is normal speed. Changes apply to the next reading; press Test to hear it.")
                if engine == "gemini" {
                    Hint("Gemini sends the selected text to Google. On the free tier Google may use it to improve its products, so avoid reading passwords or private notes. If the free limit runs out or there's no internet, the offline voice takes over.")
                }
            }
            Box(title: "General") {
                Toggle("Open at login", isOn: Binding(get: { login }, set: setLogin)).tint(accent)
                if let loginError { Hint(loginError) }
                Toggle("AI cleanup", isOn: Binding(get: { cleanup }, set: { cleanup = $0; Settings.cleanup = $0 })).tint(accent)
                Hint("Removes filler words and fixes punctuation. Off pastes the raw transcript.")
                Toggle("Reduce background noise", isOn: Binding(get: { noise }, set: { noise = $0; Settings.noiseReduction = $0 })).tint(accent)
                Hint("Filters fans and room hum from the mic before transcribing. Applies from the next dictation.")
            }
            Box(title: "Notes folder") {
                Text(notesPath).font(.system(size: 13)).textSelection(.enabled).lineLimit(2).truncationMode(.middle)
                HStack {
                    Button("Choose…", action: chooseFolder)
                    Button("Open") {
                        try? FileManager.default.createDirectory(at: NoteWriter.folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(NoteWriter.folder)
                    }
                }
            }
        }
    }

    private var words: some View {
        Box(title: "Vocabulary") {
            Hint("Whisper writes what a word sounds like. List names and terms here so they're spelled right.")
            TextEditor(text: Binding(get: { vocab }, set: { vocab = $0; Settings.vocabulary = $0 }))
                .font(.system(size: 13))
                .frame(height: 240)
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
            Hint("Separate with commas or new lines, e.g. Gradle, Kotlin, Hyderabad")
        }
    }

    private var models: some View {
        VStack(alignment: .leading, spacing: 20) {
            Box(title: "Language") {
                Picker("", selection: Binding(get: { language }, set: { language = $0; Settings.language = $0 })) {
                    ForEach(Settings.Language.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden()
                Hint("Hindi and Telugu are typed in English letters. Also in the menu under Language.")
                if language == .auto { Hint("Pause briefly when you change between Hindi and Telugu. Mixing the two in one sentence does not work.") }
            }
            Box(title: "Where dictation runs") {
                Picker("", selection: Binding(get: { mode }, set: { mode = $0; Settings.mode = $0 })) {
                    ForEach(Settings.Mode.allCases, id: \.self) { Text($0.title).tag($0) }
                }.labelsHidden()
                switch mode {
                case .online: Hint("Groq cleans up the text, and also hears your voice unless you change Speech-to-text below.")
                case .auto: Hint("Uses Groq. With no internet or no Groq quota left, this Mac takes over.")
                case .local: Hint("Dictation never leaves this Mac. Read aloud has its own engine setting.")
                }
                if mode != .online {
                    LocalCleanup()
                }
            }
            Box(title: "Speech-to-text") {
                Picker("", selection: Binding(get: { stt }, set: { stt = $0; Settings.sttModel = $0 })) {
                    Text("On this Mac (fast, private, also Telugu)").tag(Settings.onMac)
                    Text("Groq whisper-large-v3 (best for technical English)").tag("whisper-large-v3")
                    Text("Groq whisper-large-v3-turbo (faster, may translate Hindi to English)").tag("whisper-large-v3-turbo")
                }.labelsHidden()
                Hint(stt == Settings.onMac ? "Your voice stays on this Mac. Only the text goes to Groq for cleanup, or nothing at all in Local mode."
                     : "Your voice goes to Groq, which allows 100 dictations a day for free. Local mode always listens on this Mac.")
            }
            Box(title: "Groq cleanup") {
                Picker("", selection: Binding(get: { cleanupModel }, set: { cleanupModel = $0; Settings.cleanupModel = $0 })) {
                    Text("qwen/qwen3.8-27b").tag("qwen/qwen3.8-27b")
                    Text("openai/gpt-oss-20b").tag("openai/gpt-oss-20b")
                }.labelsHidden()
                Hint("Tidies the raw text: punctuation, filler words, spelling. Only used when AI cleanup is on.")
            }
        }
    }

    private var permissions: some View {
        VStack(alignment: .leading, spacing: 20) {
            Box(title: "Permissions") { PermissionRows() }
            Box(title: "Groq key") {
                StatusRow(title: s.keySaved ? "Key saved in your Keychain" : "No key saved", ok: s.keySaved,
                          button: "Add key…", prominent: false) { replacingKey = true }
                if s.keySaved && !replacingKey { Button("Replace key…") { replacingKey = true } }
                if replacingKey { KeyEntry(prominent: false) { replacingKey = false } }
                if !s.keySaved { Hint("Only needed for online cleanup or Groq Whisper. Local mode works without it.") }
            }
        }
    }

    private var about: some View {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return VStack(spacing: 8) {
            AppIconImage(size: 96)
            Text("KehDo").font(.system(size: 20, weight: .semibold)).foregroundColor(inkText)
            Text("Version \(version) (\(build))").font(.system(size: 11)).foregroundColor(.secondary)
            Text("Hold a key, speak, and clean text appears.").font(.system(size: 13))
            Link("github.com/tatavarthitarun/KehDo", destination: URL(string: "https://github.com/tatavarthitarun/KehDo")!)
                .font(.system(size: 13))
            Text("Built with heart. Rise with purpose. ❤️🎈").font(.system(size: 13)).padding(.top, 8)
            Hint("Your voice stays on this Mac unless you choose Groq Whisper. Audio is saved to disk only if a dictation fails, so you can retry it.").multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 16)
    }

    private func saveGemini() {
        let k = geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !k.isEmpty else { return }
        Keychain.set(k, account: Keychain.gemini)
        geminiKey = ""
        geminiKeySaved = true
        replacingGemini = false
    }

    private func setLogin(_ on: Bool) {
        let svc = SMAppService.mainApp
        do { if on { try svc.register() } else { try svc.unregister() }; loginError = nil }
        catch { loginError = "Could not change login item: \(error.localizedDescription)" }
        login = svc.status == .enabled
    }

    private func chooseFolder() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.directoryURL = NoteWriter.folder
        p.prompt = "Choose"
        guard p.runModal() == .OK, let url = p.url else { return }
        Settings.notesFolder = url.path
        notesPath = NoteWriter.folder.path
    }
}
