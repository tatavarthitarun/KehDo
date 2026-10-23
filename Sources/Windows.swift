import SwiftUI
import AVFoundation
import ServiceManagement

private let accent = Color(red: 0xE8 / 255, green: 0x59 / 255, blue: 0x0C / 255)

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

    var allGranted: Bool { keySaved && mic && accessibility && inputMonitoring }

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
    static let welcome = WindowController(title: "Welcome to KehDo", view: AnyView(WelcomeView()), height: nil)
    static let settings = WindowController(title: "KehDo Settings", view: AnyView(SettingsView()), height: 620)
    private static let all = [welcome, settings]
    static var anyVisible: Bool { all.contains { $0.window?.isVisible == true } }

    private let title: String, view: AnyView, height: CGFloat?
    private var window: NSWindow?

    private init(title: String, view: AnyView, height: CGFloat?) { self.title = title; self.view = view; self.height = height }

    func show() {
        if window == nil {
            let host = NSHostingController(rootView: view)
            let w = NSWindow(contentViewController: host)
            w.title = title
            w.styleMask = [.titled, .closable, .miniaturizable]
            w.isReleasedWhenClosed = false
            w.setContentSize(height.map { NSSize(width: 520, height: $0) } ?? NSSize(width: 520, height: host.view.fittingSize.height))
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

private struct StatusRow: View {
    let title: String, ok: Bool, button: String, prominent: Bool, action: () -> Void
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "circle")
                .foregroundColor(ok ? .green : .orange)
            Text(title).font(.system(size: 13))
            Spacer()
            if !ok {
                if prominent { Button(button, action: action).buttonStyle(.borderedProminent).tint(accent) }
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
    @State private var key = ""
    var body: some View {
        HStack {
            SecureField("gsk_…", text: $key).textFieldStyle(.roundedBorder).onSubmit(save)
            if prominent { Button("Save", action: save).buttonStyle(.borderedProminent).tint(accent).disabled(trimmed.isEmpty) }
            else { Button("Save", action: save).buttonStyle(.bordered).disabled(trimmed.isEmpty) }
            Link("Get a free key", destination: URL(string: "https://console.groq.com/keys")!).font(.system(size: 11))
        }
    }
    private var trimmed: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func save() {
        guard !trimmed.isEmpty else { return }
        Keychain.set(trimmed)
        key = ""
        status.refresh()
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

private struct WelcomeView: View {
    @ObservedObject var s = PermissionStatus.shared
    @State private var tryText = ""

    private var firstOpen: String? {
        if !s.keySaved { return "key" }
        if !s.mic { return "mic" }
        if !s.accessibility { return "ax" }
        if !s.inputMonitoring { return "im" }
        return "done"
    }

    private func finish() { Settings.onboarded = true; WindowController.welcome.close() }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Welcome to KehDo").font(.system(size: 20, weight: .semibold))
            Text("Hold a key, speak English or Hinglish, and cleaned-up text lands in whatever app you are using.")
                .font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)

            Box(title: "1. Groq key") {
                if s.keySaved { StatusRow(title: "Key saved in your Keychain", ok: true, button: "", prominent: false) {} }
                else { KeyEntry(prominent: firstOpen == "key") }
            }
            Box(title: "2. Microphone") {
                StatusRow(title: "Microphone", ok: s.mic, button: "Allow", prominent: firstOpen == "mic", action: s.fixMic)
            }
            Box(title: "3. Keyboard access") {
                PermissionRows(firstOpen: firstOpen, includeMic: false)
            }
            Box(title: "4. Try it") {
                TextEditor(text: $tryText)
                    .font(.system(size: 13))
                    .frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                Hint("Click here, hold right Alt (⌥) and say something. Hold right Ctrl to save a note instead.")
            }
            HStack {
                Hint("Audio goes to Groq only while you hold the key. Nothing is recorded to disk.")
                Spacer()
                if firstOpen == "done" {
                    Button("Done", action: finish).buttonStyle(.borderedProminent).tint(accent).keyboardShortcut(.defaultAction)
                } else {
                    Button("Done", action: finish).buttonStyle(.bordered)
                }
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear { s.refresh() }
    }
}

// MARK: settings

private struct SettingsView: View {
    @ObservedObject var s = PermissionStatus.shared
    @State private var cleanup = Settings.cleanup
    @State private var login = SMAppService.mainApp.status == .enabled
    @State private var notesPath = NoteWriter.folder.path
    @State private var vocab = Settings.vocabulary
    @State private var stt = Settings.sttModel
    @State private var cleanupModel = Settings.cleanupModel
    @State private var replacingKey = false
    @State private var loginError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Box(title: "Hotkeys") {
                    Text("Right Alt / ⌥ — dictate and paste").font(.system(size: 13))
                    Text("Right Ctrl — save a note to \(URL(fileURLWithPath: notesPath).lastPathComponent)").font(.system(size: 13))
                }
                Box(title: "General") {
                    Toggle("Open at login", isOn: Binding(get: { login }, set: setLogin))
                    if let loginError { Hint(loginError) }
                    Toggle("AI cleanup", isOn: Binding(get: { cleanup }, set: { cleanup = $0; Settings.cleanup = $0 }))
                    Hint("Removes filler words and fixes punctuation. Off pastes the raw transcript.")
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
                Box(title: "Vocabulary") {
                    TextEditor(text: Binding(get: { vocab }, set: { vocab = $0; Settings.vocabulary = $0 }))
                        .font(.system(size: 13))
                        .frame(height: 70)
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color(nsColor: .separatorColor)))
                    Hint("Names and terms, separated by commas or new lines — e.g. Gradle, Kotlin, Hyderabad")
                }
                Box(title: "Models") {
                    Picker("Speech-to-text", selection: Binding(get: { stt }, set: { stt = $0; Settings.sttModel = $0 })) {
                        Text("whisper-large-v3 (best for Hinglish)").tag("whisper-large-v3")
                        Text("whisper-large-v3-turbo (faster, may translate Hindi to English)").tag("whisper-large-v3-turbo")
                    }
                    Picker("Cleanup", selection: Binding(get: { cleanupModel }, set: { cleanupModel = $0; Settings.cleanupModel = $0 })) {
                        Text("qwen/qwen3.8-27b").tag("qwen/qwen3.8-27b")
                        Text("openai/gpt-oss-20b").tag("openai/gpt-oss-20b")
                    }
                }
                Box(title: "Groq key") {
                    StatusRow(title: s.keySaved ? "Key saved in your Keychain" : "No key saved", ok: s.keySaved,
                              button: "Add key…", prominent: false) { replacingKey = true }
                    if s.keySaved && !replacingKey { Button("Replace key…") { replacingKey = true } }
                    if replacingKey { KeyEntry(prominent: false) }
                }
                Box(title: "Permissions") { PermissionRows() }
            }
            .padding(20)
            .frame(width: 520)
        }
        .frame(width: 520)
        .onAppear { s.refresh(); notesPath = NoteWriter.folder.path }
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
