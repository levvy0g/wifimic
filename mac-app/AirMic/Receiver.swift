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
        p.arguments = ["-server", server, "-room", pairing.room, "-key", pairing.key, "-exit-on-stdin-eof"]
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
            status = s
        default:
            break
        }
    }
}

/// Room id + secret, kept across launches so a phone's saved link (or home-screen icon) keeps working.
/// Same formats as the receiver: room = 10 chars of an unambiguous alphabet, key = 16 random bytes, base64url.
enum Pairing {
    private static let roomKey = "pairRoom", secretKey = "pairKey"
    private static let alphabet = Array("abcdefghijkmnpqrstuvwxyz23456789")

    static func current() -> (room: String, key: String) {
        let d = UserDefaults.standard
        if let r = d.string(forKey: roomKey), let k = d.string(forKey: secretKey) { return (r, k) }
        return reset()
    }

    /// New room and secret: every link handed out before stops working.
    @discardableResult
    static func reset() -> (room: String, key: String) {
        var rng = SystemRandomNumberGenerator()
        let room = String((0..<10).map { _ in alphabet[Int(rng.next(upperBound: UInt32(alphabet.count)))] })
        var bytes = [UInt8](repeating: 0, count: 16)
        precondition(SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess)
        let key = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        UserDefaults.standard.set(room, forKey: roomKey)
        UserDefaults.standard.set(key, forKey: secretKey)
        return (room, key)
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
