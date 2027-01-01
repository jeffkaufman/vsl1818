import Foundation

/// The setups the rig plays gigs in: which interface, what's plugged into
/// which jack, and where everything goes.  Jammer's Rig menu picks one
/// (Engine/jammer_link.h), and loading it replaces the board.  Jammer's half
/// of the same table, which jacks it listens to and what it starts with, is
/// in its rigmode.h: change both together.
enum RigMode: Int, CaseIterable {
    case a = 1   // 1818: we run mains and monitors
    case b       // 1818: we run our monitors, the venue runs mains
    case c       // 1818: the venue runs everything, and we're there to record
    case d       // M4: we run everything, for when something's died
    case e       // M4: the venue runs everything, the piano is Jammer's
    case f       // M4: the venue runs everything, the piano is the keyboard's own
    case g       // just the Mac: the venue runs everything, off the headphone jack

    /// What it runs on, as `Session.deviceUID` has it.
    var deviceUID: String {
        switch self {
        case .a, .b, .c: ""
        case .d, .e, .f: MX_UID_M4
        case .g: MX_UID_HEADPHONES
        }
    }

    /// The interface's inputs.
    private var jacks: Range<Int> { 0..<Session.jacks(of: deviceUID).ins }

    var label: String {
        switch self {
        case .a: "A: 1818, we run everything"
        case .b: "B: 1818, our monitors, venue mains"
        case .c: "C: 1818, venue runs everything (for recording)"
        case .d: "D: M4, we run everything"
        case .e: "E: M4, venue runs everything, piano from Jammer"
        case .f: "F: M4, venue runs everything, piano from the keyboard"
        case .g: "G: just the Mac, venue runs everything"
        }
    }

    /// The jacks that are only there for Jammer: its mic and the mandolin.
    /// What they turn into has a strip, so they don't.  The drums aren't on
    /// one: Jammer plays them all, from the pedals' MIDI.
    var jammerJacks: [Int] {
        switch self {
        case .a, .b, .c, .e, .f: [0, 1]
        case .d: [0, 2]
        case .g: []
        }
    }

    /// Where the venue runs mains the fiddle still comes here, for our
    /// monitors in B and to be recorded in C, E and F, so it's split on its
    /// way: a Y after its pedals, one side to the venue.  In G there's nothing
    /// for it to come into.
    private var fiddle: Int? {
        switch self {
        case .a, .b, .c: 2
        case .d, .e, .f: 3
        case .g: nil
        }
    }

    private var caller: Int? {
        switch self {
        case .a: 7
        case .d: 1
        default: nil
        }
    }

    /// Jammer's channels in this mode.  In F the keyboard plays its own
    /// sound, out of its own jacks, and in G the mandolin has no way in.
    var virtuals: [Int] {
        let without: Virtual? = switch self {
        case .f: .keyboard
        case .g: .mandolin
        default: nil
        }
        return Virtual.allCases.filter { $0 != without }.map(\.channel)
    }

    /// Jacks with nothing meant for them.  Off, and without strips, until
    /// they're turned on in Setup (`Session.sparesOn`).
    var spares: [Int] {
        jacks.filter { !jammerJacks.contains($0) && $0 != fiddle && $0 != caller }
    }

    /// Every input that can have a strip, in the order they're shown: the fiddle, then
    /// what Jammer plays, then the other jacks.
    var inputs: [Int] {
        let others = jacks.filter { !jammerJacks.contains($0) && $0 != fiddle }
        return [fiddle].compactMap { $0 } + virtuals + others
    }

