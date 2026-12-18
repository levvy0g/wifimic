import AVFoundation
import Foundation
import Speech

/// AirMic Dictate: transcribes the phone's audio on the Mac and hands back text to type.
///
/// Audio comes from the receiver's tap socket (the same decoded, optionally cleaned stream that goes to the
/// AirMic device), so it works whatever the Mac's input device is and needs no microphone permission.
/// Recognition runs on this Mac when macOS has the on-device model for the language, otherwise on Apple's
/// speech servers. Server recognition stops after about a minute, so long dictation is cut into segments
/// at 50 s; each segment's text is delivered as soon as it is final.
final class Dictation {
    /// listening, live text of the current segment, error (all on the main queue)
    var onUpdate: ((Bool, String, String?) -> Void)?
    /// final text of one segment, to type
    var onText: ((String) -> Void)?

    private(set) var listening = false
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private let requestLock = NSLock()
    private var task: SFSpeechRecognitionTask?
    private var segment = 0, segmentText = "", segmentDone = true, quietErrors = 0
    private var rollover: Timer?, giveUp: Timer?
    private var afterStop: (() -> Void)?
    private var fd: Int32 = -1

    static let socketURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("AirMic/tap.sock")
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!

    static var authorization: SFSpeechRecognizerAuthorizationStatus { SFSpeechRecognizer.authorizationStatus() }
    static func requestPermission(_ done: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { s in DispatchQueue.main.async { done(s == .authorized) } }
    }
    static func makeRecognizer() -> SFSpeechRecognizer? {
        SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    }
    /// Where recognition would run right now, for the menu.
    static var engineDescription: String {
        guard let r = makeRecognizer(), r.isAvailable else { return "speech recognition is not available" }
        return r.supportsOnDeviceRecognition ? "on this Mac (\(r.locale.identifier))"
            : "Apple speech servers (\(r.locale.identifier)); on this Mac once Keyboard > Dictation is on"
    }

    func toggle() { listening ? stop() : start() }

    func start() {
        guard !listening else { return }
        switch Self.authorization {
        case .notDetermined:
            Self.requestPermission { ok in ok ? self.start() : self.fail("Speech recognition was not allowed on the Mac") }
            return
        case .authorized: break
        default:
            fail("Allow AirMic under Privacy & Security > Speech Recognition on the Mac"); return
        }
        guard let r = Self.makeRecognizer(), r.isAvailable else { fail("Speech recognition is not available on the Mac"); return }
        guard connect() else { fail("No audio from the phone yet"); return }
        recognizer = r
        listening = true
        quietErrors = 0
        beginSegment()
        let fd = self.fd
        Thread.detachNewThread { [weak self] in self?.readLoop(fd) }
    }

    /// Stops listening; the text heard so far is delivered first, then `then` runs (e.g. press Return).
    func stop(then: (() -> Void)? = nil) {
        guard listening else { then?(); return }
        listening = false
        afterStop = then
        disconnect()
        rollover?.invalidate()
        withRequest { $0?.endAudio() }
        // The final result normally arrives within a second; don't wait forever for it.
        giveUp?.invalidate()
        giveUp = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            guard let self else { return }
            self.finishSegment(self.segment, text: self.segmentText, error: nil)
        }
    }

    private func fail(_ message: String) {
        DispatchQueue.main.async { self.onUpdate?(false, "", message) }
    }

    // MARK: segments

    private func beginSegment() {
        guard let r = recognizer else { return }
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if r.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        setRequest(req)
        segment += 1
        let id = segment
        segmentText = ""
        segmentDone = false
        task = r.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, id == self.segment, !self.segmentDone else { return }
                if let result {
                    self.segmentText = result.bestTranscription.formattedString
                    self.onUpdate?(self.listening, self.segmentText, nil)
                }
                if result?.isFinal == true || error != nil {
                    self.finishSegment(id, text: self.segmentText, error: error)
                }
            }
        }
        rollover?.invalidate()
        rollover = Timer.scheduledTimer(withTimeInterval: 50, repeats: false) { [weak self] _ in
            self?.withRequest { $0?.endAudio() }   // final result, then the next segment starts
        }
    }

    private func finishSegment(_ id: Int, text: String, error: Error?) {
        guard id == segment, !segmentDone else { return }
        segmentDone = true
        rollover?.invalidate()
        giveUp?.invalidate()
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { onText?(text); quietErrors = 0 }
        if listening {
            // A segment with no speech ends with an error; keep listening unless that keeps happening.
            if text.isEmpty, error != nil { quietErrors += 1 }
            if quietErrors >= 3 {
                stop()
                onUpdate?(false, "", "Stopped: no speech heard")
                return
            }
            beginSegment()
        } else {
            setRequest(nil)
            task = nil
            let message = text.isEmpty ? error.map { "Nothing typed: \($0.localizedDescription)" } : nil
            onUpdate?(false, text, message)
            let then = afterStop
            afterStop = nil
            then?()
        }
    }

    private func setRequest(_ r: SFSpeechAudioBufferRecognitionRequest?) {
        requestLock.lock()
        request = r
        requestLock.unlock()
    }
    private func withRequest(_ f: (SFSpeechAudioBufferRecognitionRequest?) -> Void) {
        requestLock.lock()
        f(request)
        requestLock.unlock()
    }

    // MARK: audio from the receiver's tap

    private func connect() -> Bool {
        let s = socket(AF_UNIX, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Self.socketURL.path
        guard path.utf8.count < MemoryLayout.size(ofValue: addr.sun_path) else { close(s); return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        if !ok { close(s); return false }
        fd = s
        return true
    }

    private func disconnect() {
        if fd >= 0 { shutdown(fd, SHUT_RDWR); close(fd); fd = -1 }
    }

    private func readLoop(_ fd: Int32) {
        var bytes = [UInt8](repeating: 0, count: 4 * 4800), carry = [UInt8]()
        while true {
            let n = read(fd, &bytes, bytes.count)
            if n <= 0 { return }
            carry.append(contentsOf: bytes[0..<n])
            let frames = carry.count / 4
            guard frames > 0, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames))
            else { continue }
            buf.frameLength = AVAudioFrameCount(frames)
            carry.withUnsafeBytes { raw in
                let dst = buf.floatChannelData![0]
                for i in 0..<frames { dst[i] = raw.loadUnaligned(fromByteOffset: i * 4, as: Float.self) }
            }
            carry.removeFirst(frames * 4)
            withRequest { $0?.append(buf) }
        }
    }
}
