import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics

/// What the phone's Dictate button does on the Mac.
/// `airmic`: AirMic transcribes the phone's audio itself and types the text into the app in front, so no
/// dictation tool or mic button on the Mac is needed. The double-tap choices match System Settings >
/// Keyboard > Dictation > Shortcut; `custom` is any key combination, for voice apps with their own hotkey.
enum DictateShortcut: Equatable, Codable {
    case airmic
    case fnTwice, controlTwice, rightCommandTwice
    case custom(keyCode: UInt16, modifiers: UInt64)

    static let presets: [DictateShortcut] = [.airmic, .fnTwice, .controlTwice, .rightCommandTwice]

    var title: String {
        switch self {
        case .airmic: return "Press the app's mic button (else AirMic Dictate)"
        case .fnTwice: return "Press Fn (Globe) twice"
        case .controlTwice: return "Press Control twice"
        case .rightCommandTwice: return "Press Right Command twice"
        case let .custom(code, mods): return Self.describe(code, CGEventFlags(rawValue: mods))
        }
    }

    /// Fits the panel row; `title` is for the dropdown list.
    var shortTitle: String {
        switch self {
        case .airmic: return "App's mic button"
        case .fnTwice: return "Fn twice"
        case .controlTwice: return "Control twice"
        case .rightCommandTwice: return "Right ⌘ twice"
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
              let s = try? JSONDecoder().decode(DictateShortcut.self, from: d) else { return .airmic }
        return s
    }
    func save() { UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: "dictateShortcut") }
}

/// A button on the phone that presses a key combination on the Mac, e.g. "Record" -> the OBS hotkey.
struct PhoneButton: Codable, Equatable, Identifiable {
    var id = UUID()
    var label = ""
    var keyCode: UInt16?
    var modifiers: UInt64 = 0

    var shortcutTitle: String { keyCode.map { DictateShortcut.describe($0, CGEventFlags(rawValue: modifiers)) } ?? "no shortcut" }

    static let limit = 8
    static func load() -> [PhoneButton] {
        guard let d = UserDefaults.standard.data(forKey: "phoneButtons"),
              let b = try? JSONDecoder().decode([PhoneButton].self, from: d) else { return [] }
        return Array(b.prefix(limit))
    }
    static func save(_ b: [PhoneButton]) {
        UserDefaults.standard.set(try? JSONEncoder().encode(Array(b.prefix(limit))), forKey: "phoneButtons")
    }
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

    /// All posting happens in order on one queue, so "type this, then press Return" stays in that order.
    static let queue = DispatchQueue(label: "airmic.remote-keys")

    /// Named keys the phone may press. Anything else is ignored.
    static let keys: [String: (UInt16, CGEventFlags)] = {
        let cmd = CGEventFlags.maskCommand
        return [
            "return": (UInt16(kVK_Return), []), "newline": (UInt16(kVK_Return), .maskShift),
            "escape": (UInt16(kVK_Escape), []), "tab": (UInt16(kVK_Tab), []), "shifttab": (UInt16(kVK_Tab), .maskShift),
            "space": (UInt16(kVK_Space), []),
            "up": (UInt16(kVK_UpArrow), []), "down": (UInt16(kVK_DownArrow), []),
            "left": (UInt16(kVK_LeftArrow), []), "right": (UInt16(kVK_RightArrow), []),
            "backspace": (UInt16(kVK_Delete), []), "delword": (UInt16(kVK_Delete), .maskAlternate),
            "delline": (UInt16(kVK_Delete), cmd),
            "undo": (UInt16(kVK_ANSI_Z), cmd), "redo": (UInt16(kVK_ANSI_Z), [cmd, .maskShift]),
            "copy": (UInt16(kVK_ANSI_C), cmd), "paste": (UInt16(kVK_ANSI_V), cmd),
            "selectall": (UInt16(kVK_ANSI_A), cmd), "save": (UInt16(kVK_ANSI_S), cmd),
            "pageup": (UInt16(kVK_PageUp), []), "pagedown": (UInt16(kVK_PageDown), []),
        ]
    }()

    /// Media keys (NX_KEYTYPE_*): they reach Music, Spotify, browsers and video players like the keyboard's.
    static let mediaKeys: [String: Int] = ["playpause": 16, "next": 17, "previous": 18,
                                           "volup": 0, "voldown": 1, "mute": 7]

    static func key(_ name: String) {
        if let (code, flags) = keys[name] { queue.async { tap(code, flags) } }
        else if let m = mediaKeys[name] { queue.async { media(m) } }
    }

    static func shortcut(_ code: UInt16, _ flags: CGEventFlags) { queue.async { tap(code, flags) } }

    static func pressDictate(_ s: DictateShortcut) { queue.async { press(s) } }

    private static func media(_ key: Int) {
        for down in [true, false] {
            let flags = NSEvent.ModifierFlags(rawValue: down ? 0xA00 : 0xB00)
            let data1 = (key << 16) | ((down ? 0xA : 0xB) << 8)
            NSEvent.otherEvent(with: .systemDefined, location: .zero, modifierFlags: flags, timestamp: 0,
                               windowNumber: 0, context: nil, subtype: 8, data1: data1, data2: -1)?
                .cgEvent?.post(tap: .cghidEventTap)
            usleep(8_000)
        }
    }

