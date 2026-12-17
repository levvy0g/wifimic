import AppKit
import Combine
import ServiceManagement
import SwiftUI

@main
struct AirMicApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.contains("--selftest") { exit(SelfTest.run()) }
    }

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: delegate.model)
        } label: {
            MenuIcon(model: delegate.model)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuIcon: View {
    @ObservedObject var model: AppModel
    var body: some View { Image(systemName: model.receiver.status.live ? "mic.fill" : "mic") }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()
    func applicationDidFinishLaunching(_ n: Notification) { model.start() }
    func applicationWillTerminate(_ n: Notification) { model.shutdown() }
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
