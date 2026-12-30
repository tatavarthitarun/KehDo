import Cocoa

/// Hold-to-talk on a bare modifier key (right Option = Alt, right Control).
/// A hold counts only if no other key is pressed while it is down, so normal
/// shortcuts like Option-E or Cmd-C never start a recording.
final class Hotkey {
    enum Mode { case paste, note }

    static let rightOption: Int64 = 61
    static let rightControl: Int64 = 62
    static let rightCommand: Int64 = 54
    static let escape: Int64 = 53

    var onStart: ((Mode) -> Void)?
    var onStop: ((Mode) -> Void)?
    var onCancel: (() -> Void)?
    /// A quick tap of bare right Command: read the selection aloud (or stop if already reading).
    var onSpeak: (() -> Void)?
    var onEscape: (() -> Void)?

    private var cmdDownAt: Date?
    /// Right Ctrl starts a note on press; released this fast it was a tap, so read aloud instead.
    private var ctrlDownAt: Date?
    static let tapLimit: TimeInterval = 0.35

    private var tap: CFMachPort?
    private var active: Mode?

    /// Needs Accessibility permission. Returns false if the tap could not be created.
    func start() -> Bool {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
            | (1 << CGEventType.leftMouseDown.rawValue) | (1 << CGEventType.rightMouseDown.rawValue)
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, ctx in
                let hk = Unmanaged<Hotkey>.fromOpaque(ctx!).takeUnretainedValue()
                hk.handle(type: type, event: event)
                return Unmanaged.passUnretained(event)
            }, userInfo: me)
        else { return false }
        self.tap = tap
        let src = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return true
    }

    private func handle(type: CGEventType, event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        // KehDo's own Cmd-V comes through here too and does not count.
        if type != .flagsChanged, event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) { Paster.userActed() }
        if type == .leftMouseDown || type == .rightMouseDown { cmdDownAt = nil; ctrlDownAt = nil; return } // modifier-click is not a tap
        if type == .keyDown {
            cmdDownAt = nil
            ctrlDownAt = nil
            if event.getIntegerValueField(.keyboardEventKeycode) == Hotkey.escape { onEscape?() }
            if active != nil { active = nil; onCancel?() }
            return
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        if UserDefaults.standard.bool(forKey: "debugKeys") { Timings.log(["debug_keycode": code, "flags": flags.rawValue]) }
        switch code {
        case Hotkey.rightOption:
            cmdDownAt = nil
            ctrlDownAt = nil
            toggle(.paste, down: flags.contains(.maskAlternate))
        case Hotkey.rightControl:
            cmdDownAt = nil
            let down = flags.contains(.maskControl)
            if down, active == nil {
                ctrlDownAt = Date()
            } else if !down, active == .note, let t = ctrlDownAt, Date().timeIntervalSince(t) < Hotkey.tapLimit {
                // Windows keyboards often have no right Win (= Cmd) key, so a right Ctrl tap also reads aloud.
                ctrlDownAt = nil
                active = nil
                onCancel?()
                onSpeak?()
                return
            }
            if !down { ctrlDownAt = nil }
            toggle(.note, down: down)
        case Hotkey.rightCommand:
            // Only a short tap with no other key or modifier counts, so Cmd shortcuts keep working.
            ctrlDownAt = nil
            if flags.contains(.maskCommand) {
                let others: CGEventFlags = [.maskShift, .maskControl, .maskAlternate]
                cmdDownAt = flags.isDisjoint(with: others) && active == nil ? Date() : nil
            } else if let t = cmdDownAt {
                cmdDownAt = nil
                if Date().timeIntervalSince(t) < 0.5 { onSpeak?() }
            }
        default:
            cmdDownAt = nil
            ctrlDownAt = nil
            // Any other modifier joining in means this is a shortcut, not dictation.
            if active != nil { active = nil; onCancel?() }
        }
    }

    private func toggle(_ mode: Mode, down: Bool) {
        if down, active == nil {
            active = mode
            onStart?(mode)
        } else if !down, active == mode {
            active = nil
            onStop?(mode)
        }
    }
}
