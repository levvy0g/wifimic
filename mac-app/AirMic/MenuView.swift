import AppKit
import SwiftUI

struct MenuView: View {
    @ObservedObject var model: AppModel
    @State private var serverDraft = ""
    @State private var showSettings = false

    private var s: Receiver.Status { model.receiver.status }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("AirMic").font(.headline)
                Spacer()
                Circle().fill(dotColor).frame(width: 8, height: 8)
                Text(headline).font(.caption).foregroundStyle(.secondary)
            }

            if !model.driverInstalled {
                Label("AirMic driver not installed. Run the installer again.", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            if let err = model.receiver.error {
                Label(err, systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(.red)
            }

            if !s.connected, let url = model.receiver.pairURL {
                VStack(spacing: 6) {
                    if let img = QRCode.image(url, size: 196) {
                        Image(nsImage: img).interpolation(.none).resizable().frame(width: 196, height: 196)
                            .padding(10).background(Color.white).cornerRadius(10)
                    }
                    Text("Scan with your phone camera").font(.caption).foregroundStyle(.secondary)
                    Button("Copy link") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url, forType: .string)
                    }.buttonStyle(.link).font(.caption)
                }.frame(maxWidth: .infinity)
            }

            VStack(alignment: .leading, spacing: 6) {
                row("Signaling", s.signaling ? "online" : "offline")
                row("Phone", phoneText)
                row("Mic", s.connected ? (s.live ? "LIVE" : "muted") : "—")
                LevelBar(level: s.live ? s.level : 0).frame(height: 6)
                if s.connected {
                    row("Buffer", String(format: "%.0f ms · %d xrun · %d lost", s.bufferMs, s.underruns, s.lost))
                }
            }.font(.callout)

            VStack(alignment: .leading, spacing: 12) {
                Toggle(isOn: $model.aiClean) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("AI Clean")
                        Text("Removes fans, hiss and keyboard noise (RNNoise, on this Mac)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.toggleStyle(.switch).font(.callout)

                Toggle(isOn: $model.remoteControls) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Remote controls")
                        Text("Dictate, Send, keys, trackpad, app switcher and your own buttons on the phone")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }.toggleStyle(.switch).font(.callout)
                if model.remoteControls {
                    if !model.accessibilityOK {
                        HStack(alignment: .top) {
                            Label("Turn on AirMic under Privacy & Security > Accessibility. If it is already on, remove it with the minus button and add it again.", systemImage: "lock.fill")
                                .font(.caption).foregroundStyle(.orange)
                            Spacer()
                            Button("Open") { RemoteControl.openAccessibilitySettings() }.font(.caption)
                        }
                    }
                    ShortcutPicker(shortcut: $model.dictateShortcut)
                    if model.dictateShortcut == .airmic { SpeechStatus(model: model) }
                    PhoneButtonsEditor(buttons: $model.phoneButtons)
                }

                Toggle("Switch macOS input to AirMic while connected", isOn: $model.autoSwitch)
                    .toggleStyle(.switch).font(.callout)
                Toggle("Open at login", isOn: $model.openAtLogin)
                    .toggleStyle(.switch).font(.callout)
            }

            Divider()
            DisclosureGroup("Settings", isExpanded: $showSettings) {
                HStack {
                    TextField("https://…pages.dev", text: $serverDraft).textFieldStyle(.roundedBorder).font(.caption)
                    Button("Apply") { model.applyServer(serverDraft) }.disabled(serverDraft == model.server)
                }
                Button("Reset pairing (new QR code; paired phones must scan again)") { model.newPairingCode() }
                    .buttonStyle(.link)
            }.font(.caption)
            HStack {
                Spacer()
                Button("Quit AirMic") { NSApp.terminate(nil) }.keyboardShortcut("q")
            }
        }
        .padding(14)
        .frame(width: 300)
        .onAppear { serverDraft = model.server }
    }

    private var headline: String {
        if !s.signaling { return "offline" }
        if s.connected { return s.live ? "live" : "connected" }
        return s.phoneOnline ? "connecting…" : "waiting for phone"
    }
    private var dotColor: Color {
        s.connected ? (s.live ? .red : .green) : (s.signaling ? .yellow : .gray)
    }
    private var phoneText: String {
        if s.connected { return s.device.isEmpty ? "connected" : "\(s.device) · connected" }
        return s.phoneOnline ? "connecting…" : "not connected"
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(.secondary); Spacer(); Text(v).monospacedDigit() }
    }
}

