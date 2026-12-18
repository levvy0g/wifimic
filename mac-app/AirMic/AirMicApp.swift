import AppKit
import Combine
import ServiceManagement
import SwiftUI

@main
enum AirMicMain {
    /// Plain AppKit entry point. The UI is only a menu bar item and its panel (NSStatusItem + NSPopover),
    /// which can open by itself; a SwiftUI App scene would also put an empty window on screen.
    static func main() {
        if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run()) }
        // One AirMic at a time: a second copy would take the pairing over from the first and unplug the phone.
        if let id = Bundle.main.bundleIdentifier, !CommandLine.arguments.contains("--permissions"),
           NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != getpid() }) {
            exit(0)
        }
        // `open -n -g AirMic.app --args --permissions <file>`: writes whether macOS grants this build its
        // permissions, then exits (launched through `open` the check is about AirMic itself, not a terminal).
        if let i = CommandLine.arguments.firstIndex(of: "--permissions"), i + 1 < CommandLine.arguments.count {
            let report = "accessibility=\(AXIsProcessTrusted()) speech=\(Dictation.authorization.rawValue)\n"
            try? report.write(toFile: CommandLine.arguments[i + 1], atomically: true, encoding: .utf8)
            exit(0)
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()  // NSApp.delegate is weak; this local lives as long as run()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ n: Notification) {
        model.start()

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePanel)
        statusItem.button?.setAccessibilityLabel("AirMic")
        model.receiver.$status.map(\.live).removeDuplicates()
            .sink { [weak self] live in self?.statusItem.button?.image = MenuIcon.image(live: live) }
            .store(in: &bag)

        let host = NSHostingController(rootView: MenuView(model: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient
        popover.animates = true

        // Show where AirMic lives: open the panel under the icon when the user launches the app.
        // Skipped right after boot (login-item launch) so it doesn't pop up on every login.
        if ProcessInfo.processInfo.systemUptime > 180 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { self.showPanel() }
        }
    }

    /// Opening AirMic.app again (Finder, Spotlight, Launchpad) while it runs shows the panel.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showPanel()
        return false
    }

    func applicationWillTerminate(_ n: Notification) { model.shutdown() }

    @objc private func togglePanel() {
        popover.isShown ? popover.performClose(nil) : showPanel()
    }

    private func showPanel() {
        guard let button = statusItem.button, !popover.isShown else { return }
        NSApp.activate(ignoringOtherApps: true)  // so a click elsewhere closes it and the text field takes input
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }
}

/// Menu bar logo: the 10-bar waveform from the app icon, drawn as vector shapes on whole points so it
/// stays sharp on 1x and 2x displays. Idle it is a template image (macOS tints it for light and dark
/// menu bars); live it lights up in the icon's coral red.
enum MenuIcon {
    /// Bar heights in points, from the icon's bars (78...292 px) scaled to 16 pt and rounded to even
    /// numbers so every bar centres exactly on the 18 pt height.
    static let heights: [CGFloat] = [4, 8, 12, 16, 10, 14, 8, 12, 6, 4]
    static let coral = NSColor(srgbRed: 1.0, green: 0x3B / 255.0, blue: 0x5C / 255.0, alpha: 1)

    static func image(live: Bool) -> NSImage {
        let pitch: CGFloat = 2, bar: CGFloat = 1, H: CGFloat = 18
        let size = NSSize(width: pitch * CGFloat(heights.count - 1) + bar, height: H)
        let img = NSImage(size: size, flipped: false) { _ in
            (live ? coral : NSColor.black).setFill()
            for (i, h) in heights.enumerated() {
                let r = NSRect(x: CGFloat(i) * pitch, y: (H - h) / 2, width: bar, height: h)
                NSBezierPath(roundedRect: r, xRadius: bar / 2, yRadius: bar / 2).fill()
            }
            return true
        }
        img.isTemplate = !live
        img.accessibilityDescription = live ? "AirMic, live" : "AirMic"
        return img
    }
}

/// Glue: receiver status -> automatic input switching (with a grace period so Wi-Fi blips don't flap the input).
final class AppModel: ObservableObject {
    static let defaultServer = Bundle.main.object(forInfoDictionaryKey: "AirMicServerURL") as? String ?? "http://localhost:8787"

    let receiver = Receiver()
    private let switcher = InputSwitcher()
    private var bag = Set<AnyCancellable>()
    private var restoreWork: DispatchWorkItem?

