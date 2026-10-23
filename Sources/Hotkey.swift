import Cocoa

/// Hold-to-talk on a bare modifier key (right Option = Alt, right Control).
/// A hold counts only if no other key is pressed while it is down, so normal
/// shortcuts like Option-E or Cmd-C never start a recording.
final class Hotkey {
    enum Mode { case paste, note }

    static let rightOption: Int64 = 61
    static let rightControl: Int64 = 62

    var onStart: ((Mode) -> Void)?
    var onStop: ((Mode) -> Void)?
    var onCancel: (() -> Void)?

    private var tap: CFMachPort?
    private var active: Mode?

    /// Needs Accessibility permission. Returns false if the tap could not be created.
    func start() -> Bool {
        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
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
        if type == .keyDown {
            if active != nil { active = nil; onCancel?() }
            return
        }
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let flags = event.flags
        if UserDefaults.standard.bool(forKey: "debugKeys") { Timings.log(["debug_keycode": code, "flags": flags.rawValue]) }
        switch code {
        case Hotkey.rightOption:
            toggle(.paste, down: flags.contains(.maskAlternate))
        case Hotkey.rightControl:
            toggle(.note, down: flags.contains(.maskControl))
        default:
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
