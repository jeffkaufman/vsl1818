import AppKit
import AVFoundation
import IOKit.pwr_mgt
import Observation
import os

private let engineLog = Logger(subsystem: "com.jefftk.vslmixer", category: "engine")

enum Route: Equatable {
    case mixer
    case eq(Strip)
    case comp(Strip)
    case feedback
    /// What one of Jammer's channels is made of, each part with a trim; or,
    /// with `group`, what one of those parts is made of.
    case parts(Int, group: Int? = nil)
}

/// One of the things Jammer mixes onto a channel of its: a voice, an effect.
struct JammerSource: Identifiable, Equatable {
    let id: Int        // Jammer's number for it
    var name: String
    var detail: String // the voice it's on, say
    var channel: Int   // the channel it's part of
    var parent: Int?   // the source that's the group it's in
}

/// Meter readings in dBFS, with display ballistics applied.
@MainActor @Observable
final class Meters {
    var input = Array(repeating: -120.0, count: channelCount)
    var gainReduction = Array(repeating: 0.0, count: channelCount)
    var mixIn = Array(repeating: -120.0, count: mixCount)   // before the output's processing
    var mixGainReduction = Array(repeating: 0.0, count: mixCount)
    var mix = Array(repeating: -120.0, count: mixCount)
    var out = Array(repeating: -120.0, count: mixCount)     // per jack
    var limit = Array(repeating: 0.0, count: mixCount)      // limiter gain reduction, held briefly
    var source = Array(repeating: -120.0, count: Int(MX_JAMMER_SOURCES))   // Jammer's sources, before their trims
    // Latched until clicked, so a clip mid-tune isn't missed.
    var inputClipped = Array(repeating: false, count: channelCount)
    var mixClipped = Array(repeating: false, count: mixCount)

    /// Inputs come from a 24-bit converter, which tops out just under 1.0;
    /// outputs clip at the converter once they pass 1.0.
    static let inputClipLevel: Float = 0.99
    static let outputClipLevel: Float = 1.0

    /// What goes into a strip's EQ and compressor.
    func level(before s: Strip) -> Double {
        switch s {
        case .input(let c): input[c]
        case .output(let m): mixIn[m]
        }
    }

    func gainReduction(of s: Strip) -> Double {
        switch s {
        case .input(let c): gainReduction[c]
        case .output(let m): mixGainReduction[m]
        }
    }
}

struct AudioStatus: Equatable {
    enum State: Equatable {
        case starting
        case running
        case problem(String)
        case needsPermission
    }
    var state = State.starting
    var sampleRate = 0.0
    var bufferFrames = 0
    var latencyMs = 0.0
    var dropouts = 0
    var jammerLinked = false   // Jammer's channels are wanted
    var jammerAlive = false    // and Jammer is playing into them
    var keyboard = false       // channel 9's keyboard is plugged in
}

struct ActiveRecording {
    let folder: URL
    let started: Date
    let inputs: [(channel: Int, name: String)]   // a file for each, in this order
    let sampleRate: Double
    /// With Jammer linked, the MIDI played into it is recorded too.
    let jammer: Bool

    var tracks: Int { inputs.count }
}

@MainActor @Observable
final class AppState {
    var session: Session {
        didSet { sessionChanged(from: oldValue) }
    }
    var selectedMix = 0
    var route = Route.mixer {
        didSet {
            editingName = nil
            if route == .mixer || route == .feedback { editorReturn = route }
        }
    }
    /// Where the EQ and compressor editors go back to: the screen they were opened from.
    private(set) var editorReturn = Route.mixer
    var editingName: Strip?   // the mixer name being renamed in place, if any
    var showSetup = false
    var status = AudioStatus()
    var jammerLinkFailed = false
    /// What Jammer says its channels are made of, and each one's trim in dB
    /// (by `JammerSource.id`).  Jammer's to remember, not the session's.
    var jammerSources: [JammerSource] = []
    var jammerTrims = Array(repeating: 0.0, count: Int(MX_JAMMER_SOURCES))
    var recording: ActiveRecording?
    var lastRecording: URL?
    var recordingError: String?
    var recordingSecondsLeft: Double?
    var showPhones = false
    var remoteStatus = RemoteServer.Status.off
    var remoteConnections: [String] = []   // e.g. "Aux 4 (Fiddle)", "Whole board"
    var now = Date()
    let meters = Meters()
    let spectrum = Spectrum()
    let inputSpectra = (0..<channelCount).map { _ in Spectrum() }   // for the feedback screen

