import SwiftUI

struct SetupView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var devices: [(name: String, uid: String)] = []

    var body: some View {
        @Bindable var app = app
        VStack(spacing: 0) {
            Form {
                Section("Audio interface") {
                    Picker("Interface", selection: $app.session.deviceUID) {
                        // The AudioBox is stored as "" rather than by its device ID,
                        // because macOS bakes the USB port into that ID, and
                        // the M4 likewise.
                        if !devices.contains(where: { isAudioBox($0.name) }) {
                            Text("AudioBox 1818VSL (not connected)").tag("")
                        }
                        if !devices.contains(where: { isM4($0.name) }) {
                            Text("MOTU M4 (not connected)").tag(MX_UID_M4)
                        }
                        if !devices.contains(where: { $0.uid == MX_HEADPHONES_DEVICE }) {
                            Text("This Mac's headphone jack (nothing in it)").tag(MX_UID_HEADPHONES)
                        }
                        ForEach(devices, id: \.uid) { d in
                            Text(d.uid == MX_HEADPHONES_DEVICE ? "This Mac's headphone jack" : d.name)
                                .tag(isAudioBox(d.name) ? "" : isM4(d.name) ? MX_UID_M4
                                     : d.uid == MX_HEADPHONES_DEVICE ? MX_UID_HEADPHONES : d.uid)
                        }
                    }
                    Picker("Sample rate", selection: $app.session.sampleRate) {
                        ForEach([44100.0, 48000, 88200, 96000], id: \.self) { r in
                            Text(r.truncatingRemainder(dividingBy: 1000) == 0
                                 ? String(format: "%.0f kHz", r / 1000) : String(format: "%.1f kHz", r / 1000)).tag(r)
                        }
                    }
                    Picker("Buffer size", selection: $app.session.bufferFrames) {
                        ForEach([16, 32, 64, 128, 256], id: \.self) { Text("\($0) samples").tag($0) }
                    }
                    Text("Smaller buffers mean less delay but more risk of dropouts. 48 kHz with 16 or 32 samples tested reliably with the AudioBox plugged directly into this Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Outputs") {
                    ForEach(0..<(app.session.outsThere / 2), id: \.self) { p in
                        Toggle(p == 0 ? "Outs 1+2 as Main" : "Outs \(2 * p + 1)+\(2 * p + 2) as one stereo mix",
                               isOn: linked(p))
                    }
                    Text("Linked outs play one stereo mix, left on the odd out and right on the even one, with a pan for each input. Use them for in-ear monitors. Unlinked, each out is its own mono mix\(app.session.isLinked(pair: 0) ? "" : ", and outs 1 and 2 are Aux 1 and Aux 2"). Linking or unlinking turns levels into pans and back, so both outs keep sounding the same, except that linking drops the even out's own EQ, compressor, delay and limit.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Keyboard") {
                    Toggle("Channel 9, Keys, from a keyboard's USB audio", isOn: keysOn)
                    Text("Off, a keyboard plugged in by USB is left alone and there's no channel 9. Turn it off when the piano comes from Jammer, as its Keyboard channel, rather than from the keyboard itself.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Jammer") {
                    Toggle("Channels from Jammer", isOn: jammerLink)
                    Text(jammerNote).font(.caption).foregroundStyle(.secondary)
                }
                if app.session.jammerLink == true, let mode = app.session.mode, !mode.spares.isEmpty {
                    Section("Spare inputs") {
                        ForEach(mode.spares, id: \.self) { c in
                            Toggle(app.session.jacks(of: .input(c)), isOn: spareOn(c))
                        }
                        Text("Nothing is meant for these. Off, they have no strip and aren't heard. Loading a mode turns them off.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Input names") {
                    ForEach(app.shownInputs, id: \.self) { c in
                        TextField(app.session.jacks(of: .input(c)), text: $app.session.channels[c].name)
                            .disabled(app.session.nameLocked(.input(c)))
                            .help(app.session.nameLock(.input(c)) ?? "")
                    }
                }
                Section("Output names") {
                    ForEach(app.session.shownMixes, id: \.self) { m in
                        TextField(app.session.outputs(ofMix: m), text: $app.session.mixes[m].name)
                    }
                }
                Section("Recording") {
                    LabeledContent("Saved to", value: "Music › VSL Mixer")
                    Button("Open recordings folder") {
                        let url = AppState.recordingsFolder
                        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                        NSWorkspace.shared.open(url)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding()
        }
        .frame(width: 520, height: 680)
        .onAppear { devices = app.availableDevices() }
    }

    private func isAudioBox(_ name: String) -> Bool { name.contains("1818") }
    /// As the engine's is_m4 has it.
    private func isM4(_ name: String) -> Bool { name == "M4" || name.contains("MOTU M4") }

    private var keysOn: Binding<Bool> {
        Binding(get: { app.session.keysOff != true }, set: { app.session.keysOff = !$0 })
    }

    /// Turning it on hides the jacks only Jammer listens to.
    private var jammerLink: Binding<Bool> {
        Binding(get: { app.session.jammerLink == true }, set: { app.session.jammerLink = $0 })
    }

    /// Turning one off hides its strip, so leave its editor.
    private func spareOn(_ c: Int) -> Binding<Bool> {
        Binding(get: { app.session.sparesOn?.contains(c) == true }, set: { on in
            var s = app.session
            s.sparesOn = ((s.sparesOn ?? []).filter { $0 != c } + (on ? [c] : [])).sorted()
            app.leaveHiddenMixes(in: s)
            app.session = s
        })
    }

    /// Linking hides the odd out's mix, so leave anything showing it.
    private func linked(_ p: Int) -> Binding<Bool> {
        Binding(get: { app.session.isLinked(pair: p) }, set: { on in
            var s = app.session
            s.link(pair: p, on)
            app.leaveHiddenMixes(in: s)
            app.session = s
        })
    }

    private var jammerNote: String {
        if app.session.jammerLink != true {
            return "What Jammer plays -- keyboard, percussion, mandolin, bass and synths -- can come in on channels of its own, each to send wherever you like. The jacks it listens to then have no strips."
        }
        if app.jammerLinkFailed { return "Couldn't open the connection to Jammer." }
        let mode = app.session.mode.map { "Set up for \($0.label). " } ?? "No mode loaded: pick one in Jammer's Rig menu. "
        return mode + (app.status.jammerAlive ? "Jammer is playing into its channels."
                       : "Waiting for Jammer. Set its audio output to the same interface as this.")
    }
}