struct LevelBar: View {
    var level: Double
    var body: some View {
        GeometryReader { g in
            let db = level > 1e-5 ? 20 * log10(level) : -100
            let v = max(0, min(1, (db + 60) / 60))
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(v > 0.9 ? Color.red : v > 0.7 ? Color.yellow : Color.green)
                    .frame(width: g.size.width * v)
            }
        }
    }
}

/// Dictate button target: AirMic's own transcription, a macOS Dictation shortcut, or any recorded key combination.
struct ShortcutPicker: View {
    @Binding var shortcut: DictateShortcut
    @StateObject private var recorder = KeyRecorder()

    var body: some View {
        HStack {
            Text("Dictate").foregroundStyle(.secondary)
            Spacer()
            Menu(recorder.recording ? "Press keys…" : shortcut.shortTitle) {
                ForEach(DictateShortcut.presets, id: \.title) { p in Button(p.title) { recorder.stop(); shortcut = p } }
                Divider()
                Button("Record a shortcut…") { recorder.record { code, mods in shortcut = .custom(keyCode: code, modifiers: mods) } }
            }
            .lineLimit(1)
            .frame(maxWidth: 170)
            .fixedSize()
        }
        .font(.caption)
        .onDisappear { recorder.stop() }
    }
}

/// Where AirMic Dictate's speech recognition runs, and the permission it needs.
struct SpeechStatus: View {
    @ObservedObject var model: AppModel
    var body: some View {
        Group {
            switch model.speechStatus {
            case .authorized:
                Text("Speech recognition: \(Dictation.engineDescription)").foregroundStyle(.secondary)
            case .notDetermined:
                HStack {
                    Text("Needs speech recognition permission").foregroundStyle(.orange)
                    Spacer()
                    Button("Allow") { model.requestSpeech() }
                }
            default:
                HStack {
                    Text("Allow AirMic under Privacy & Security > Speech Recognition").foregroundStyle(.orange)
                    Spacer()
                    Button("Open") {
                        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition")!)
                    }
                }
            }
        }.font(.caption)
    }
}

/// Buttons shown on the phone's remote, each pressing a recorded shortcut here.
struct PhoneButtonsEditor: View {
    @Binding var buttons: [PhoneButton]
    @State private var open = false
    @StateObject private var recorder = KeyRecorder()
    @State private var recordingID: UUID?

    var body: some View {
        DisclosureGroup("Phone buttons (\(buttons.count))", isExpanded: $open) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Each button on the phone presses its shortcut on this Mac: an OBS hotkey, a DAW marker, a Raycast command.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach($buttons) { $b in
                    HStack(spacing: 6) {
                        TextField("Label", text: $b.label).textFieldStyle(.roundedBorder).frame(width: 96)
                        Button(recordingID == b.id ? "Press keys…" : b.shortcutTitle) {
                            recordingID = b.id
                            recorder.record { code, mods in
                                b.keyCode = code
                                b.modifiers = mods
                                recordingID = nil
                            }
                        }
                        Spacer()
                        Button { buttons.removeAll { $0.id == b.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                    }
                }
                if buttons.count < PhoneButton.limit {
                    Button("Add a button") { buttons.append(PhoneButton()) }.buttonStyle(.link)
                }
            }.padding(.top, 4)
        }
        .font(.caption)
        .onDisappear { recorder.stop(); recordingID = nil }
    }
}

/// Records the next key combination typed while the panel is open (Esc cancels).
final class KeyRecorder: ObservableObject {
    @Published private(set) var recording = false
    private var monitor: Any?

    func record(_ done: @escaping (UInt16, UInt64) -> Void) {
        stop()
        recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            defer { self?.stop() }
            if e.keyCode == 53 { return nil }   // Esc cancels
            var f = CGEventFlags()
            let m = e.modifierFlags
            if m.contains(.command) { f.insert(.maskCommand) }
            if m.contains(.option) { f.insert(.maskAlternate) }
            if m.contains(.control) { f.insert(.maskControl) }
            if m.contains(.shift) { f.insert(.maskShift) }
            if m.contains(.function) && !(122...126).contains(Int(e.keyCode)) { f.insert(.maskSecondaryFn) }
            done(e.keyCode, f.rawValue)
            return nil
        }
    }

    func stop() {
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
        recording = false
    }
}