    @Published var autoSwitch = UserDefaults.standard.object(forKey: "autoSwitch") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoSwitch, forKey: "autoSwitch"); apply(receiver.status.connected) }
    }
    @Published var server = UserDefaults.standard.string(forKey: "server") ?? AppModel.defaultServer

    /// RNNoise on the Mac. The phone can flip it too; the receiver reports the current state back.
    @Published var aiClean = UserDefaults.standard.bool(forKey: "aiClean") {
        didSet {
            guard aiClean != oldValue else { return }
            UserDefaults.standard.set(aiClean, forKey: "aiClean")
            receiver.cleanAtLaunch = aiClean
            if receiver.status.clean != aiClean { receiver.send(["cmd": "clean", "on": aiClean]) }
        }
    }

    /// Phone Dictate / Send buttons. Off by default: it needs Accessibility permission, and producers
    /// who only want the microphone never see a prompt.
    @Published var remoteControls = UserDefaults.standard.bool(forKey: "remoteControls") {
        didSet {
            UserDefaults.standard.set(remoteControls, forKey: "remoteControls")
            if remoteControls && !RemoteControl.trusted { RemoteControl.requestPermission() }
            refreshControls()
        }
    }
    @Published private(set) var accessibilityOK = RemoteControl.trusted
    @Published var dictateShortcut = DictateShortcut.load() {
        didSet {
            dictateShortcut.save()
            if dictateShortcut != .airmic && dictation.listening { dictation.stop() }
            if dictateShortcut == .airmic && Dictation.authorization == .notDetermined { requestSpeech() }
            pushRemoteConfig()
        }
    }
    /// Extra buttons on the phone, each pressing a shortcut on the Mac (OBS record, a DAW marker, ...).
    @Published var phoneButtons = PhoneButton.load() { didSet { PhoneButton.save(phoneButtons); pushRemoteConfig() } }
    @Published private(set) var speechStatus = Dictation.authorization
    @Published private(set) var dictating = false
    private let dictation = Dictation()
    private var typedThisSession = false
    /// The app mic button Dictate pressed, while that app's own dictation runs. Main thread only.
    private var appMic: AppMicButton.Found?
    private var appMicField: AXUIElement?
    private var appMicSince = Date.distantPast
    /// All accessibility work on other apps runs here, off the main thread (a slow app cannot stall the menu).
    private let axQueue = DispatchQueue(label: "airmic.appmic", qos: .userInitiated)
    private var trustTimer: Timer?

    func requestSpeech() {
        Dictation.requestPermission { [weak self] _ in
            self?.speechStatus = Dictation.authorization
            self?.pushRemoteConfig()
        }
    }

    /// The phone only gets its buttons when they will actually work: toggle on and permission granted.
    private func refreshControls() {
        accessibilityOK = RemoteControl.trusted
        let on = remoteControls && accessibilityOK
        var cmd: [String: Any] = ["cmd": "controls", "on": on]
        if remoteControls && !accessibilityOK { cmd["why"] = "accessibility" }   // the phone says what to do
        receiver.send(cmd)
        if on { pushRemoteConfig(); pushApps() } else if dictation.listening { dictation.stop() }
        trustTimer?.invalidate()
        if remoteControls && !accessibilityOK {   // permission is granted in System Settings: notice it
            trustTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
                guard let self, RemoteControl.trusted else { return }
                self.refreshControls()
            }
        }
    }
    var driverInstalled: Bool { CoreAudioInput.device(uid: CoreAudioInput.airMicUID) != nil }

    /// Login item via SMAppService. Turned on once, on first launch from /Applications; after that it is the user's call.
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled {
        didSet {
            guard openAtLogin != (SMAppService.mainApp.status == .enabled) else { return }
            do { try openAtLogin ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister() }
            catch { NSLog("AirMic: login item: \(error.localizedDescription)") }
            openAtLogin = SMAppService.mainApp.status == .enabled
        }
    }

    private func enableLoginItemOnce() {
        guard !UserDefaults.standard.bool(forKey: "loginItemOffered"),
              Bundle.main.bundlePath.hasPrefix("/Applications/") else { return }
        UserDefaults.standard.set(true, forKey: "loginItemOffered")
        openAtLogin = true
    }

    func start() {
        receiver.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &bag)
        receiver.$status.map(\.connected).removeDuplicates()
            .sink { [weak self] up in self?.apply(up) }.store(in: &bag)
        // AI Clean switched on the phone: follow it (and remember it) here.
        receiver.$status.map(\.clean).removeDuplicates().dropFirst()
            .sink { [weak self] on in
                guard let self, self.receiver.status.signaling, on != self.aiClean else { return }
                self.aiClean = on
            }.store(in: &bag)
        receiver.cleanAtLaunch = aiClean
        receiver.onLaunch = { [weak self] in self?.refreshControls() }
        receiver.onAction = { [weak self] o in self?.remote(o) }
        dictation.onUpdate = { [weak self] listening, text, error in
            guard let self else { return }
            self.dictating = listening
            var m: [String: Any] = ["t": "dict", "on": listening, "text": text]
            if let error { m["err"] = error }
            self.receiver.toPhone(m)
        }
        dictation.onText = { [weak self] text in
            guard let self else { return }
            RemoteControl.type((self.typedThisSession ? " " : "") + text)
            self.typedThisSession = true
        }
        // The phone's app switcher marks the app in front: keep it current.
        NotificationCenter.default.publisher(for: NSWorkspace.didActivateApplicationNotification, object: NSWorkspace.shared)
            .merge(with: NotificationCenter.default.publisher(for: NSWorkspace.didLaunchApplicationNotification, object: NSWorkspace.shared),
                   NotificationCenter.default.publisher(for: NSWorkspace.didTerminateApplicationNotification, object: NSWorkspace.shared))
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.pushApps() }.store(in: &bag)
        // Chromium apps (Chrome, Brave, Claude, Electron) build their web accessibility tree only on request:
        // turn it on as an app comes to the front, so the first Dictate press finds the mic button at once.
        NotificationCenter.default.publisher(for: NSWorkspace.didActivateApplicationNotification, object: NSWorkspace.shared)
            .compactMap { $0.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication }
            .sink { [weak self] app in
                guard let self, self.remoteControls, self.dictateShortcut == .airmic, RemoteControl.trusted else { return }
                self.axQueue.async { AppMicButton.prepare(app) }
            }.store(in: &bag)
        receiver.$status.map(\.connected).removeDuplicates().filter { !$0 }
            .sink { [weak self] _ in
                if self?.dictation.listening == true { self?.dictation.stop() }
                self?.appMic = nil; self?.dictating = false   // the app keeps listening; the phone can no longer stop it
            }.store(in: &bag)
        // Ask for the permissions remote controls need now, while someone is at the Mac to click Allow,
        // not later when the phone is across the room.
        if remoteControls && !RemoteControl.trusted { RemoteControl.requestPermission() }
        if remoteControls && dictateShortcut == .airmic && Dictation.authorization == .notDetermined { requestSpeech() }
        receiver.start(server: server)
        enableLoginItemOnce()
    }

    // MARK: remote controls from the phone

    private func remote(_ o: [String: Any]) {
        guard remoteControls, RemoteControl.trusted, let a = o["a"] as? String else { return }
        let num = { (k: String) in (o[k] as? NSNumber)?.doubleValue ?? 0 }
        switch a {
        case "hello":
            pushRemoteConfig(); pushApps()
        case "apps":
            pushApps()
        case "dictate":
            if dictateShortcut == .airmic { toggleDictate() } else { RemoteControl.pressDictate(dictateShortcut) }
        case "send":
            sendDictation()
        case "key":
            if let k = o["k"] as? String { RemoteControl.key(k) }
        case "click":
            RemoteControl.click(right: (o["k"] as? String) == "right", count: Int(num("n")))
        case "move":
            RemoteControl.move(num("x"), num("y"))
        case "scroll":
            RemoteControl.scroll(num("x"), num("y"))
        case "custom":
            let i = Int(num("i"))
            if phoneButtons.indices.contains(i), let k = phoneButtons[i].keyCode {
                RemoteControl.shortcut(k, CGEventFlags(rawValue: phoneButtons[i].modifiers))
            }
        case "app":
            if let id = o["id"] as? String, RemoteControl.runningApps().contains(where: { $0.id == id }) {
                RemoteControl.activate(id)
            }
        default:
            break
        }
    }

    // MARK: Dictate: the front app's own mic button, else AirMic Dictate

    /// First press: find the mic / dictation button of the app in front and press it; that app then records
    /// from the default input, AirMic. No such button: AirMic Dictate types what it hears. Next press: stop.
    private func toggleDictate() {
        if dictation.listening { dictation.toggle(); return }
        // On: AirMic pressed an app's mic button and that app is listening. Off: press it again.
        // The on/off shown on the phone is AirMic's own, set right away: web apps update the button's
        // state some time after a press, so reading it back right after a press gets it wrong.
        if let c = appMic {
            let since = appMicSince
            setAppMic(nil, name: c.appName)
            axQueue.async {
                guard AppMicButton.alive(c) else { return }
                // Stopped by itself meanwhile (some apps stop after a pause): pressing would start it again.
                if Date().timeIntervalSince(since) > 2, AppMicButton.isOn(c) == false { return }
                _ = AppMicButton.press(c)
            }
            return
        }
        guard let front = NSWorkspace.shared.frontmostApplication else { startAirMicDictate(); return }
        receiver.toPhone(["t": "dict", "on": true, "text": "", "via": "…"])   // instant feedback while searching
        axQueue.async { [weak self] in
            let field = AppMicButton.focusedElement(pid: front.processIdentifier)
            guard let f = AppMicButton.find(in: front), AppMicButton.press(f) else {
                DispatchQueue.main.async {
                    self?.receiver.toPhone(["t": "dict", "on": true, "text": ""])   // AirMic Dictate listens instead
                    self?.startAirMicDictate()
                }
                return
            }
            NSLog("AirMic Dictate: pressed “%@” in %@", f.label, f.appName)
            DispatchQueue.main.async {
                self?.appMicField = field
                self?.setAppMic(f, name: f.appName)
            }
        }
    }

    private func setAppMic(_ f: AppMicButton.Found?, name: String) {
        appMic = f
        appMicSince = Date()
        dictating = f != nil
        receiver.toPhone(["t": "dict", "on": f != nil, "text": "", "via": name])
    }

    private func startAirMicDictate() {
        typedThisSession = false
        dictation.toggle()
    }

    /// Send: stop dictation, wait for the words to land in the text field, then press Return.
    private func sendDictation() {
        guard let c = appMic else {
            dictation.stop { RemoteControl.key("return") }   // AirMic Dictate types what it heard first
            return
        }
        let field = appMicField, since = appMicSince
        appMicField = nil
        setAppMic(nil, name: c.appName)
        axQueue.async {
            let before = AppMicButton.focusedText(pid: c.pid)
            let stoppedItself = Date().timeIntervalSince(since) > 2 && AppMicButton.isOn(c) == false
            if AppMicButton.alive(c), !stoppedItself {
                _ = AppMicButton.press(c)
                AppMicButton.waitForText(pid: c.pid, before: before)
            }
            if let field { AppMicButton.focus(field) }
            DispatchQueue.main.async { RemoteControl.key("return") }
        }
    }

    /// What the phone's remote panel shows: how Dictate works and the custom button labels.
    private func pushRemoteConfig() {
        guard remoteControls else { return }
        speechStatus = Dictation.authorization
        let speech: String
        switch speechStatus {
        case .authorized: speech = "ok"
        case .notDetermined: speech = "ask"
        default: speech = "denied"
        }
        receiver.toPhone(["t": "remote", "dictate": dictateShortcut == .airmic ? "airmic" : "shortcut", "speech": speech,
                          "buttons": phoneButtons.filter { $0.keyCode != nil }.map { $0.label.isEmpty ? $0.shortcutTitle : $0.label }])
    }

    private func pushApps() {
        guard remoteControls, receiver.status.connected else { return }
        receiver.toPhone(["t": "apps", "apps": RemoteControl.runningApps().map { ["id": $0.id, "n": $0.name, "on": $0.active] as [String: Any] }])
    }

    func applyServer(_ url: String) {
        server = url.trimmingCharacters(in: .whitespaces)
        UserDefaults.standard.set(server, forKey: "server")
        receiver.restart(server: server)
    }

    /// Revokes every phone link handed out so far.
    func newPairingCode() {
        Pairing.reset()
        receiver.restart(server: server)
    }

    private func apply(_ connected: Bool) {
        restoreWork?.cancel()
        if connected && autoSwitch {
            switcher.switchToAirMic()
        } else if switcher.switched {
            let work = DispatchWorkItem { [weak self] in self?.switcher.restore() }
            restoreWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + (autoSwitch ? 3 : 0), execute: work)
        }
    }

    func shutdown() {
        dictation.stop()
        receiver.stop()
        switcher.restore()
    }
}
