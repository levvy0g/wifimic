import AppKit
import CoreAudio
import Foundation

/// `AirMic.app/Contents/MacOS/AirMic --selftest`: checks QR round-trip and default-input switching, then exits.
/// The switching test changes the system input for a moment and always puts the original device back.
enum SelfTest {
    static func run() -> Int32 {
        var fails = 0
        func check(_ ok: Bool, _ msg: String) { print(ok ? "  ok   \(msg)" : "  FAIL \(msg)"); if !ok { fails += 1 } }

        print("qr")
        let url = "https://airmic.example.workers.dev/#r=k3m9x2q7ab&k=AbCdEfGhIjKlMnOpQrStUv"
        let img = QRCode.image(url, size: 196)
        check(img != nil, "QR image generated")
        if let img { check(QRCode.decode(img) == url, "QR decodes back to the pairing URL") }

        print("pairing")
        let suite = UserDefaults.standard
        let saved = (suite.string(forKey: "pairRoom"), suite.string(forKey: "pairKey"))
        let a = Pairing.reset(), b = Pairing.current()
        check(a == b, "pairing persists across reads")
        check(a.room.range(of: "^[a-km-z2-9]{10}$", options: .regularExpression) != nil, "room id format: \(a.room)")
        check(a.key.range(of: "^[A-Za-z0-9_-]{22}$", options: .regularExpression) != nil, "key is 16 bytes base64url")
        check(Pairing.reset() != a, "reset gives a new room and key")
        if let r = saved.0, let k = saved.1 { suite.set(r, forKey: "pairRoom"); suite.set(k, forKey: "pairKey") }
        else { suite.removeObject(forKey: "pairRoom"); suite.removeObject(forKey: "pairKey") }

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
