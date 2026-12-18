import AppKit
import ApplicationServices

/// Finds and presses the dictation / mic button of the app in front, so Dictate on the phone starts the
/// app's own voice input (Claude, ChatGPT, Gemini, Google Docs, ...). That input then records from the
/// Mac's default microphone, which is AirMic. Uses the Accessibility permission Remote controls already has.
enum AppMicButton {
    struct Found {
        let element: AXUIElement
        let pid: pid_t
        let label: String
        let appName: String
    }

    // MARK: matching

    /// How likely a button label is the app's dictation / mic button. 0 = not one.
    static func score(_ raw: String) -> Int {
        let l = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !l.isEmpty, l.count <= 48 else { return 0 }   // long labels are messages, chats, titles
        // Conversation modes and settings are not dictation: never press them.
        let excluded = ["voice mode", "voice chat", "start voice", "end voice", "talk to", "call", "settings",
                        "permission", "learn more", "language", "upload", "attach", "headphone", "speaker"]
        if excluded.contains(where: { l.contains($0) }) { return 0 }
        if l.contains("dictat") { return 100 }
        for p in ["speech to text", "voice input", "voice typing", "type with your voice", "search by voice",
                  "use microphone", "microphone", "use voice"] where l.contains(p) { return 70 }
        if l.range(of: #"\bmic\b"#, options: .regularExpression) != nil { return 60 }
        if l.range(of: #"\bvoice\b"#, options: .regularExpression) != nil { return 40 }
        return 0
    }

    // MARK: Chromium and Electron

    /// Chrome, Brave, Edge, Arc, Electron apps and installed web apps only build their accessibility tree
    /// for web content after an assistive app sets AXEnhancedUserInterface (VoiceOver does the same).
    static func isChromium(_ app: NSRunningApplication) -> Bool {
        guard let url = app.bundleURL else { return false }
        if let id = app.bundleIdentifier, id.hasPrefix("com.google.Chrome.app.") || id.hasPrefix("com.brave.Browser.app.") {
            return true   // a web app installed from Chrome or Brave
        }
        let fw = url.appendingPathComponent("Contents/Frameworks")
        let names = (try? FileManager.default.contentsOfDirectory(atPath: fw.path)) ?? []
        return names.contains { n in
            n == "Electron Framework.framework" || (n.hasSuffix(" Framework.framework") &&
                ["Chrome", "Chromium", "Brave", "Edge", "Opera", "Vivaldi", "Arc", "Thorium"].contains(where: n.contains))
        }
    }

    private static var prepared = Set<pid_t>()

    /// Turns on the web accessibility tree of a Chromium app (once per process). Returns true if it was off.
    @discardableResult
    static func prepare(_ app: NSRunningApplication) -> Bool {
        let pid = app.processIdentifier
        guard !prepared.contains(pid), isChromium(app) else { return false }
        prepared.insert(pid)
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(ax, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        AXUIElementSetAttributeValue(ax, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return true
    }

    // MARK: search

    private static let wanted = ["AXRole", "AXTitle", "AXDescription", "AXHelp", "AXEnabled", "AXSize", "AXChildren"] as CFArray
    private static let leafRoles: Set<String> = ["AXStaticText", "AXImage", "AXTextArea", "AXTextField", "AXMenu",
                                                 "AXScrollBar", "AXValueIndicator", "AXHeading"]
    private static let buttonRoles: Set<String> = ["AXButton", "AXCheckBox", "AXMenuButton", "AXRadioButton", "AXToggle"]

    /// Best mic button in the front window of `app`, searching at most `budget` seconds.
    /// Chromium apps whose tree was just turned on are polled until it appears.
    static func find(in app: NSRunningApplication) -> Found? {
        prepare(app)
        let chromium = isChromium(app)
        // A Chromium app can need a few seconds to build its tree the first time; native apps answer at once.
        let deadline = Date().addingTimeInterval(chromium ? 4.5 : 1.0)
        repeat {
            if let f = search(app, deadline: deadline) { return f }
            if !chromium { return nil }
            Thread.sleep(forTimeInterval: 0.25)
        } while Date() < deadline
        return nil
    }

    private static func search(_ app: NSRunningApplication, deadline: Date) -> Found? {
        let pid = app.processIdentifier
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.5)
        var windows: [AXUIElement] = []
        for a in ["AXFocusedWindow", "AXMainWindow"] {
            if let w = copy(ax, a), CFGetTypeID(w) == AXUIElementGetTypeID() {
                let el = w as! AXUIElement
                if !windows.contains(where: { CFEqual($0, el) }) { windows.append(el) }
            }
        }
        var best: (el: AXUIElement, label: String, score: Int)?
        var visited = 0
        for w in windows {
            var queue = [w], i = 0
            while i < queue.count, visited < 8000, Date() < deadline {
                let el = queue[i]; i += 1; visited += 1
                var values: CFArray?
                guard AXUIElementCopyMultipleAttributeValues(el, wanted, [], &values) == .success,
                      let v = values as? [AnyObject], v.count == 7 else { continue }
                let role = v[0] as? String ?? ""
                if buttonRoles.contains(role), (v[4] as? Bool) != false, visible(v[5]) {
                    for case let label as String in [v[1], v[2], v[3]] {
                        let s = score(label)
                        if s > (best?.score ?? 0) { best = (el, label, s) }
                    }
                    if best?.score == 100 { break }
                }
                if !leafRoles.contains(role), let kids = v[6] as? [AXUIElement] { queue.append(contentsOf: kids) }
            }
            if best != nil { break }
        }
        guard let b = best else { return nil }
        return Found(element: b.el, pid: pid, label: b.label, appName: app.localizedName ?? "the app")
    }

    private static func visible(_ v: AnyObject) -> Bool {
        guard CFGetTypeID(v) == AXValueGetTypeID() else { return true }
        var size = CGSize.zero
        AXValueGetValue(v as! AXValue, .cgSize, &size)
        return size.width >= 4 && size.height >= 4
    }

    private static func copy(_ el: AXUIElement, _ attr: String) -> AnyObject? {
        var v: AnyObject?
        return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
    }

    // MARK: actions

    static func press(_ f: Found) -> Bool {
        AXUIElementPerformAction(f.element, kAXPressAction as CFString) == .success
    }

    /// On/off for toggle buttons that report it (Claude and Gemini use a checkbox), nil if unknown.
    static func isOn(_ f: Found) -> Bool? {
        guard (copy(f.element, "AXRole") as? String) == "AXCheckBox" else { return nil }
        return (copy(f.element, "AXValue") as? NSNumber).map { $0.intValue != 0 }
    }

    /// The app's focused element, to put the text cursor back before pressing Return
    /// (pressing a web button can move keyboard focus onto it).
    static func focusedElement(pid: pid_t) -> AXUIElement? {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        guard let f = copy(ax, "AXFocusedUIElement"), CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        return (f as! AXUIElement)
    }

    static func focus(_ el: AXUIElement) {
        AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    }

    /// Waits until dictated text has landed in the app's focused field: it changed from `before` and then
    /// held still for 0.4 s. Gives up after `timeout`; waits a fixed 1.5 s when the field cannot be read.
    static func waitForText(pid: pid_t, before: String?, timeout: TimeInterval = 6) {
        guard before != nil else { Thread.sleep(forTimeInterval: 1.5); return }
        let end = Date().addingTimeInterval(timeout)
        var last = before, stable = 0
        while Date() < end {
            Thread.sleep(forTimeInterval: 0.2)
            let now = focusedText(pid: pid)
            if now != before, now == last { stable += 1; if stable >= 2 { return } } else { stable = 0 }
            last = now
        }
    }

    /// The button still exists (same page, not re-rendered away).
    static func alive(_ f: Found) -> Bool {
        copy(f.element, "AXRole") != nil
    }

    /// Text of the focused text field in the app, if it can be read (to tell when dictated text has landed).
    static func focusedText(pid: pid_t) -> String? {
        let ax = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(ax, 0.3)
        guard let f = copy(ax, "AXFocusedUIElement"), CFGetTypeID(f) == AXUIElementGetTypeID() else { return nil }
        return copy(f as! AXUIElement, "AXValue") as? String
    }
}
