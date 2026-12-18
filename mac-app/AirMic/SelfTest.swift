import AppKit
import CoreAudio
import Foundation
import SwiftUI

/// `AirMic.app/Contents/MacOS/AirMic --selftest`: checks QR round-trip and default-input switching, then exits.
/// The switching test changes the system input for a moment and always puts the original device back.
enum SelfTest {
    static func run() -> Int32 {
        var fails = 0
        func check(_ ok: Bool, _ msg: String) { print(ok ? "  ok   \(msg)" : "  FAIL \(msg)"); if !ok { fails += 1 } }

        print("panel layout")
        for p in DictateShortcut.presets + [.custom(keyCode: 0x02, modifiers: CGEventFlags([.maskCommand, .maskShift, .maskAlternate, .maskControl]).rawValue)] {
            let w = NSHostingView(rootView: ShortcutPicker(shortcut: .constant(p))).fittingSize.width
            check(w <= 272, "Dictate row fits the panel with \"\(p.shortTitle)\" (\(Int(w)) pt)")
        }

        print("app mic button")
        for l in ["Dictate", "Dictate (⌘⇧D)", "Start dictation", "Stop dictation", "Use microphone", "Voice input", "Search by voice"] {
            check(AppMicButton.score(l) > 0, "presses \"\(l)\"")
        }
        for l in ["Start voice mode", "Use Voice Mode", "Microphone settings", "Attach file", "Send message", "",
                  "Show message actions for Claude responded: the dictation button is now found"] {
            check(AppMicButton.score(l) == 0, "never presses \"\(l)\"")
        }
        check(AppMicButton.score("Dictate") > AppMicButton.score("Microphone"), "dictation beats a plain mic label")
        if let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first {
            check(!AppMicButton.isChromium(finder), "Finder is not Chromium")
        }

        print("qr")
        let url = "https://airmic.example.pages.dev/#r=k3m9x2q7ab&k=AbCdEfGhIjKlMnOpQrStUv"
        let img = QRCode.image(url, size: 196)
        check(img != nil, "QR image generated")
        if let img { check(QRCode.decode(img) == url, "QR decodes back to the pairing URL") }

        print("pairing")
        // Own file and own defaults domain: the real pairing (file or 2.0.0 defaults) is never read or changed.
        let realFile = Pairing.fileURL, realDefaults = Pairing.legacyDefaults
        let suite = "io.github.levvy0g.airmic.selftest"   // one fixed scratch domain, emptied before and after
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airmic-selftest-\(getpid())")
        Pairing.fileURL = tmpDir.appendingPathComponent("AirMic/pairing.json")
        Pairing.legacyDefaults = UserDefaults(suiteName: suite)!
        Pairing.legacyDefaults.removePersistentDomain(forName: suite)
        defer {
            try? FileManager.default.removeItem(at: tmpDir)
            Pairing.legacyDefaults.removePersistentDomain(forName: suite)
            Pairing.fileURL = realFile; Pairing.legacyDefaults = realDefaults
        }
        let old = Pairing.Code(room: "abcdefghjk", key: "AbCdEfGhIjKlMnOpQrStUv")
        Pairing.legacyDefaults.set(old.room, forKey: "pairRoom"); Pairing.legacyDefaults.set(old.key, forKey: "pairKey")
        check(Pairing.current() == old && Pairing.legacyDefaults.string(forKey: "pairRoom") == nil,
              "a 2.0.0 pairing moves to pairing.json, so paired phones keep working")
        try? FileManager.default.removeItem(at: Pairing.fileURL)
        let a = Pairing.current(), b = Pairing.current()
        check(a == b, "pairing persists across reads")
        check(Pairing.valid(a), "room id \(a.room) and 16-byte base64url key")
        let attrs = try? FileManager.default.attributesOfItem(atPath: Pairing.fileURL.path)
        check((attrs?[.posixPermissions] as? Int) == 0o600, "pairing.json is readable by this user only (0600)")
        let c = Pairing.reset()
        check(c != a && Pairing.current() == c, "reset gives a new room and key, and it sticks")

        print("remote controls")
        func flagsOK(_ evs: [CGEvent], _ flag: CGEventFlags) -> Bool {
            // down/up pairs: the flag is set on presses and cleared on releases
            evs.count == 4 && evs.enumerated().allSatisfy { i, e in e.type == .flagsChanged && e.flags.contains(flag) == (i % 2 == 0) }
        }
        check(flagsOK(RemoteControl.events(.fnTwice), .maskSecondaryFn), "Fn twice: two Fn press/release pairs")
        check(flagsOK(RemoteControl.events(.controlTwice), .maskControl), "Control twice: two Control press/release pairs")
        check(flagsOK(RemoteControl.events(.rightCommandTwice), .maskCommand), "Right Command twice: two press/release pairs")
        let custom = RemoteControl.events(.custom(keyCode: 49, modifiers: CGEventFlags([.maskCommand, .maskShift]).rawValue))
        check(custom.count == 2 && custom.map { $0.type } == [.keyDown, .keyUp]
              && custom.allSatisfy { $0.getIntegerValueField(.keyboardEventKeycode) == 49 && $0.flags.contains([.maskCommand, .maskShift]) },
              "custom shortcut: one key down/up with its modifiers")
        let roundTrip = DictateShortcut.custom(keyCode: 49, modifiers: CGEventFlags.maskCommand.rawValue)
        check((try? JSONDecoder().decode(DictateShortcut.self, from: JSONEncoder().encode(roundTrip))) == roundTrip, "shortcut setting round-trips")
        let text = "Hi 👋🏽 naïve café, this is a longer sentence."
        let parts = RemoteControl.chunks(text)
        check(parts.allSatisfy { $0.count <= 16 && !UTF16.isLeadSurrogate($0.last!) }
              && String(utf16CodeUnits: parts.flatMap { $0 }, count: parts.joined().count) == text,
              "typed text is split into key events without breaking emoji (\(parts.count) events)")
        let names = ["return", "newline", "escape", "tab", "up", "down", "left", "right", "delword", "undo", "space", "playpause", "volup"]
        check(names.allSatisfy { RemoteControl.keys[$0] != nil || RemoteControl.mediaKeys[$0] != nil }, "phone key names map to Mac keys")
        check(RemoteControl.keys["rm"] == nil && RemoteControl.mediaKeys["power"] == nil, "unknown key names are ignored")
        let main = CGDisplayBounds(CGMainDisplayID())
        let far = RemoteControl.clampToDisplays(CGPoint(x: -1e6, y: -1e6))
        check(main.insetBy(dx: -1, dy: -1).contains(far) || far.x > -1e5, "pointer stays on a display (\(Int(far.x)),\(Int(far.y)))")
        let apps = RemoteControl.runningApps()
        check(!apps.isEmpty && !apps.contains { $0.id == Bundle.main.bundleIdentifier }, "app switcher lists \(apps.count) running apps, not AirMic")
        let pb = [PhoneButton(label: "Record", keyCode: 15, modifiers: CGEventFlags([.maskCommand, .maskShift]).rawValue)]
        check((try? JSONDecoder().decode([PhoneButton].self, from: JSONEncoder().encode(pb))) == pb, "phone buttons round-trip (\(pb[0].shortcutTitle))")
        check(Dictation.socketURL.path.utf8.count < 104, "audio tap socket path fits a Unix socket address")
        print("       AirMic Dictate speech recognition: \(Dictation.authorization == .authorized ? Dictation.engineDescription : "permission not granted yet")")
        print("       Accessibility for remote controls: \(RemoteControl.trusted ? "granted" : "not granted (asked for only when Remote controls is turned on)")")

        print("receiver binary")
        let bin = Receiver.binary
        check(bin != nil && FileManager.default.isExecutableFile(atPath: bin!.path), "bundled airmic-receiver is executable")

        print("coreaudio default input")
        let inputs = CoreAudioInput.inputDevices()
        check(!inputs.isEmpty, "found \(inputs.count) input devices: " +
              inputs.compactMap(CoreAudioInput.name).joined(separator: ", "))
        guard let original = CoreAudioInput.defaultInput() else { check(false, "read default input"); return 1 }
        let origName = CoreAudioInput.name(original) ?? "?"
        check(true, "current default input: \(origName)")
        let airmic = CoreAudioInput.device(uid: CoreAudioInput.airMicUID)
        print("       AirMic driver: \(airmic == nil ? "not installed (switch test uses another input)" : "installed")")

        if let target = airmic ?? inputs.first(where: { $0 != original }) {
            let name = CoreAudioInput.name(target) ?? "?"
            check(CoreAudioInput.setDefaultInput(target), "set default input -> \(name)")
            usleep(300_000)
            check(CoreAudioInput.defaultInput() == target, "default input reads back as \(name)")
            check(CoreAudioInput.setDefaultInput(original), "restore default input -> \(origName)")
            usleep(300_000)
            check(CoreAudioInput.defaultInput() == original, "default input is \(origName) again")
        } else {
            print("       (only one input device: switch test skipped)")
        }

        print(fails == 0 ? "ALL PASSED" : "FAILED (\(fails))")
        return fails == 0 ? 0 : 1
    }
}
