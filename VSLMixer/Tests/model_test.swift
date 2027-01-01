// The modes' boards, checked against what each is meant to be, and saves from
// before Jammer had channels of its own.  Run by run_tests.sh.
import Foundation

@main
struct ModelTest {
    static var failures = 0

    static func check(_ what: String, _ ok: Bool, _ got: Any = "") {
        print(ok ? "  ok  " : "FAIL  ", what, ok ? "" : "got \(got)")
        if !ok { failures += 1 }
    }

    /// What an out plays: each input's name and level, and its master.
    static func plays(_ s: Session, _ m: Int) -> String {
        let sends = s.shownInputs(keyboard: false).compactMap { c -> String? in
            let db = FaderScale.db(s.mixes[m].sends[c])
            return db.isInfinite ? nil : "\(s.channels[c].name) \(Int(db.rounded()))"
        }
        let master = FaderScale.db(s.mixes[m].master)
        return "\(s.outputs(ofMix: m)) \(s.mixes[m].name) [\(sends.joined(separator: ", "))] "
            + (master.isInfinite ? "down" : "\(Int(master.rounded()))")
    }

    static func mode(_ mode: RigMode, uid: String, inputs: [String], outs: [String]) {
        var s = Session.initial
        s.load(mode)
        let names = s.shownInputs(keyboard: false).map { "\(s.jacks(of: .input($0))) \(s.channels[$0].name)" }
        check("\(mode): interface", s.deviceUID == uid, s.deviceUID)
        check("\(mode): inputs", names == inputs, names)
        let got = s.shownMixes.map { plays(s, $0) }
        check("\(mode): outs", got == outs, got)
        let hidden = (0..<channelCount).filter { !s.shownInputs(keyboard: false).contains($0) }
        check("\(mode): nothing hidden is heard",
              s.mixes.allSatisfy { m in hidden.allSatisfy { m.sends[$0] == 0 } })
        check("\(mode): untouched as loaded", !s.boardTouched)
        let again = try! JSONDecoder().decode(Session.self, from: JSONEncoder().encode(s))
        check("\(mode): untouched once saved and loaded", !again.boardTouched && again == s)
        s.mixes[0].master = 0.55   // not where any mode has it
        check("\(mode): touched by moving a fader", s.boardTouched)
    }