    /// Types text into the focused field as keyboard input (Unicode key events, not the clipboard).
    static func type(_ text: String) {
        guard !text.isEmpty else { return }
        queue.async {
            for chunk in chunks(text) {
                var units = chunk
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down) else { continue }
                    e.flags = []
                    e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                    e.post(tap: .cghidEventTap)
                }
                usleep(6_000)
            }
        }
    }

    /// UTF-16 pieces of at most 16 units (what one key event carries), never splitting a surrogate pair.
    static func chunks(_ text: String) -> [[UniChar]] {
        let u = Array(text.utf16)
        var out: [[UniChar]] = [], i = 0
        while i < u.count {
            var end = min(i + 16, u.count)
            if end < u.count, UTF16.isLeadSurrogate(u[end - 1]) { end -= 1 }
            out.append(Array(u[i..<end]))
            i = end
        }
        return out
    }

    // MARK: pointer (the phone's trackpad)

    private static var lastClick = (time: 0.0, point: CGPoint.zero, count: 0)

    static func move(_ dx: Double, _ dy: Double) {
        queue.async {
            guard let cur = CGEvent(source: nil)?.location else { return }
            let p = clampToDisplays(CGPoint(x: cur.x + dx, y: cur.y + dy))
            CGEvent(mouseEventSource: source, mouseType: .mouseMoved, mouseCursorPosition: p, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
    }

    static func click(right: Bool, count: Int) {
        queue.async {
            guard let p = CGEvent(source: nil)?.location else { return }
            let now = ProcessInfo.processInfo.systemUptime
            for _ in 0..<max(1, min(count, 2)) {
                // Two taps close together on the same spot are a double click, as on a real trackpad.
                let n = (!right && now - lastClick.time < NSEvent.doubleClickInterval && hypot(p.x - lastClick.point.x, p.y - lastClick.point.y) < 4)
                    ? min(lastClick.count + 1, 3) : 1
                lastClick = (now, p, n)
                let (downT, upT, button): (CGEventType, CGEventType, CGMouseButton) =
                    right ? (.rightMouseDown, .rightMouseUp, .right) : (.leftMouseDown, .leftMouseUp, .left)
                for t in [downT, upT] {
                    let e = CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: button)
                    e?.setIntegerValueField(.mouseEventClickState, value: Int64(n))
                    e?.post(tap: .cghidEventTap)
                    usleep(4_000)
                }
            }
        }
    }

    static func scroll(_ dx: Double, _ dy: Double) {
        queue.async {
            CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
                    wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0)?.post(tap: .cghidEventTap)
        }
    }

    static func clampToDisplays(_ p: CGPoint) -> CGPoint {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
        guard CGGetActiveDisplayList(16, &ids, &n) == .success, n > 0 else { return p }
        let rects = ids.prefix(Int(n)).map { CGDisplayBounds($0) }
        if rects.contains(where: { $0.contains(p) }) { return p }
        // Outside every display: pull it onto the nearest one.
        let nearest = rects.min { dist($0, p) < dist($1, p) }!
        return CGPoint(x: min(max(p.x, nearest.minX), nearest.maxX - 1), y: min(max(p.y, nearest.minY), nearest.maxY - 1))
    }
    private static func dist(_ r: CGRect, _ p: CGPoint) -> CGFloat {
        hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
    }

    // MARK: apps

    struct RunningApp { let id: String; let name: String; let active: Bool }

    /// Apps with a Dock icon, the ones the phone can bring to the front. AirMic itself is left out.
    static func runningApps() -> [RunningApp] {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != nil && $0.bundleIdentifier != Bundle.main.bundleIdentifier }
            .map { RunningApp(id: $0.bundleIdentifier!, name: $0.localizedName ?? $0.bundleIdentifier!, active: $0.bundleIdentifier == front) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            .prefix(24).map { $0 }
    }

    /// Brings a running app to the front, like clicking it in the Dock. Only apps already running.
    static func activate(_ bundleID: String) {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .first(where: { $0.activationPolicy == .regular }), let url = app.bundleURL else { return }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in }
    }

    // NX device-dependent bits: macOS tells left and right modifier keys apart with these.
    private static let leftControl: UInt64 = 0x0000_0001, rightCommand: UInt64 = 0x0000_0010

    static func press(_ s: DictateShortcut) {
        switch s {
        case .airmic: break   // handled by Dictation, not a key
        case .fnTwice: doubleTap(UInt16(kVK_Function), .maskSecondaryFn, 0)
        case .controlTwice: doubleTap(UInt16(kVK_Control), .maskControl, leftControl)
        case .rightCommandTwice: doubleTap(UInt16(kVK_RightCommand), .maskCommand, rightCommand)
        case let .custom(code, mods): tap(code, CGEventFlags(rawValue: mods))
        }
    }

    /// Every key event `press` posts for a shortcut, in order, without posting them (used by the self-test).
    static func events(_ s: DictateShortcut) -> [CGEvent] {
        switch s {
        case .airmic: return []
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

    static func tap(_ code: UInt16, _ flags: CGEventFlags) {
        for e in keyEvents(code, flags) { e.post(tap: .cghidEventTap); usleep(8_000) }
    }

    private static func doubleTap(_ code: UInt16, _ flag: CGEventFlags, _ deviceBit: UInt64) {
        for i in 0..<2 {
            for e in modifierEvents(code, flag, deviceBit) { e.post(tap: .cghidEventTap); usleep(30_000) }
            if i == 0 { usleep(90_000) }   // well inside the double-press window
        }
    }
}
