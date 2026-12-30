import SwiftUI

/// What one of Jammer's channels is made of: Synths is a dozen voices and
/// effects, Bass three or four.  Each has a fader here, a trim that starts at
/// 0 dB, for getting the balance inside the channel right by ear.  The trims
/// are Jammer's: it plays them, and remembers them, whatever scene is loaded
/// here (Engine/jammer_link.h).  The channel's own strip is on the right.
///
/// A part can be a group -- the Drones are four -- with a trim over all of
/// them: its name opens them the same way, with the group's strip on the
/// right in place of the channel's.
struct PartsView: View {
    @Environment(\.uiScale) private var k
    @Environment(AppState.self) private var app
    let channel: Int
    var group: Int? = nil

    var body: some View {
        let channelName = app.session.channels[channel].name
        let parent = group.flatMap { g in app.jammerSources.first { $0.id == g } }
        let name = parent?.name ?? channelName
        let sources = app.jammerSources(of: channel, in: group)
        let moved = sources.filter { app.jammerTrims[$0.id] != 0 }
        VStack(alignment: .leading, spacing: 14 * k) {
            HStack(spacing: 16 * k) {
                Button { app.route = group == nil ? .mixer : .parts(channel) } label: {
                    Label(group == nil ? "Mixer" : channelName, systemImage: "chevron.left")
                        .uiFont(13).padding(.horizontal, 14 * k).frame(height: 34 * k)
                        .background(RoundedRectangle(cornerRadius: 8 * k).fill(Theme.panel))
                        .overlay(RoundedRectangle(cornerRadius: 8 * k).stroke(Theme.control))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.escape, modifiers: [])
                VStack(alignment: .leading, spacing: 1 * k) {
                    Text(group == nil ? "What Jammer plays into" : "In \(channelName), what's in")
                        .uiFont(12).foregroundStyle(Theme.secondary)
                    Text(name).uiFont(20, .semibold).lineLimit(1)
                }
                if !app.status.jammerAlive {
                    Text("Jammer isn't playing: nothing here does anything until it is.")
                        .uiFont(12).foregroundStyle(Theme.warn)
                }
                Spacer()
                Text("Jammer remembers these, not scenes.").uiFont(12).foregroundStyle(Theme.secondary)
                HeaderButton(title: "All to 0 dB") {
                    for s in moved { app.setJammerTrim(s.id, db: 0) }
                }
                .disabled(moved.isEmpty)
                .opacity(moved.isEmpty ? 0.4 : 1)
                .help("Put every part of \(name) back as it comes")
            }
            GeometryReader { geo in
                // However many parts there are, they fit: smaller if need be.
                let fit = min(1, geo.size.width / (CGFloat(sources.count + 1) * 118 * k + 24 * k))
                HStack(spacing: 8 * k * fit) {
                    ForEach(sources) { SourceStrip(source: $0) }
                    Rectangle().fill(Theme.border).frame(width: 1).padding(.horizontal, 4 * k * fit)
                    if let parent {
                        SourceStrip(source: parent, opens: false)
                    } else {
                        ChannelStrip(index: channel, showsParts: false)
                    }
                }
                .environment(\.uiScale, k * fit)
            }
        }
        .padding(.horizontal, 20 * k)
        .padding(.top, 10 * k)
        .padding(.bottom, 20 * k)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.background)
    }
}

/// One part of a channel: its trim and how loud it is before that.
struct SourceStrip: View {
    @Environment(\.uiScale) private var k
    @Environment(AppState.self) private var app
    let source: JammerSource
    /// Whether a group's name opens what's in it: not where that's on screen.
    var opens = true

    /// Close enough to 0 dB is 0 dB, so getting back there doesn't take aim.
    static let detentDb = 0.25

    var body: some View {
        let db = app.jammerTrims[source.id]
        let off = db <= Double(MX_JAMMER_TRIM_OFF_DB) + 20
        let position = Binding(
            get: { off ? 0 : FaderScale.position(forDb: db) },
            set: {
                let d = FaderScale.db($0)
                app.setJammerTrim(source.id, db: abs(d) < Self.detentDb ? 0 : (d * 10).rounded() / 10)
            })
        VStack(alignment: .leading, spacing: 10 * k) {
            if app.isJammerGroup(source.id) {
                let count = app.jammerSources(of: source.channel, in: source.id).count
                Button { app.route = .parts(source.channel, group: source.id) } label: {
                    HStack(alignment: .bottom, spacing: 4 * k) {
                        VStack(alignment: .leading, spacing: 1 * k) {
                            Text("\(count) together").uiFont(11).foregroundStyle(Theme.secondary).lineLimit(1)
                            Text(source.name).uiFont(14, .semibold).lineLimit(1).minimumScaleFactor(0.7)
                        }
                        Spacer(minLength: 0)
                        if opens {
                            Image(systemName: "chevron.right").uiFont(12, .semibold)
                                .foregroundStyle(Theme.secondary).padding(.bottom, 3 * k)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!opens)
                .help(opens ? "See what \(source.name) is made of, and trim each part"
                            : "This trim is over everything in \(source.name)")
            } else {
                VStack(alignment: .leading, spacing: 1 * k) {
                    Text(source.detail.isEmpty ? " " : source.detail)
                        .uiFont(11).foregroundStyle(Theme.secondary).lineLimit(1)
                        .help(source.detail.isEmpty ? "" : "What it's playing: \(source.detail)")
                    Text(source.name).uiFont(14, .semibold).lineLimit(1).minimumScaleFactor(0.7)
                }
            }
            HStack(spacing: 8 * k) {
                VStack(spacing: 8 * k) {
                    FaderView(value: position, tint: .white, accessibilityName: "\(source.name) trim")
                    Text(off ? "Off" : signedDb(db))
                        .uiFont(13, mono: true)
                        .frame(maxWidth: .infinity)
                }
                .padding(.vertical, 8 * k)
                .background(RoundedRectangle(cornerRadius: 10 * k).fill(Color.black.opacity(0.35)))
                .overlay(RoundedRectangle(cornerRadius: 10 * k)
                    .stroke(db == 0 ? Theme.control : Theme.warn.opacity(0.8), lineWidth: 1.5))
                MeterBar(db: app.meters.source[source.id]).padding(.vertical, 8 * k)
            }
            .frame(maxHeight: .infinity)
            Button { app.setJammerTrim(source.id, db: 0) } label: {
                Text("0 dB").uiFont(12, .semibold)
                    .frame(maxWidth: .infinity).frame(height: 30 * k)
                    .background(RoundedRectangle(cornerRadius: 8 * k).fill(Theme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 8 * k).stroke(Theme.control))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(db == 0)
            .opacity(db == 0 ? 0.4 : 1)
            .help("Put \(source.name) back as it comes")
        }
        .padding(10 * k)
        .frame(minWidth: 92 * k, maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12 * k).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12 * k).stroke(Theme.border))
    }
}