    static func main() {
        let j = ["Jammer Keyboard", "Jammer Percussion", "Jammer Mandolin", "Jammer Bass", "Jammer Synths"]
        let all = "Fiddle -10, Keyboard -10, Percussion -10, Mandolin -10, Bass -10, Synths -10"
        let few = "Fiddle -10, Keyboard -10, Percussion -10, Mandolin -10"
        mode(.a, uid: "", inputs: ["In 3 Fiddle"] + j + ["In 8 Caller"],
             outs: [
                "Out 1+2 Main [\(all), Caller -10] down",
                "Out 3 Aux 3 [] down", "Out 4 Aux 4 [] down", "Out 5 Aux 5 [] down", "Out 6 Aux 6 [] down",
                "Out 7 Jeff [\(all)] down",
                "Out 8 Cecilia [\(few)] down"])
        mode(.b, uid: "", inputs: ["In 3 Fiddle"] + j,
             outs: [
                "Out 1 Aux 1 [] down", "Out 2 Keyboard [Keyboard 0] 0", "Out 3 Percussion [Percussion 0] 0",
                "Out 4 Mandolin [Mandolin 0] 0", "Out 5 Bass [Bass 0] 0", "Out 6 Synths [Synths 0] 0",
                "Out 7 Jeff [\(all)] down",
                "Out 8 Cecilia [\(few)] down"])
        mode(.c, uid: "", inputs: ["In 3 Fiddle"] + j,
             outs: [
                "Out 1 Aux 1 [] down", "Out 2 Keyboard [Keyboard 0] 0", "Out 3 Percussion [Percussion 0] 0",
                "Out 4 Mandolin [Mandolin 0] 0", "Out 5 Bass [Bass 0] 0", "Out 6 Synths [Synths 0] 0",
                "Out 7 Aux 7 [] down", "Out 8 Aux 8 [] down"])
        mode(.d, uid: "@M4", inputs: ["In 4 Fiddle"] + j + ["In 2 Caller"], outs: [
            "Out 1+2 Main [\(all), Caller -10] down",
            "Out 3 Jeff [\(all)] down", "Out 4 Cecilia [\(few)] down"])
        mode(.e, uid: "@M4", inputs: ["In 4 Fiddle"] + j, outs: [
            "Out 1 Keyboard [Keyboard 0] 0", "Out 2 Percussion [Percussion 0] 0",
            "Out 3 Mandolin [Mandolin 0] 0", "Out 4 Bass + Synths [Bass 0, Synths 0] 0"])
        mode(.f, uid: "@M4", inputs: ["In 4 Fiddle"] + Array(j.dropFirst()), outs: [
            "Out 1 Percussion [Percussion 0] 0", "Out 2 Mandolin [Mandolin 0] 0",
            "Out 3 Bass [Bass 0] 0", "Out 4 Synths [Synths 0] 0"])
        mode(.g, uid: "@headphones", inputs: j.filter { $0 != "Jammer Mandolin" }, outs: [
            "Out 1 Bass + Synths [Bass 0, Synths 0] -13",
            "Out 2 Keys + Percussion [Keyboard 0, Percussion 0] -13"])
        check("every mode's outs are limited at 0", RigMode.allCases.allSatisfy { m in
            m.board.mixes.allSatisfy { $0.limitDb == 0 }
        })

        var s = Session.initial
        s.load(.b)
        check("B's spares are off", s.sparesOff == [3, 4, 5, 6, 7], s.sparesOff)
        s.sparesOn = [5]
        check("one turned on has a strip", s.shownInputs(keyboard: false) == [2, 9, 10, 11, 12, 13, 5]
              && s.sparesOff == [3, 4, 6, 7], s.shownInputs(keyboard: false))
        s.load(.b)
        check("loading a mode turns it off again", s.sparesOff.count == 5)
        s.load(.g)
        check("G has no jacks in, for Jammer or spare", s.jammerJacks.isEmpty && s.mode!.spares.isEmpty)
        check("no spares are hidden before there's a mode", Session.initial.sparesOff.isEmpty)

        check("a blank board is untouched", !Session.initial.boardTouched)

        // A save with Jammer on inputs 1 to 5.
        var channels = (["Bass", "Synths", "Mandolin", "Drums", "Piano", "Input 6", "Input 7", "Caller", "Keys"])
            .map { ChannelSettings(name: $0) }
        channels[3].midDb = 4
        var mix = Mix(name: "Main", sends: (0..<9).map { 0.1 * Double($0) + 0.1 }, master: 0.75)
        mix.pans = (0..<9).map { 0.1 * Double($0) }
        var mixes = [mix]
        check("knows an old save with Jammer", Session.hadJammer(channels))
        Session.addVirtuals(channels: &channels, mixes: &mixes, linked: true)
        check("old names", channels.map(\.name) == ["Input 1", "Input 2", "Input 3", "Input 4", "Input 5", "Input 6",
            "Input 7", "Caller", "Keys", "Keyboard", "Percussion", "Mandolin", "Bass", "Synths"], channels.map(\.name))
        check("the drums' EQ moves to Percussion", channels[10].midDb == 4 && channels[3].midDb == 0)
        let sends = mixes[0].sends.map { Int(($0 * 10).rounded()) }
        check("sends move with them", sends == [0, 0, 0, 0, 0, 6, 7, 8, 9, 5, 4, 3, 1, 2], sends)
        let pans = mixes[0].pans.map { Int(($0 * 10).rounded()) }
        check("and pans", pans == [0, 0, 0, 0, 0, 5, 6, 7, 8, 4, 3, 2, 0, 1], pans)

        print(failures == 0 ? "\nall passed" : "\n\(failures) FAILED")
        exit(failures == 0 ? 0 : 1)
    }
}
