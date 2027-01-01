import SwiftUI

/// Two mixers would both play to the box, and both save over the session.
/// macOS only stops a second copy of the same .app, not another build of it
/// or `open -n`.  So whichever is running holds a lock on a file, which the
/// system lets go of however it exits, a crash included.
@main
enum Launch {
    @MainActor static func main() {
        // Before AppState, which starts the engine and loads the session.
        guard isOnlyMixer() else {
            refuse()
            exit(1)
        }
        VSLMixerApp.main()
    }

    /// False if another mixer is running.  If the lock itself can't be had for
    /// some other reason, true: better two mixers than none.
    private static func isOnlyMixer() -> Bool {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("VSL Mixer", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Never closed: that would let go of the lock.
        let fd = open(dir.appendingPathComponent("running.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard fd >= 0 else { return true }
        // Gives one that's on its way out 3s, so a restart isn't refused.
        for _ in 0..<30 {
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return true }
            if errno != EWOULDBLOCK && errno != EINTR { return true }
            usleep(100_000)
        }
        return false
    }

    @MainActor private static func refuse() {
        fputs("VSL Mixer is already running: quit that one first.\n", stderr)
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        app.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "VSL Mixer is already running"
        alert.informativeText = "Only one can run at a time.  Quit the other one first."
        alert.addButton(withTitle: "Quit")
        alert.runModal()
    }
}

struct VSLMixerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var app = AppState()

    var body: some Scene {
        Window("VSL Mixer", id: "mixer") {
            ContentView()
                .environment(app)
                .frame(minWidth: 1180, minHeight: 680)
                .onAppear { delegate.app = app }
        }
        .defaultSize(width: 1440, height: 900)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var app: AppState?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        // Finishes any recording so the WAV headers are complete.
        MainActor.assumeIsolated { app?.shutdown() }
    }
}

struct ContentView: View {
    @Environment(AppState.self) private var app

    var body: some View {
        @Bindable var app = app
        GeometryReader { geo in
            Group {
                switch app.route {
                case .mixer: MixerView()
                case .eq(let s): ChannelEditorView(strip: s, tab: .eq)
                case .comp(let s): ChannelEditorView(strip: s, tab: .comp)
                case .feedback: FeedbackView()
                case .parts(let c, let group): PartsView(channel: c, group: group)
                }
            }
            .environment(\.uiScale, min(1.8, max(1, min(geo.size.width / 1440, geo.size.height / 900))))
        }
        .foregroundStyle(Theme.text)
        .preferredColorScheme(.dark)
        .sheet(isPresented: $app.showSetup) { SetupView().environment(app) }
        .sheet(isPresented: $app.showPhones) { PhonesView().environment(app).preferredColorScheme(.dark) }
    }
}
