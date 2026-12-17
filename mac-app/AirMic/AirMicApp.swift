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

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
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

/// Solid white microphone, readable on any menu bar; a red dot while the phone mic is live.
enum MenuIcon {
    static func image(live: Bool) -> NSImage {
        let config = NSImage.SymbolConfiguration(pointSize: 15, weight: .semibold)
            .applying(.init(paletteColors: [.white]))
        let mic = NSImage(systemSymbolName: "mic.fill", accessibilityDescription: "AirMic")!
            .withSymbolConfiguration(config)!
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: false) { rect in
            let m = mic.size
            mic.draw(in: NSRect(x: (rect.width - m.width) / 2, y: (rect.height - m.height) / 2,
                                width: m.width, height: m.height))
            if live {
                NSColor.systemRed.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.width - 7, y: rect.height - 7, width: 7, height: 7)).fill()
            }
            return true
        }
        img.isTemplate = false  // keep it white instead of following the menu bar's tint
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