    /// The board it starts as.  Outs that feed the venue have one thing on
    /// each at 0 dB.  What we listen to directly starts as a rough mix at
    /// −10 dB, with its master all the way down.  Spare jacks start off
    /// everywhere: there may be nothing on them but an open preamp.
    var board: (channels: [ChannelSettings], mixes: [Mix], linkedPairs: [Bool]) {
        let ourMains = self == .a || self == .d
        let links = [ourMains, false, false, false]
        var channels = Session.initial.channels
        if let fiddle { channels[fiddle].name = "Fiddle" }
        if let caller { channels[caller].name = "Caller" }
        if self == .d {
            // The mandolin's pickup is on a line input, which loads it down
            // and dulls it: by up to 14 dB, around 3 to 5 kHz.  This undoes it
            // to about 1 dB rms from 150 Hz to 14 kHz, going by muted
            // scratches, which have something at every frequency, into the
            // M4's inputs 2 (instrument) and 3 (line) on 2026-12-30, two
            // takes of each.  Strums agree.  The AudioBox's line inputs want
            // about 6 dB more than this above 10 kHz.
            let m = Virtual.mandolin.channel
            channels[m].lowDb = -4.1; channels[m].lowHz = 260
            channels[m].midDb = 14.3; channels[m].midHz = 3700; channels[m].midQ = 0.35
            channels[m].highDb = -4.9; channels[m].highHz = 8200
        }
        var mixes = (0..<mixCount).map { m in
            Mix(name: Session.defaultName(ofMix: m, linked: m % 2 == 0 && links[m / 2]),
                sends: Array(repeating: 0, count: channelCount), master: 0)
        }
        // The usual lower limit is to protect in-ears, and no mode has any.
        for m in mixes.indices { mixes[m].limitDb = 0 }

        func feed(_ out: Int, _ name: String, _ sources: Virtual...) {
            mixes[out - 1].name = name
            mixes[out - 1].master = FaderScale.unity
            for v in sources { mixes[out - 1].sends[v.channel] = FaderScale.position(forDb: 0) }
        }
        func rough(_ out: Int, _ name: String?, without: [Int] = []) {
            if let name { mixes[out - 1].name = name }
            let used = virtuals + [fiddle, caller].compactMap { $0 }
            for c in used where !without.contains(c) {
                mixes[out - 1].sends[c] = FaderScale.position(forDb: -10)
            }
        }
        func monitors(jeff: Int, cecilia: Int) {
            let caller = [self.caller].compactMap { $0 }
            rough(jeff, "Jeff", without: caller)
            rough(cecilia, "Cecilia", without: caller + [Virtual.bass.channel, Virtual.synths.channel])
        }

        switch self {
        case .a:
            rough(1, nil)
            monitors(jeff: 7, cecilia: 8)
        case .b:
            feed(2, "Keyboard", .keyboard)
            feed(3, "Percussion", .percussion)
            feed(4, "Mandolin", .mandolin)
            feed(5, "Bass", .bass)
            feed(6, "Synths", .synths)
            monitors(jeff: 7, cecilia: 8)
        case .c:
            // B without our monitors: the venue has those too.  The fiddle
            // goes nowhere from here; it's here to be recorded.
            feed(2, "Keyboard", .keyboard)
            feed(3, "Percussion", .percussion)
            feed(4, "Mandolin", .mandolin)
            feed(5, "Bass", .bass)
            feed(6, "Synths", .synths)
        case .d:
            rough(1, nil)
            monitors(jeff: 3, cecilia: 4)
        case .e:
            // As in C, the fiddle's only here to be recorded; F's too.
            feed(1, "Keyboard", .keyboard)
            feed(2, "Percussion", .percussion)
            feed(3, "Mandolin", .mandolin)
            feed(4, "Bass + Synths", .bass, .synths)
        case .f:
            feed(1, "Percussion", .percussion)
            feed(2, "Mandolin", .mandolin)
            feed(3, "Bass", .bass)
            feed(4, "Synths", .synths)
        case .g:
            // What only Jeff's monitor wants, and what Cecilia's wants too.
            // Nothing's on both, so the venue can add them up for the mains.
            feed(1, "Bass + Synths", .bass, .synths)
            feed(2, "Keys + Percussion", .keyboard, .percussion)
            // With the Mac's volume all the way up, a loud note on one side of
            // its headphone jack is heard on the other, in plain headphones
            // too.  Under about -13 dBFS it isn't (by ear, 2026-12-31).
            for m in 0..<2 { mixes[m].master = FaderScale.position(forDb: -13) }
        }
        return (channels, mixes, links)
    }
}

/// Jammer's channels: not jacks, but what it plays (Engine/jammer_link.h).
enum Virtual: Int, CaseIterable {
    case keyboard, percussion, mandolin, bass, synths

    var channel: Int { firstVirtual + rawValue }

    var name: String {
        switch self {
        case .keyboard: "Keyboard"
        case .percussion: "Percussion"
        case .mandolin: "Mandolin"
        case .bass: "Bass"
        case .synths: "Synths"
        }
    }

    init?(channel: Int) { self.init(rawValue: channel - firstVirtual) }
}
