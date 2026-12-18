import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

/// The key the phone's Dictate button presses on the Mac.
/// The double-tap choices match the options in System Settings > Keyboard > Dictation > Shortcut;
/// `custom` is any key combination, for voice apps and coding agents with their own hotkey.
enum DictateShortcut: Equatable, Codable {
    case fnTwice, controlTwice, rightCommandTwice
    case custom(keyCode: UInt16, modifiers: UInt64)

    static let presets: [DictateShortcut] = [.fnTwice, .controlTwice, .rightCommandTwice]

    var title: String {
        switch self {
        case .fnTwice: return "Press Fn (Globe) twice"
        case .controlTwice: return "Press Control twice"
        case .rightCommandTwice: return "Press Right Command twice"
        case let .custom(code, mods): return Self.describe(code, CGEventFlags(rawValue: mods))
        }
    }

    static func describe(_ code: UInt16, _ f: CGEventFlags) -> String {
        var s = ""
        if f.contains(.maskControl) { s += "⌃" }
        if f.contains(.maskAlternate) { s += "⌥" }
        if f.contains(.maskShift) { s += "⇧" }
        if f.contains(.maskCommand) { s += "⌘" }
        if f.contains(.maskSecondaryFn) { s += "fn " }
        return s + keyName(code)
    }

    static func keyName(_ code: UInt16) -> String {
        let named: [Int: String] = [kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Escape: "Esc",
                                    kVK_Delete: "Delete", kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4",
                                    kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9",
                                    kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
                                    kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19"]
        if let n = named[Int(code)] { return n }
        // Character for this key in the current keyboard layout
        guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let ptr = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) else { return "key \(code)" }
        let data = Unmanaged<CFData>.fromOpaque(ptr).takeUnretainedValue() as Data
        var dead: UInt32 = 0, len = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let err = data.withUnsafeBytes { raw -> OSStatus in
            UCKeyTranslate(raw.bindMemory(to: UCKeyboardLayout.self).baseAddress!, code, UInt16(kUCKeyActionDisplay), 0,
                           UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
        }
        return err == noErr && len > 0 ? String(utf16CodeUnits: chars, count: len).uppercased() : "key \(code)"
    }

    static func load() -> DictateShortcut {
        guard let d = UserDefaults.standard.data(forKey: "dictateShortcut"),
              let s = try? JSONDecoder().decode(DictateShortcut.self, from: d) else { return .fnTwice }
        return s
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "dictateShortcut") }
}

/// Turns the phone's Dictate / Send buttons into key presses on the Mac (CGEvent).
/// Posting key events needs Accessibility permission, asked for only when the user turns Remote Controls on.
enum RemoteControl {
    static var trusted: Bool { AXIsProcessTrusted() }

    /// Shows the system prompt that leads to Privacy & Security > Accessibility (once per app version).
    static func requestPermission() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    static func openAccessibilitySettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    private static let queue = DispatchQueue(label: "airmic.remote-keys")

    static func perform(_ action: String, dictate: DictateShortcut) {
        guard trusted else { return }
        queue.async {
            switch action {
            case "send": tap(UInt16(kVK_Return), [])
            case "dictate": press(dictate)
            default: break
            }
        }
    }

    // NX device-dependent bits: macOS tells left and right modifier keys apart with these.
    private static let leftControl: UInt64 = 0x0000_0001, rightCommand: UInt64 = 0x0000_0010

    static func press(_ s: DictateShortcut) {
        switch s {
        case .fnTwice: doubleTap(UInt16(kVK_Function), .maskSecondaryFn, 0)
        case .controlTwice: doubleTap(UInt16(kVK_Control), .maskControl, leftControl)
        case .rightCommandTwice: doubleTap(UInt16(kVK_RightCommand), .maskCommand, rightCommand)
        case let .custom(code, mods): tap(code, CGEventFlags(rawValue: mods))
        }
    }

    /// Every key event `press` posts for a shortcut, in order, without posting them (used by the self-test).
    static func events(_ s: DictateShortcut) -> [CGEvent] {
        switch s {
        case .fnTwice: return twice(UInt16(kVK_Function), .maskSecondaryFn, 0)
        case .controlTwice: return twice(UInt16(kVK_Control), .maskControl, leftControl)
        case .rightCommandTwice: return twice(UInt16(kVK_RightCommand), .maskCommand, rightCommand)
        case let .custom(code, mods): return keyEvents(code, CGEventFlags(rawValue: mods))
        }
    }

    private static func twice(_ code: UInt16, _ flag: CGEventFlags, _ deviceBit: UInt64) -> [CGEvent] {
        modifierEvents(code, flag, deviceBit) + modifierEvents(code, flag, deviceBit)
    }

    private static let source = CGEventSource(stateID: .hidSystemState)

    private static func keyEvents(_ code: UInt16, _ flags: CGEventFlags) -> [CGEvent] {
        [true, false].compactMap { down in
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.flags = flags
            return e
        }
    }

    /// One press-and-release of a modifier key: two flagsChanged events.
    private static func modifierEvents(_ code: UInt16, _ flag: CGEventFlags, _ deviceBit: UInt64) -> [CGEvent] {
        [CGEventFlags(rawValue: flag.rawValue | deviceBit), []].compactMap { flags in
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: !flags.isEmpty)
            e?.type = .flagsChanged
            e?.flags = flags
            return e
        }
    }

    private static func tap(_ code: UInt16, _ flags: CGEventFlags) {
        for e in keyEvents(code, flags) { e.post(tap: .cghidEventTap); usleep(8_000) }
    }

    private static func doubleTap(_ code: UInt16, _ flag: CGEventFlags, _ deviceBit: UInt64) {
        for i in 0..<2 {
            for e in modifierEvents(code, flag, deviceBit) { e.post(tap: .cghidEventTap); usleep(30_000) }
            if i == 0 { usleep(90_000) }   // well inside the double-press window
        }
    }
}
