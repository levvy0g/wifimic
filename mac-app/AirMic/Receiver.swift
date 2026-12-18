import AppKit
import CoreImage
import Foundation
import Security

/// Supervises the bundled Go WebRTC receiver (Contents/Resources/airmic-receiver).
/// It reports JSON lines on stdout; its stdin is a pipe, so it exits by itself if this app dies.
final class Receiver: ObservableObject {
    struct Status {
        var signaling = false, phoneOnline = false, live = false
        var peer = "waiting", device = ""
        var level = 0.0, bufferMs = 0.0
        var underruns = 0, drops = 0, lost = 0
        var clean = false, controls = false
        var connected: Bool { peer == "connected" }
    }

    @Published private(set) var pairURL: String?
    @Published private(set) var status = Status()
    @Published private(set) var error: String?

    private var process: Process?
    private var stdinPipe: Pipe?
    private var buffer = Data()
    private var stopping = false
    private var server = ""

    /// RNNoise state to start the receiver with (the menu's AI Clean setting).
    var cleanAtLaunch = false
    /// Called on the main queue after each (re)launch, to push current settings down.
    var onLaunch: (() -> Void)?
    /// Remote action from the phone ({"a": "key", "k": "escape"} ...), already validated and rate-limited
    /// by the receiver, and only sent while remote controls are on.
    var onAction: (([String: Any]) -> Void)?

    /// Sends a message to the phone's controls channel (the receiver drops it unless controls are on).
    func toPhone(_ msg: [String: Any]) { send(["cmd": "phone", "msg": msg]) }

    /// One command line on the receiver's stdin, e.g. ["cmd": "clean", "on": true].
    func send(_ cmd: [String: Any]) {
        guard let h = stdinPipe?.fileHandleForWriting, process?.isRunning == true,
              var line = try? JSONSerialization.data(withJSONObject: cmd) else { return }
        line.append(0x0A)
        try? h.write(contentsOf: line)
    }

    static var binary: URL? {
        if let p = ProcessInfo.processInfo.environment["AIRMIC_RECEIVER"] { return URL(fileURLWithPath: p) }
        return Bundle.main.url(forResource: "airmic-receiver", withExtension: nil)
    }

    func start(server: String) {
        self.server = server
        stopping = false
        launch()
    }

    func restart(server: String) {
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.start(server: server) }
    }

    func stop() {
        stopping = true
        try? stdinPipe?.fileHandleForWriting.close()  // receiver exits on stdin EOF
        process?.terminate()
        process = nil
    }

    private func launch() {
        guard let bin = Self.binary else { error = "airmic-receiver missing from the app bundle"; return }
        let p = Process()
        p.executableURL = bin
        let pairing = Pairing.current()
        p.arguments = ["-server", server, "-room", pairing.room, "-key", pairing.key, "-exit-on-stdin-eof",
                       "-tap", Dictation.socketURL.path]
            + (cleanAtLaunch ? ["-clean"] : [])
        let out = Pipe(), inp = Pipe()
        p.standardOutput = out
        p.standardInput = inp
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            if chunk.isEmpty { h.readabilityHandler = nil; return }
            self?.consume(chunk)
        }
        p.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, !self.stopping else { return }
                self.status = Status()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { if !self.stopping { self.launch() } }
            }
        }
        do {
            try p.run()
            process = p
            stdinPipe = inp
            error = nil
            onLaunch?()
        } catch {
            self.error = "cannot start receiver: \(error.localizedDescription)"
        }
    }

    private func consume(_ chunk: Data) {
        buffer.append(chunk)
        while let nl = buffer.firstIndex(of: 0x0A) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            DispatchQueue.main.async { self.handle(obj) }
        }
    }

    private func handle(_ o: [String: Any]) {
        switch o["ev"] as? String {
        case "pair":
            pairURL = o["url"] as? String
        case "error":
            let m = o["message"] as? String ?? ""
            error = m.isEmpty ? nil : m
        case "status":
            var s = Status()
            s.signaling = o["signaling"] as? Bool ?? false
            s.phoneOnline = o["phoneOnline"] as? Bool ?? false
            s.live = o["live"] as? Bool ?? false
            s.peer = o["peer"] as? String ?? "waiting"
            s.device = o["device"] as? String ?? ""
            s.level = o["level"] as? Double ?? 0
            s.bufferMs = o["bufferMs"] as? Double ?? 0
            s.underruns = o["underruns"] as? Int ?? 0
            s.drops = o["drops"] as? Int ?? 0
            s.lost = o["lostPackets"] as? Int ?? 0
            s.clean = o["clean"] as? Bool ?? false
            s.controls = o["controls"] as? Bool ?? false
            status = s
        case "action":
            if o["a"] is String { onAction?(o) }
        default:
            break
        }
    }
}

