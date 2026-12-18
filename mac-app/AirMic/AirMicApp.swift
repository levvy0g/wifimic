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
    @Published var dictateShortcut = DictateShortcut.load() { didSet { dictateShortcut.save() } }
    private var trustTimer: Timer?

    /// The phone only gets its buttons when they will actually work: toggle on and permission granted.
    private func refreshControls() {
        accessibilityOK = RemoteControl.trusted
        receiver.send(["cmd": "controls", "on": remoteControls && accessibilityOK])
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
        receiver.onAction = { [weak self] a in
            guard let self, self.remoteControls else { return }
            RemoteControl.perform(a, dictate: self.dictateShortcut)
        }
        receiver.start(server: server)
        enableLoginItemOnce()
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
        receiver.stop()
        switcher.restore()
    }
}