    @ObservationIgnored private let engine: OpaquePointer = mx_engine_create()
    @ObservationIgnored private var meterTimer: Timer?
    @ObservationIgnored private var watchdogTimer: Timer?
    @ObservationIgnored private var lastJammerLag: Int32 = 0
    @ObservationIgnored private var jammerSourcesSeq: UInt32?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var permissionGranted = false
    @ObservationIgnored private var lastCallbacks: UInt64 = 0
    @ObservationIgnored private var stalledTicks = 0
    @ObservationIgnored private var retryTicks = 0
    @ObservationIgnored private var failedRestarts = 0
    @ObservationIgnored private var meterTicks = 0
    @ObservationIgnored private(set) var remote: RemoteServer!
    @ObservationIgnored private var sleepAssertion: IOPMAssertionID = 0
    @ObservationIgnored private var activationObservers: [NSObjectProtocol] = []
    @ObservationIgnored private var midiRecorder: MidiRecorder?   // made once Jammer is linked

    init() {
        session = Self.loadSession() ?? .initial
        pushAll()
        refreshScenes()
        remote = RemoteServer(app: self)
        if session.remoteCode == nil { session.remoteCode = Self.newPasscode() }
        if session.remoteEnabled == true { remote.start() }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readMeters() }
        }
        watchdogTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchdog() }
        }
        RunLoop.main.add(meterTimer!, forMode: .common)
        RunLoop.main.add(watchdogTimer!, forMode: .common)
        requestMicrophone()
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            activationObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updateSleepAssertion() }
            })
        }
    }

    func shutdown() {
        allowSleep()
        remote?.stop()
        stopRecording()
        mx_engine_stop(engine)
        saveNow()
    }

    // MARK: - engine

    private func requestMicrophone() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            permissionGranted = true
            startEngine()
        case .notDetermined:
            status.state = .problem("Waiting for microphone permission")
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                Task { @MainActor in
                    self.permissionGranted = granted
                    if granted { self.startEngine() } else { self.status.state = .needsPermission }
                }
            }
        default:
            status.state = .needsPermission
        }
    }

    private func startEngine() {
        let err = session.deviceUID.withCString {
            mx_engine_start(engine, $0, session.sampleRate, UInt32(session.bufferFrames))
        }
        var st = mx_stats()
        mx_engine_get_stats(engine, &st)
        lastCallbacks = st.callbacks   // cumulative across restarts
        stalledTicks = 0
        retryTicks = 4
        switch err {
        case 0:
            status.state = .running
            refreshStats()
            engineLog.info("""
                audio started: asked for \(self.session.bufferFrames, privacy: .public) frames, \
                got \(self.status.bufferFrames, privacy: .public), \
                \(self.status.latencyMs, format: .fixed(precision: 1), privacy: .public) ms in to out
                """)
        case Int32(MX_ERR_NO_DEVICE):
            switch session.deviceUID {
            case MX_UID_M4: status.state = .problem("M4 not connected")
            case MX_UID_HEADPHONES: status.state = .problem("Nothing in the Mac's headphone jack")
            default: status.state = .problem("Interface not connected")
            }
        case Int32(MX_ERR_TOO_FEW_CHANNELS):
            status.state = .problem("This interface has too few inputs and outputs")
        default:
            status.state = .problem("Couldn't start audio (error \(err))")
        }
    }

    private func restartEngine() {
        mx_engine_stop(engine)
        if permissionGranted { startEngine() }
    }

    private func refreshStats() {
        var st = mx_stats()
        mx_engine_get_stats(engine, &st)
        status.sampleRate = st.sample_rate
        status.bufferFrames = Int(st.buffer_frames)
        status.latencyMs = st.sample_rate > 0 ? 1000 * Double(st.latency_frames) / st.sample_rate : 0
        status.dropouts = Int(st.dropouts)
        status.jammerLinked = st.jammer_linked
        status.jammerAlive = st.jammer_alive
        status.keyboard = st.keyboard
    }

    /// The inputs with strips, in order: the jacks and Jammer's channels, as
    /// the mode has them, and channel 9 while its keyboard is plugged in.
    var shownInputs: [Int] { session.shownInputs(keyboard: status.keyboard) }

    /// Every half second: notice stalls, unplugs and outside sample-rate
    /// changes, and bring the audio back without anyone touching the laptop.
    private func watchdog() {
        now = Date()
        updateRecordingTimeLeft()
        updateSleepAssertion()
        exchangeMode()
        refreshJammerSources()
        guard permissionGranted else { return }
        var st = mx_stats()
        mx_engine_get_stats(engine, &st)

        if !st.running {
            retryTicks -= 1
            if retryTicks <= 0 { startEngine() }
            return
        }

        if abs(st.jammer_lag_frames - lastJammerLag) > 64 {
            engineLog.info("reading Jammer \(st.jammer_lag_frames, privacy: .public) frames behind")
            lastJammerLag = st.jammer_lag_frames
        }
        stalledTicks = st.callbacks == lastCallbacks ? stalledTicks + 1 : 0
        if stalledTicks == 0 { failedRestarts = 0 }
        lastCallbacks = st.callbacks
        // Not listened for at all while it's turned off in Setup, which is
        // what hides channel 9 everywhere: as if it weren't plugged in.
        mx_engine_poll_keyboard(engine, session.keysOff == true ? nil : keyboardDeviceName)
        refreshStats()

        if !st.alive {
            mx_engine_stop(engine)
            status.state = .problem("Interface disconnected — waiting for it")
        } else if stalledTicks >= 3 {
            failedRestarts += 1
            restartEngine()   // an in-progress recording keeps going across the restart
            if failedRestarts >= 3 {
                status.state = .problem("Interface isn't sending audio — try switching it off and on")
            }
        } else if st.sample_rate > 0 && st.sample_rate != session.sampleRate {
            stopRecording()
            restartEngine()
        } else if stalledTicks == 0 && status.state != .running {
            status.state = .running
        }
    }

    /// Jammer's Rig menu asks for modes, and has already asked whoever's at it
    /// if this board is worth keeping: it's told so here, twice a second.
    private func exchangeMode() {
        func exchange() -> RigMode? {
            var flags: UInt32 = 0
            if session.boardTouched { flags |= UInt32(MX_BOARD_TOUCHED) }
            if recording != nil { flags |= UInt32(MX_BOARD_RECORDING) }
            return RigMode(rawValue: Int(mx_engine_exchange_mode(engine, Int32(session.mode?.rawValue ?? 0), flags)))
        }
        guard let wanted = exchange() else { return }
        loadMode(wanted)
        _ = exchange()   // so Jammer follows without waiting for the next time
    }

    /// The sources Jammer lists, whenever it says they've changed.
    private func refreshJammerSources() {
        var seq: UInt32 = 0
        let n = session.jammerLink == true ? Int(mx_engine_jammer_sources(engine, &seq)) : 0
        if n == 0 {
            if !jammerSources.isEmpty { jammerSources = [] }
            jammerSourcesSeq = nil
            if case .parts = route { route = .mixer }
            return
        }
        guard seq != jammerSourcesSeq else { return }
        jammerSourcesSeq = seq
        var name = [CChar](repeating: 0, count: Int(MX_JAMMER_NAME))
        var detail = [CChar](repeating: 0, count: Int(MX_JAMMER_DETAIL))
        var parent: Int32 = -1
        let sources = (0..<n).compactMap { i -> JammerSource? in
            let channel = Int(mx_engine_jammer_source(engine, Int32(i), &name, &detail, &parent))
            return channel < 0 ? nil : JammerSource(id: i, name: String(cString: name),
                                                    detail: String(cString: detail), channel: channel,
                                                    parent: parent < 0 ? nil : Int(parent))
        }
        if sources != jammerSources { jammerSources = sources }
        if case .parts(let c, let group?) = route, !sources.contains(where: { $0.id == group && $0.channel == c }) {
            route = .parts(c)
        }
    }

    /// What a channel is made of, or with `group`, what that part of it is.
    func jammerSources(of channel: Int, in group: Int? = nil) -> [JammerSource] {
        jammerSources.filter { $0.channel == channel && $0.parent == group }
    }

    /// Whether a source is a group: others are in it.
    func isJammerGroup(_ source: Int) -> Bool {
        jammerSources.contains { $0.parent == source }
    }

    /// A source's trim, in dB; `-.infinity` is off.  Jammer plays and keeps it.
    func setJammerTrim(_ source: Int, db: Double) {
        let d = db.isInfinite ? Double(MX_JAMMER_TRIM_OFF_DB) : db
        jammerTrims[source] = d
        mx_engine_set_jammer_trim(engine, Int32(source), Float(d))
    }

    /// The trims as Jammer has them, and how loud each source is: only while
    /// they're on screen, since reading a peak takes it.
    private func readJammerLevels(fall: Double) {
        guard case .parts = route else { return }
        refreshJammerSources()
        var trims = [Float](repeating: 0, count: Int(MX_JAMMER_SOURCES))
        var peaks = [Float](repeating: 0, count: Int(MX_JAMMER_SOURCES))
        mx_engine_jammer_levels(engine, &trims, &peaks)
        for i in trims.indices {
            let db = Double(trims[i])
            if abs(db - jammerTrims[i]) > 0.001 { jammerTrims[i] = db }
            let peak = peaks[i] > 0 ? 20 * log10(Double(peaks[i])) : -120
            let shown = max(peak, meters.source[i] - fall)
            if shown != meters.source[i] { meters.source[i] = shown }
        }
    }

    private func readMeters() {
        var raw = mx_meters()
        mx_engine_read_meters(engine, &raw)
        let input = withUnsafeBytes(of: raw.in_peak) { Array($0.bindMemory(to: Float.self)) }
        let gr = withUnsafeBytes(of: raw.gr_db) { Array($0.bindMemory(to: Float.self)) }
        let mixIn = withUnsafeBytes(of: raw.mix_in_peak) { Array($0.bindMemory(to: Float.self)) }
        let mixGR = withUnsafeBytes(of: raw.mix_gr_db) { Array($0.bindMemory(to: Float.self)) }
        let mix = withUnsafeBytes(of: raw.mix_peak) { Array($0.bindMemory(to: Float.self)) }
        let out = withUnsafeBytes(of: raw.out_peak) { Array($0.bindMemory(to: Float.self)) }
        let limit = withUnsafeBytes(of: raw.limit_gr_db) { Array($0.bindMemory(to: Float.self)) }
        // Peaks jump up immediately and fall back at 24 dB/s.
        let fall = 24.0 / 30
        func ballistic(_ old: Double, _ peak: Float) -> Double {
            let db = peak > 0 ? 20 * log10(Double(peak)) : -120
            return max(db, old - fall)
        }
        for c in 0..<channelCount {
            meters.input[c] = ballistic(meters.input[c], input[c])
            meters.gainReduction[c] = Double(gr[c])
            if input[c] >= Meters.inputClipLevel && !meters.inputClipped[c] { meters.inputClipped[c] = true }
        }
        for m in 0..<mixCount {
            meters.mixIn[m] = ballistic(meters.mixIn[m], mixIn[m])
            meters.mixGainReduction[m] = Double(mixGR[m])
            meters.mix[m] = ballistic(meters.mix[m], mix[m])
            meters.out[m] = ballistic(meters.out[m], out[m])
            // The limiter acts in a moment; hold what it did so it can be seen.
            meters.limit[m] = max(Double(limit[m]), meters.limit[m] - fall / 4)
            if mix[m] >= Meters.outputClipLevel && !meters.mixClipped[m] { meters.mixClipped[m] = true }
        }
        readJammerLevels(fall: fall)
        let rate = status.sampleRate > 0 ? status.sampleRate : session.sampleRate
        if case .eq(let strip) = route {
            spectrum.update(engine: engine, source: strip.scopeSource, sampleRate: rate)
        } else if route == .feedback {
            for c in 0..<channelCount {
                inputSpectra[c].update(engine: engine, source: Strip.input(c).scopeSource, sampleRate: rate)
            }
        }
        meterTicks += 1
        if meterTicks % 2 == 0 { remote?.broadcastMeters(meters) }
    }

    // MARK: - sleep

    /// Keeps the Mac awake with the display on, undimmed and unlocked while
    /// the mixer is in front and audio is running, so a quiet stretch of a
    /// dance doesn't dim, lock or sleep it.  (Locking follows the screen
    /// saver and display sleep, which this holds off.)  Closing the lid
    /// still sleeps it; macOS doesn't let apps prevent that.
    private func updateSleepAssertion() {
        if NSApp.isActive && status.state == .running {
            guard sleepAssertion == 0 else { return }
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "VSL Mixer is running live sound" as CFString, &sleepAssertion)
        } else {
            allowSleep()
        }
    }

    private func allowSleep() {
        if sleepAssertion != 0 { IOPMAssertionRelease(sleepAssertion) }
        sleepAssertion = 0
    }

    // MARK: - settings

    private func sessionChanged(from old: Session) {
        if old.deviceUID != session.deviceUID || old.sampleRate != session.sampleRate
            || old.bufferFrames != session.bufferFrames {
            if old.sampleRate != session.sampleRate { stopRecording() }
            restartEngine()
        }
        if old.remoteEnabled != session.remoteEnabled {
            if session.remoteEnabled == true { remote?.start() } else { remote?.stop() }
        }
        if old.remoteCode != session.remoteCode && old.remoteCode != nil { remote?.revokeBoard() }
        pushAll()
        remote?.markDirty()
        scheduleSave()
    }

    // MARK: - phones

    static func newPasscode() -> String { String(format: "%04d", Int.random(in: 0...9999)) }

    func remoteClientsChanged() {
        remoteConnections = (remote?.roles ?? []).map { role in
            switch role {
            case .board: return "Whole board"
            case .aux(let m): return session.mixes[m].name
            default: return ""
            }
        }.filter { !$0.isEmpty }.sorted()
    }

    private func pushAll() {
        // Listening for MIDI from when Jammer is linked, not from the first
        // recording, so Jammer has found VSL Mixer's own source by then.
        if session.jammerLink == true && midiRecorder == nil { midiRecorder = MidiRecorder() }
        let linkFailed = !mx_engine_set_jammer_link(engine, session.jammerLink == true)
        if linkFailed != jammerLinkFailed { jammerLinkFailed = linkFailed }
        for p in 0..<pairCount { mx_engine_set_linked(engine, Int32(p), session.isLinked(pair: p)) }
        let sparesOff = session.sparesOff
        for (c, ch) in session.channels.enumerated() {
            var s = ch.engineSettings
            mx_engine_set_channel(engine, Int32(c), &s)
            mx_engine_set_mute(engine, Int32(c), ch.muted || sparesOff.contains(c))
        }
        for (m, mix) in session.mixes.enumerated() {
            var s = mix.processing.engineSettings
            mx_engine_set_mix_processing(engine, Int32(m), &s)
            mx_engine_set_mix_mute(engine, Int32(m), mix.processing.muted)
            mx_engine_set_mix_delay(engine, Int32(m), Float(mix.delayMs))
            mx_engine_set_master(engine, Int32(m), FaderScale.gain(mix.master))
            mx_engine_set_mix_limit(engine, Int32(m), Float(mix.limitDb))
            for (c, pos) in mix.sends.enumerated() {
                mx_engine_set_send(engine, Int32(m), Int32(c), FaderScale.gain(pos))
                mx_engine_set_pan(engine, Int32(m), Int32(c), Float(mix.pans[c]))
            }
        }
    }

    func availableDevices() -> [(name: String, uid: String)] {
        var list = [mx_device_info](repeating: mx_device_info(), count: 32)
        let n = Int(mx_list_devices(&list, 32))
        return list.prefix(n).map { d in
            var d = d
            let name = withUnsafePointer(to: &d.name) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            let uid = withUnsafePointer(to: &d.uid) { String(cString: UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self)) }
            return (name, uid)
        }
    }

    // MARK: - recording

    static var recordingsFolder: URL {
        FileManager.default.urls(for: .musicDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VSL Mixer", isDirectory: true)
    }

    func toggleRecording() {
        if recording != nil { stopRecording() } else { startRecording() }
    }

    private func startRecording() {
        recordingError = nil
        guard case .running = status.state else {
            recordingError = "Audio isn't running"
            return
        }
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let folder = Self.recordingsFolder.appendingPathComponent(stamp.string(from: Date()), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            recordingError = "Couldn't create \(folder.path)"
            return
        }
        let jammer = session.jammerLink == true
        // Every strip, and then the jacks that have none because they only
        // feed Jammer: with the MIDI, what it takes to play this through
        // Jammer again.  Its --render finds them by these names.
        let inputs = shownInputs.map { ($0, session.channels[$0].name) }
            + session.jammerJacks.map { ($0, "In \($0 + 1) (jack)") }
        let mask = inputs.reduce(UInt32(0)) { $0 | 1 << UInt32($1.0) }
        let err = folder.path.withCString { mx_engine_record_start(engine, $0, mask) }
        if err != 0 {
            recordingError = "Couldn't create the recording files"
            return
        }
        recording = ActiveRecording(folder: folder, started: Date(),
                                    inputs: inputs,
                                    sampleRate: status.sampleRate, jammer: jammer)
        if jammer {
            midiRecorder?.start(engine: engine, sampleRate: status.sampleRate)
        }
    }

    /// Until the disk's full.  A track's WAV file can't pass 4 GB, but the
    /// engine goes on to another before it does.
    private func updateRecordingTimeLeft() {
        guard let rec = recording, status.sampleRate > 0 else { recordingSecondsLeft = nil; return }
        let trackBytesPerSecond = 4 * status.sampleRate   // 32-bit float
        if let free = try? rec.folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage {
            let left = Double(free) / (trackBytesPerSecond * Double(rec.tracks))
            recordingSecondsLeft = max(0, left)
            if left <= 1 {
                stopRecording()   // closes the files cleanly instead of failing mid-write
                recordingError = "Recording stopped: disk full"
                return
            }
        } else {
            recordingSecondsLeft = nil
        }
        var st = mx_stats()
        mx_engine_get_stats(engine, &st)
        if st.record_failed {
            stopRecording()
            recordingError = "Recording stopped: couldn't make new files after 4 GB"
        }
    }

    private func stopRecording() {
        guard let rec = recording else { return }
        mx_engine_record_stop(engine)
        recording = nil
        if rec.jammer {
            midiRecorder?.stop(writingTo: rec.folder.appendingPathComponent("Jammer MIDI.mid"),
                               sampleRate: rec.sampleRate)
        }
        // The engine names them in1.wav and so on; give them the channel names.
        for (i, (channel, name)) in rec.inputs.enumerated() {
            let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            // A long one is in parts, to be joined end to end.
            var part = 1
            while true {
                let from = rec.folder.appendingPathComponent(
                    part == 1 ? "in\(channel + 1).wav" : "in\(channel + 1).part\(part).wav")
                guard FileManager.default.fileExists(atPath: from.path) else { break }
                let suffix = part == 1 ? "" : " (part \(part))"
                let to = rec.folder.appendingPathComponent(String(format: "%02d %@%@.wav", i + 1, safe, suffix))
                try? FileManager.default.moveItem(at: from, to: to)
                part += 1
            }
        }
        lastRecording = rec.folder
    }

    // MARK: - scenes

    /// Built in: everything down, flat, unmuted, default names.  For
    /// resetting between bands; can't be overwritten or deleted.
    static let blankScene = "Blank board"
    /// Saved automatically before every load so a load can be undone.
    static let previousScene = "Previous"

    var scenes: [String] = []   // saved on disk, including Previous

    var userScenes: [String] { scenes.filter { !isReserved($0) } }

    func isReserved(_ name: String) -> Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return [Self.blankScene, Self.previousScene].contains { $0.caseInsensitiveCompare(n) == .orderedSame }
    }

    private static var scenesFolder: URL {
        stateURL.deletingLastPathComponent().appendingPathComponent("Scenes", isDirectory: true)
    }

    private static func sceneURL(_ name: String) -> URL {
        let safe = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        return scenesFolder.appendingPathComponent(safe).appendingPathExtension("json")
    }

    func refreshScenes() {
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.scenesFolder, includingPropertiesForKeys: nil)) ?? []
        scenes = files.filter { $0.pathExtension == "json" }
            .map { $0.deletingPathExtension().lastPathComponent }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func sceneExists(_ name: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.sceneURL(name).path)
    }

    func saveScene(named name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !isReserved(name) else { return }
        writeCurrent(as: name)
        refreshScenes()
    }

    private func writeCurrent(as name: String) {
        try? FileManager.default.createDirectory(at: Self.scenesFolder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(MixerScene(channels: session.channels, mixes: session.mixes,
                                                                  linkedPairs: session.linkedPairs,
                                                                  rigMode: session.mode?.rawValue ?? 0,
                                                                  sparesOn: session.sparesOn,
                                                                  jammerLink: session.jammerLink == true,
                                                                  keysOff: session.keysOff == true)) {
            try? data.write(to: Self.sceneURL(name), options: .atomic)
        }
    }

    func loadScene(named name: String) {
        let incoming: MixerScene
        if name == Self.blankScene {
            incoming = MixerScene(channels: Session.initial.channels, mixes: Session.initial.mixes,
                                  linkedPairs: Session.initial.linkedPairs)
        } else {
            guard let data = try? Data(contentsOf: Self.sceneURL(name)),
                  var scene = try? JSONDecoder().decode(MixerScene.self, from: data) else { return }
            Mix.migrateNames(&scene.mixes, from: scene.auxNames)
            Session.addKeyboard(channels: &scene.channels, mixes: &scene.mixes)
            Session.addVirtuals(channels: &scene.channels, mixes: &scene.mixes,
                                linked: Session.hadJammer(scene.channels))
            guard scene.channels.count == channelCount, scene.mixes.count == mixCount else { return }
            FaderScale.migrate(&scene.mixes, from: scene.faderTaper)
            incoming = scene
        }
        // Read first, then save: loading Previous swaps it with the current board.
        writeCurrent(as: Self.previousScene)
        var s = session
        s.channels = incoming.channels
        s.mixes = incoming.mixes
        // The scene's mixes were saved with its linking, so it's restored
        // as is, not converted the way Setup's toggles do.
        if let l = incoming.linkedPairs, l.count == pairCount { s.linkedPairs = l }
        if let mode = incoming.rigMode.flatMap(RigMode.init(rawValue:)) {
            s.rigMode = mode.rawValue
            s.sparesOn = incoming.sparesOn
            s.deviceUID = mode.deviceUID
            s.jammerLink = true
        } else if incoming.rigMode != nil {
            s.rigMode = nil
            if [MX_UID_M4, MX_UID_HEADPHONES].contains(s.deviceUID) { s.deviceUID = "" }
            s.jammerLink = incoming.jammerLink
            s.keysOff = incoming.keysOff
        }
        s.fixLockedNames()
        replaceBoard(with: s)
    }

    /// Sets the board up for a mode, keeping the old one as Previous.
    func loadMode(_ mode: RigMode) {
        writeCurrent(as: Self.previousScene)
        var s = session
        s.load(mode)
        replaceBoard(with: s)
        engineLog.info("loaded mode \(mode.label, privacy: .public)")
    }

    private func replaceBoard(with s: Session) {
        // A recording's files are the inputs it started with.
        if s.rigMode != session.rigMode || s.jammerLink != session.jammerLink { stopRecording() }
        leaveHiddenMixes(in: s)
        session = s
        refreshScenes()
    }

    /// Steps off any output that `s` doesn't show: the odd out of a linked
    /// pair, onto the stereo mix that replaces it, or one the interface
    /// doesn't have, onto the first.  And out of any hidden strip's editor.
    func leaveHiddenMixes(in s: Session) {
        if !s.shownMixes.contains(selectedMix) {
            selectedMix = s.shownMixes.contains(selectedMix - 1) ? selectedMix - 1 : 0
        }
        switch route {
        case .eq(.input(let c)), .comp(.input(let c)):
            if !s.shownInputs(keyboard: status.keyboard).contains(c) { route = .mixer }
        case .eq(.output(let m)), .comp(.output(let m)):
            if !s.shownMixes.contains(m) { route = .mixer }
        case .parts(let c, _):
            if !s.shownInputs(keyboard: status.keyboard).contains(c) { route = .mixer }
        default:
            break
        }
    }

    func deleteScene(named name: String) {
        try? FileManager.default.removeItem(at: Self.sceneURL(name))
        refreshScenes()
    }

    // MARK: - persistence

    private static var stateURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VSL Mixer", isDirectory: true)
            .appendingPathComponent("session.json")
    }

    private static func loadSession() -> Session? {
        guard let data = try? Data(contentsOf: stateURL),
              var s = try? JSONDecoder().decode(Session.self, from: data) else { return nil }
        if s.channels.count < channelCount {
            // About to be converted, and then saved over: keep the original.
            let kept = stateURL.deletingLastPathComponent()
                .appendingPathComponent("session with \(s.channels.count) channels.json")
            try? data.write(to: kept, options: .withoutOverwriting)
        }
        Mix.migrateNames(&s.mixes, from: s.auxNames)
        s.auxNames = Mix.currentAuxNames
        s.migrateLinks()
        Session.addKeyboard(channels: &s.channels, mixes: &s.mixes)
        Session.addVirtuals(channels: &s.channels, mixes: &s.mixes, linked: s.jammerLink == true)
        guard s.channels.count == channelCount, s.mixes.count == mixCount,
              s.mixes.allSatisfy({ $0.sends.count == channelCount }) else { return nil }
        FaderScale.migrate(&s.mixes, from: s.faderTaper)
        s.faderTaper = FaderScale.currentTaper
        s.fixLockedNames()
        return s
    }

    /// Saves within 0.2 s of any change, and keeps saving at that rate while
    /// a fader is moving, so a crash loses at most the last fraction of a
    /// second.  (A debounce would wait for the movement to stop.)
    private func scheduleSave() {
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            self?.saveTask = nil
            self?.saveNow()
        }
    }

    private func saveNow() {
        let url = Self.stateURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(session) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