/// Room id + secret, kept across launches so a phone's saved link (or Home Screen icon) keeps working.
/// Stored in ~/Library/Application Support/AirMic/pairing.json, readable by this user only.
/// Same formats as the receiver: room = 10 chars of an unambiguous alphabet, key = 16 random bytes, base64url.
enum Pairing {
    struct Code: Codable, Equatable { var room: String; var key: String }

    private static let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")
    /// Overridable for the self-test.
    static var fileURL: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AirMic/pairing.json")
    /// Where AirMic 2.0.0 kept the pairing. Overridable for the self-test, which must never touch the real one.
    static var legacyDefaults: UserDefaults = .standard

    static func current() -> Code {
        if let data = try? Data(contentsOf: fileURL), let c = try? JSONDecoder().decode(Code.self, from: data), valid(c) {
            return c
        }
        // Pairing from AirMic 2.0.0 (UserDefaults): carry it over so existing phone links keep working.
        let d = legacyDefaults
        if let r = d.string(forKey: "pairRoom"), let k = d.string(forKey: "pairKey"), valid(Code(room: r, key: k)) {
            let c = Code(room: r, key: k)
            if save(c) { d.removeObject(forKey: "pairRoom"); d.removeObject(forKey: "pairKey") }
            return c
        }
        return reset()
    }

    /// New room and secret: every phone paired before has to scan the new QR code.
    @discardableResult
    static func reset() -> Code {
        var rng = SystemRandomNumberGenerator()
        let room = String((0..<10).map { _ in alphabet[Int(rng.next(upperBound: UInt32(alphabet.count)))] })
        var bytes = [UInt8](repeating: 0, count: 16)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        let key = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let c = Code(room: room, key: key)
        save(c)
        return c
    }

    static func valid(_ c: Code) -> Bool {
        c.room.range(of: "^[a-km-z2-9]{10}$", options: .regularExpression) != nil &&
        c.key.range(of: "^[A-Za-z0-9_-]{22}$", options: .regularExpression) != nil
    }

    @discardableResult
    private static func save(_ c: Code) -> Bool {
        let fm = FileManager.default, dir = fileURL.deletingLastPathComponent()
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(c)
            let tmp = dir.appendingPathComponent(".pairing.\(getpid()).tmp")
            guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
            if fm.fileExists(atPath: fileURL.path) { _ = try fm.replaceItemAt(fileURL, withItemAt: tmp) }
            else { try fm.moveItem(at: tmp, to: fileURL) }
            return true
        } catch {
            NSLog("AirMic: cannot save pairing: \(error.localizedDescription)")
            return false
        }
    }
}

enum QRCode {
    /// Crisp QR image (nearest-neighbour scaled) for a string.
    static func image(_ text: String, size: CGFloat = 200) -> NSImage? {
        guard let f = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        f.setValue(Data(text.utf8), forKey: "inputMessage")
        f.setValue("M", forKey: "inputCorrectionLevel")
        guard let ci = f.outputImage else { return nil }
        let scale = (size / ci.extent.width).rounded(.down)
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let rep = NSCIImageRep(ciImage: scaled)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }

    /// Decodes a QR image back to text (used by the self-test).
    static func decode(_ image: NSImage) -> String? {
        guard let tiff = image.tiffRepresentation, let ci = CIImage(data: tiff),
              let det = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        else { return nil }
        return (det.features(in: ci).first as? CIQRCodeFeature)?.messageString
    }
}
