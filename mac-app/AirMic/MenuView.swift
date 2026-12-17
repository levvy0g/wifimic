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

            Toggle("Switch macOS input to AirMic while connected", isOn: $model.autoSwitch)
                .toggleStyle(.switch).font(.callout)
            Toggle("Open at login", isOn: $model.openAtLogin)
                .toggleStyle(.switch).font(.callout)

            Divider()
            DisclosureGroup("Settings", isExpanded: $showSettings) {
                HStack {
                    TextField("https://…workers.dev", text: $serverDraft).textFieldStyle(.roundedBorder).font(.caption)
                    Button("Apply") { model.applyServer(serverDraft) }.disabled(serverDraft == model.server)
                }
                Button("New pairing code (old phone links stop working)") { model.newPairingCode() }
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
