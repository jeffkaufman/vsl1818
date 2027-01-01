# VSL Mixer

A low-latency Mac mixer for the PreSonus AudioBox 1818VSL, replacing the
discontinued PreSonus VSL software.  Eight inputs, plus a ninth (Keys) while a
USB keyboard's audio is plugged in, each with high-pass, 3-band EQ and a
compressor, mixed to Main (outs 1+2) and six mono auxes (outs 3–8), plus raw
multitrack recording.  Any pair of outs (1+2, 3+4, 5+6, 7+8) can be one stereo
mix with a pan per input, for in-ear monitors, or two mono ones.  Every output
ends in a limiter.  It also runs on a MOTU M4, as a backup, with four ins and
outs, and on the Mac's own headphone jack, as a last resort, with no ins and
two.

This is the 2026 iteration of this repository.  The 2012 web remote for
PreSonus's VSL app (`vsl1818.py`, at the top level) was its obsolete starting
point; see the top-level README.

## Background: there is no DSP in the box

The 1818VSL has no onboard mixer.  PreSonus's Windows installer
(`PreSonus_AudioBox_Installer_v1_3_5653.exe`, v1.3) shows how VSL worked: it
is a Thesycon USB audio driver (`paeusbaudio.sys`) plus a DSP plugin running
*inside the driver* (`paeusbaudiodsp.sys`, "tusbaudiodsp_framework").  The
VSL app sent parameters to that plugin through `TUSBAUDIO_SetDspProperty`.
PreSonus's own marketing calls it a "computer-based ... ultra-low latency
mixer".  So all mixing happened on the computer, in the kernel, to keep
latency down.

The hardware is a USB Audio Class 2 device (VID 0x194F, PID 0x0103) with 18
inputs and 18 outputs (8 analog, 8 ADAT, 2 S/PDIF).  Its descriptors have only
clock sources, terminals and feature units (volume/mute): no mixer or
extension units and no vendor interface.  macOS's class driver handles it
fine, and a user-space CoreAudio IOProc gets close to what the kernel approach
did.

Firmware: the unit reports `bcdDevice` 0x0131.  Universal Control offers
v1.49; the VSL 1.3 software wanted v1.18.  Firmware updates have bricked units
for some owners, and nothing suggests newer firmware helps class-compliant
use, so this unit hasn't been updated.

## Measured on this Mac (Apple Silicon, macOS 26)

Round-trip latency, analog out → analog in through one loopback cable:

| Rate | Buffer | Round trip |
|---|---|---|
| 48 kHz | 16 | 4.0–4.4 ms |
| 48 kHz | 32 | 4.7–5.0 ms |
| 48 kHz | 64 | 6.0 ms |
| 96 kHz | 32 | 3.3 ms |

That's about 155 frames of fixed device/driver delay plus two buffers,
matching the latency and safety-offset properties CoreAudio reports, which is
what the app's latency estimate uses.  Going through PortAudio
(`sounddevice`) instead adds 14+ ms; talk to CoreAudio directly.

Reliability, 8 channels in and out with a mixer-like DSP load: 48 kHz with 16
or 32 frames ran 5–10 minute soaks with zero dropouts, **once the box was
plugged directly into the Mac**.  Lessons:

- **Don't use a USB hub.** Through a cheap USB 2.0 hub (Terminus chip,
  VID 0x1A40) the kernel logged hundreds of isochronous `transaction error`s a
  minute, and each one made CoreAudio restart the device (~235 ms of
  silence).  Direct connection: ~2 errors per run, at start/stop.  The device
  is USB 2.0 only; it negotiates 480 Mbps even on a USB-C port.
- **The box can lock up.** Once, between runs, it stopped delivering audio at
  every rate and buffer size until power-cycled, with nothing in the system
  log.  The app's watchdog restarts audio on stalls and tells the user to
  power-cycle if restarts don't help.
- **Avoid page faults on the IO thread.** An early soak test wrote into
  freshly allocated memory from the callback and saw 1–2 ms stalls; with the
  buffer pre-touched and locked, worst-case callback time was 10–30 µs
  against a 333 µs budget.
- The CPU cost is trivial: about 2–10 µs per callback.

An overnight soak at 48 kHz / 16 frames hasn't been run yet.

## Layout

```
Engine/engine.{h,c}   real-time mixer, device IO, recorder (C)
App/                  SwiftUI app
Remote/               phone control page (HTML/CSS/JS, served by the app)
Tests/                offline DSP tests, a hardware loopback test, phone-control tests
Tools/                latency and dropout measurement tools
project.yml           XcodeGen spec; VSLMixer.xcodeproj is generated from it
```

### Engine (C)

Everything on the CoreAudio IO thread is C, so it never allocates, locks or
touches the Swift runtime.

- Signal chain per input: input meter (pre-everything) → high-pass (12 dB/oct
  Butterworth) → low shelf → peaking mid → high shelf (RBJ biquads, double
  precision) → feed-forward peak compressor with hard knee → mute → a send to
  each of 8 mixes.  Each mix's sum then gets the same chain (high-pass, EQ,
  compressor, mute) before its master.  Inputs and mixes share the code as
  "strips".  After its master, each mix can be delayed up to 250 ms (to
  line up with distant speakers; the UI shows ms and feet at 1.125 ft/ms);
  changes crossfade over 256 samples so they don't click.  Last comes a
  limiter (below).  Outputs 9–18 are silent.
- Mix m drives out m+1, except in a **linked pair** (Setup › Outputs,
  `Session.linkedPairs`, `mx_engine_set_linked`): then mix 2p is stereo, left
  on out 2p+1 and right on 2p+2, and mix 2p+1 is unused.  Outs 1+2 start
  linked, as Main; the others start as mono auxes.  A stereo mix runs its
  EQ on both sides and compresses and limits them together, from the louder
  side, so the image doesn't move.  Changing a pair's link fades it out and
  back in (~40 ms) so it can't pop in anyone's ears.
- Linking and unlinking are neutral (`Session.link`): linking turns each
  input's two mono sends (a, b, after the masters) into one send
  √((a²+b²)/2) and the pan at angle atan2(b, a), which plays exactly a and
  b; unlinking splits them back, and the even out's mix takes the stereo
  mix's master, processing, delay and limit.  What can't carry over: the
  even out's own EQ, compressor, delay and limit when linking, and levels
  past the faders' ends (under −20 dB is off, over +10 dB clamps).
- Pan is per mix and per input (`Mix.pans`, `mx_engine_set_pan`), so each
  musician places things where they like.  Constant power, normalized so
  center is exactly unity on both sides (an unpanned stereo mix is
  bit-identical to the old mono Main) and hard left or right is +3 dB.
  Within 3% of center it snaps there.
- The limiter (`Mix.limitDb`, `mx_engine_set_mix_limit`) has instant attack,
  no lookahead and a 100 ms release, so it adds no latency and nothing gets
  past the ceiling, at the cost of some distortion when it's hit hard.  It
  defaults to −6 dBFS on every output, sessions from before it included,
  so a feedback squeal or dropped mic can't reach full volume in someone's
  ears; set each in-ear pack's volume with it in place.  0 dBFS is
  effectively off, and where the modes have it, since none has in-ears.  It's
  Mac-only: phones can't raise it.
- Sections that are flat (high-pass at 20 Hz, all EQ gains 0, ratio 1:1 with
  no makeup) are skipped, so they're bit-exact passthrough.
- The UI hands over channel settings through a per-channel seqlock; gains,
  mutes and masters are atomics, smoothed over ~5 ms on the IO thread.
- Recording copies raw inputs into a lock-free ring buffer (~5 s); a writer
  thread drains it to a mono 32-bit float WAV for each strip via ExtAudioFile,
  plus one for each jack only Jammer listens to (see below).  Float, since what
  Jammer plays can go over 0 dBFS, and is kept whole.  A WAV can't pass
  4 GB, so at 4e9 bytes (5.8 h at 48 kHz) the writer goes on to new files,
  "01 Fiddle (part 2).wav" and so on: every track at the same frame, with none
  lost or repeated, so they join end to end.  If the new files can't be made
  it keeps trying for the 25 minutes the old ones have left, then stops.
- The IO thread keeps the last 4096 samples of every input and every mix
  sum (before processing) for the EQ editor's spectrum; `Spectrum.swift`
  FFTs it with Accelerate at 30 Hz, only while an EQ editor is open.  The
  after-EQ spectrum is the before spectrum plus the EQ curve.
- The Feedback screen (`FeedbackView.swift`) shows every input's
  spectra at once, before EQ, from the same capture, while it's open.
  Hovering one puts a cursor at that frequency on all of them and outlines
  the loudest input there; clicking opens its EQ.  `Spectrum.steadyHz`
  marks a peak 15 dB above the third of an octave around it, above
  −60 dBFS and 100 Hz–12 kHz, that holds its bin for a second.  That's
  feedback, but a held note also counts, so the UI says "steady", not
  "feedback".
- `mx_eq_response_db` uses the same filter design, so the curves drawn in the
  UI are exactly what's running.

### App (SwiftUI)

- `AppState.swift`: owns the engine, pushes the `Session` to it on every
  change, and every 0.5 s runs a watchdog that restarts audio after a stall,
  an unplug or an outside sample-rate change.  It also handles recording
  (`~/Music/VSL Mixer/<date>/NN Name.wav`), scenes and persistence.
- The session is written within 0.2 s of every change (throttled, not
  debounced, so it keeps saving during a fader move); a crash loses at most
  that much.
- `Model.swift`: `Strip` (an input or an output, for the EQ/comp editors),
  `Session` (saved to the sandbox container's
  `Application Support/VSL Mixer/session.json` and restored at launch),
  `ChannelSettings`, `FaderScale`, `MixerScene`.
- Fader taper: only the very bottom (0.1%) is −∞, so any movement leaves
  it; then −20 dB → +10 dB, with unity at
  0.75.  Saved files record a `faderTaper` version; `FaderScale.migrate`
  converts older positions so levels don't change.  Bump `currentTaper` if
  you change the mapping.
- `ChannelSettings` decodes leniently and migrates fields from earlier
  versions (which had on/off switches), so old sessions and scenes keep
  loading.  Keep that up when adding fields.
- Scenes live in `Application Support/VSL Mixer/Scenes/*.json`.  "Blank
  board" is built in (defaults, including names): outs 1+2 linked as
  Main, 3–6 mono, 7+8 linked as Aux 7+8.  Every load first saves the
  current board as "Previous", so a load can be undone.
- Auxes are named for the jack they drive, Aux N on out N, or Aux 3+4 for
  a linked pair, and the "Out N" label is hidden while the name says it.
  Phone links match: `#aux/3` is Aux 3 (or 3+4; `#aux/4` leads there too).
  Mix indices (engine, protocol, `#board/mix/N`) are one less than the jack.
  The odd mix of a linked pair (Aux 2 while Main is linked) is hidden
  everywhere: `Session.shownMixes` lists what's in use, `isStereo` which are
  stereo, and `isAux` what a phone may take (anything but Main).  Linking
  renames a default name ("Aux 1" ↔ "Main", "Aux 3" ↔ "Aux 3+4"); unlinking
  rebuilds the hidden mix from the stereo one (above).  `Mix.migrateNames` renumbers names in
  older sessions and scenes and inserts Aux 2 into ones with seven mixes
  (the `auxNames` version); `Session.migrateLinks` turns the old
  `splitMain` into `linkedPairs`.  Scenes save the linking along with
  pans and limits, and restore it as saved (their mixes match it), not
  converted like Setup's toggles; scenes from before that leave it alone.
- The layout is designed at 1440×900 and scales up with the window to 1.8×
  (`uiScale` environment value, `uiFont`, and `* k` on fixed sizes).
- UI rules from the owner: each output has its own color at equal lightness
  (OKLCH L≈0.33, chroma 0.045; Main/Aux 1 is grey, Aux 2 gold at hue 100), applied only to the output-specific parts (output buttons,
  fader boxes, the output strip with its EQ, comp and mute, and the output's
  EQ/compressor editors).  Input names, EQ, comp, meters and mute are neutral
  because they apply to every output.  Pan belongs to the output, so it sits
  in the output-colored fader box, and only while that output is stereo.
  A stereo output's strip shows L and R meters.  EQ and compressor have no
  on/off; flat and 1:1 are the defaults.  Names are edited in place.

### Phone control

Musicians control their own aux from their phones, and the owner can run the
whole board, from any phone browser (Android or iPhone), with nothing to
install.

- Phone control is off until someone turns it on in the Phones sheet.  It
  advertises itself over Bonjour, which makes macOS ask for Local Network
  access at that point rather than at launch.
- The sandbox needs `network.client` as well as `network.server`: replying
  on a connection accepted from another device counts as outbound, and
  without it the sandbox silently drops every phone's connection
  ("deny network-outbound" in the system log).  Loads from the Mac itself
  go over loopback and still work, which hides the problem.
- Chrome on Android 17 can fail with ERR_TOO_MANY_RETRIES even with Nearby
  devices allowed; its net log shows ERR_LOCAL_NETWORK_PERMISSION_MISSING
  and nothing reaches the Mac.  Firefox on the same phone works.  What
  fixed it: force stop Chrome, set Nearby devices to Don't allow, back to
  Allow, force stop again.  Apparently a grant from before Android 17
  didn't cover local network access.
- `RemoteServer.swift` serves `Remote/` over plain HTTP on port 8080 (or the
  next free even port) and speaks JSON over a WebSocket on the port after it.
  The protocol is documented at the top of that file.  Everything runs on the
  main queue; state goes out at most every 40 ms and meters 15 times a
  second, and slow phones skip meter frames.
- Roles: `aux` clients can only move their own aux's sends, pans and master.
  `board` needs the passcode (`Session.remoteCode`, four digits, shown in the
  Phones sheet).  Changing the passcode drops phones that were using the old
  one.  Mute, EQ and compression are board-only because they affect every
  output.  Values from phones are clamped (`ChannelSettings.limits`).
- `PhonesView.swift` is the Phones sheet: a QR code to join the Wi-Fi (if
  you enter its name and password) and one for the page itself, which opens
  on a list of mixes and the whole board.  The `#aux/N` and `#board` links
  still work if typed or bookmarked.
- The page (`remote.js`) is portrait, with screens chosen by the URL hash: pick
  a mix, your aux, the whole board (output chips plus rows with Mute; a
  stereo output's rows have a pan slider, whose readout centers it), and a
  channel's EQ and compressor (touch-draggable points).  The EQ math is a port
  of the engine's filter design.  Faders drag relative to where they were, so
  a tap never jumps; the −/+ buttons step one whole dB and repeat when held.
  While a control is being moved, the mixer's echo of it is ignored for
  700 ms so the finger doesn't fight the network.
- Networking: phones must be on the same network as the Mac.  With no venue
  Wi-Fi, use a pocket travel router (most reliable), or Internet Sharing to
  Wi-Fi.  Neither has been tried at a gig yet.  Phones warn there's no
  internet but stay connected.  The page can't keep phone screens awake,
  because the Screen Wake Lock API needs HTTPS.
- Bluetooth was considered: Web Bluetooth would work on Android only, for
  roughly one phone at a time, so Wi-Fi it is.

### Keys on channel 9

While the Yamaha's "Digital Piano" USB audio is plugged in, the app opens it
as an input-only device (`mx_engine_poll_keyboard`) and shows a ninth strip,
always named Keys (`Session.keysName`), with the same EQ, compressor, sends
and pan as the rest.  Its first two channels are mixed to mono.

- It runs on its own clock, at 44.1 kHz, so its thread converts it to the
  mixer's rate, and the IO proc reads it slightly faster or slower to follow
  that clock (`kb_read`) instead of running dry every so often.
  `keyboard_ppm` and `keyboard_underruns` in the engine's status show how
  that's going.
- Unplugged, the strip goes away and its settings are kept.
- Setup's **Keyboard** toggle turns it off (`Session.keysOff`): with Jammer
  playing the piano's sound itself, a second piano strip is only
  confusing.
- Recordings get a Keys track, "09 Keys.wav", while it's there.
- Sessions and scenes from before it get a ninth channel, pulled down
  everywhere.

### Jammer's channels

Jammer (`~/code/jammer`) is the owner's live rig: a synth played from MIDI
pedals, a breath controller, a whistle microphone and a mandolin.  With
**Channels from Jammer** on in Setup, which loading a mode (below) does, it's
spliced in: Jammer reads the interface's real inputs itself (any number of
apps can read one device's inputs), and its five stems come into the mixer on
channels 10 to 14 (`Virtual`, `MX_VIRTUAL`): Keyboard, Percussion, Mandolin,
Bass and Synths, each mono.  They aren't jacks, and are labelled "Jammer"
rather than with a number, but are otherwise like any input: EQ, compressor,
sends, meters, spectra and recording.

The jacks that only feed Jammer -- its microphone and the mandolin -- have no
strips, since what they turn into does.  The drums aren't on a jack: Jammer
plays them all, from the pedals' MIDI, so Percussion is silent if it stops.
The other jacks are ordinary inputs.

Saves and scenes from when Jammer replaced inputs 1 to 5 load with what was
set on those moved to its channels (`Session.addVirtuals`).

Each of those channels is several things mixed together in Jammer: Synths is
a dozen voices and effects, Bass the foot basses, a piano's low notes and a
whistled bass.  Where there's more than one, the channel's name on the mixer
opens them (`PartsView.swift`): a fader for each, which is a trim that Jammer
applies before mixing, from off and -20 dB to +10 dB, starting at 0; a meter
of how loud that part is before its trim; and the voice it's on.  They're for
finding the balance inside a channel by ear.  The trims belong to Jammer,
which lists the parts, plays the trims and remembers them
(`mx_engine_jammer_*`, over the link below); nothing about them is in a
session or a scene, and the phone page doesn't have them.  A part can be a
group, as Synths' Drones are: it has a trim over everything in it, and its
name opens those the same way.

### Modes

`RigMode.swift` has the setups the rig plays gigs in: the interface, what
each jack is for, and a board to start from.

G, which has no interface, is below.

| | A | B | C | D | E | F |
|---|---|---|---|---|---|---|
| Interface | 1818 | 1818 | 1818 | M4 | M4 | M4 |
| In 1 | Jammer's mic | Jammer's mic | Jammer's mic | Jammer's mic | Jammer's mic | Jammer's mic |
| In 2 | mandolin | mandolin | mandolin | caller | mandolin | mandolin |
| In 3 | fiddle | fiddle (Y to venue) | fiddle (Y to venue) | mandolin | spare | spare |
| In 4 | spare | spare | spare | fiddle | fiddle (Y to venue) | fiddle (Y to venue) |
| In 5–7 | spare | spare | spare | | | |
| In 8 | caller | spare | spare | | | |
| Out 1 | Main L | spare | spare | Main L | keyboard | percussion |
| Out 2 | Main R | keyboard | keyboard | Main R | percussion | mandolin |
| Out 3 | spare | percussion | percussion | Jeff | mandolin | bass |
| Out 4 | spare | mandolin | mandolin | Cecilia | bass + synths | synths |
| Out 5 | spare | bass | bass | | | |
| Out 6 | spare | synths | synths | | | |
| Out 7 | Jeff | Jeff | spare | | | |
| Out 8 | Cecilia | Cecilia | spare | | | |

A is for running the whole show, and B for running our monitors while the venue
runs mains.  C is B without the monitors: the venue runs everything, and the
1818 is there so the set is recorded, fiddle and all.  In B, C, E and F the
fiddle is split before it gets here, a Y after its pedals with one side to the
venue.  D is A on the M4, for when something has died: its only two preamps go
to the microphones, so the mandolin is on a line input, with EQ to put back the
treble that costs (measured on the M4).  In E and F the venue runs everything,
and the fiddle is there to be recorded, as in C; in F the keyboard plays its
own sound, straight to the venue, and there's no Keyboard channel.

G is for when there's no interface that works: a stereo splitter in the Mac's
headphone jack, and two cables from it to the venue's board.  Out 1, the
splitter's left, is the bass and synths, which only Jeff's monitor wants; out
2, its right, is the keyboard and percussion, which Cecilia's wants too.
Nothing's on both, so the venue can add them for the mains.  There are no
inputs, so no fiddle, and Jammer has no microphone or mandolin: that channel
isn't shown.  How loud it comes out is also up to the Mac's own volume for the
headphone jack.  Both outs' masters are at −13 dB: with the Mac's volume all
the way up, a loud note on one side of the jack is heard on the other, even
with digital silence there, and in plain headphones too.

Outs to the venue have one thing each at 0 dB, but for G's masters.  Mains and
monitors start as a rough mix, everything at −10 dB, with their masters all the
way down.  The caller isn't in the monitors, nor the bass and synths in
Cecilia's.

Spare jacks have no strips and aren't heard, until they're turned on under
Spare inputs in Setup.  Loading a mode turns them off again.

They're picked in Jammer's Rig menu.  Jammer asks over the shared memory, and
the mixer loads the mode, replacing the board, and keeps the old one as
"Previous".  Jammer knows from `Session.boardTouched` whether the board is
anything more than blank or a mode as it loads, and asks first if it is.  The
mixer says twice a second which mode it's in, and Jammer follows, so scenes,
which remember their mode, bring Jammer along.  Jammer's half of the table,
which jacks it listens to, is in its `rigmode.h`.

The interface is stored as `@M4` rather than by its ID, and only ever matches
an M4: one mode's routing shouldn't come out of another's jacks.  Likewise the
headphone jack, `@headphones`, which is a device only while something's plugged
into it: until then the status says there's nothing in it, and audio starts
when there is.  It never falls back to the speakers.

### Recording Jammer, and the link

Recording with Jammer linked also keeps what Jammer was fed, so a take could
be run through Jammer again later:

- The jacks only it listens to, as "In 1 (jack).wav" and so on, numbered
  after the strips' tracks.
- "Jammer MIDI.mid", what was played on every MIDI device
  (`MidiRecorder.swift`): CoreMIDI lets any number of apps read a device, so
  this listens to Jammer's pedals, breath controller and piano directly
  rather than through Jammer.  A format 1 file, a track per device, channel
  messages only (no clock or SysEx), 960 ticks per quarter at 120 bpm.
  Jammer publishes what's done on the laptop or by voice (key strikes,
  the root note, spoken modes and chord numbers) as a virtual source,
  "Jammer Keys", so that's a track too; jammer's README has the encoding.
  So that a recording started partway through a set knows what came
  before, starting one sends CC 119 on channel 16 from VSL Mixer's own
  source, "VSL Mixer" (made as soon as Jammer is linked, so Jammer has
  found it by then, and not recorded), and Jammer answers with everything
  it has logged since launch, between markers.  With the jack tracks, that's
  everything `jammer-mac --render` needs to play the recording, MIDI edited
  or not, back through Jammer for new audio.  Events are written in time order, not arrival
  order, since Jammer stamps a key's note off ahead.
  Each event is timed by where the recording had got to when it arrived:
  `mx_engine_record_origin` is the host time of the recording's first frame,
  refreshed every IO cycle from the input timestamp, so timing follows the
  box's clock and doesn't drift over a set.  Notes Jammer makes itself
  (whistle, breath mic, keypad) aren't MIDI from a device and aren't in it;
  they're in its audio.
- Tested with the box and a virtual MIDI source: events land within a
  fraction of a millisecond of where the host clock puts them, and the jack
  tracks hold the jacks while the stems' hold Jammer.

- Jammer does this whenever its audio output is the AudioBox or the M4, or in
  mode G the headphone jack.  It opens the box for output, which keeps it on
  the box's clock, writes silence to the jacks, and writes its audio to a ring
  in shared memory
  (`Engine/jammer_link.h`, mirrored by jammer's `vsllink.h`).
- The IO proc reads the ring by Jammer's block size plus two of its own
  buffers behind the write position.  The two apps share a clock, so it
  doesn't drift; it resyncs (a click) only if the threads' timing drifts out
  of range -- including falling well behind, which is what happens when
  Jammer's block shrinks: on the laptop's own output while the box is
  unplugged it writes 512 frames at a time, and back on the box 64.  The
  mandolin goes through Jammer, so a lag left over from the big blocks is
  heard as the mandolin running late.  With no write for 100 ms, Jammer counts
  as gone: its channels go silent, but for the drum kit, and the status pill
  says "Waiting for Jammer".
- The sandbox only allows POSIX shared memory named under an application
  group, so `project.yml` has `C58DMTY76R.jefftk.audio` and the segment is
  `C58DMTY76R.jefftk.audio/link3` (shm names max out at 31 characters;
  the 3 is for the layout, since a segment is sized only once).
  Tested with the real box: a stand-in producer's −6 and −20 dBFS tones read
  exactly that on inputs 1 and 2, and Jammer writes 64-frame blocks at the
  box's 48 kHz.

## Building

```
brew install xcodegen
cd VSLMixer
xcodegen generate     # after editing project.yml or adding files
xcodebuild -project VSLMixer.xcodeproj -scheme VSLMixer -configuration Debug build
```

or open `VSLMixer.xcodeproj` in Xcode.  Edit `project.yml`, not the
generated project.  Entitlements are listed in `project.yml` too, because
XcodeGen overwrites `App/VSLMixer.entitlements` from it.

Only one mixer runs at a time, whichever build it is: a second one says so
and quits (`Launch` in `App/VSLMixerApp.swift`).

Debug builds are signed with an Apple Development certificate (team
C58DMTY76R).  Ad-hoc signing works, but macOS then asks for microphone
permission again after every rebuild.  The app is sandboxed with audio-input
and Music-folder access, ready for the Mac App Store.  Before submitting:

- Rename it.  "VSL" is PreSonus's product name.
- Add an app icon and a privacy policy.
- Archive with the Release config.

## Tests

```
Tests/run_tests.sh              # offline: the engine, and the modes' boards
Tests/run_tests.sh --output     # also, silently, on the Mac's speakers
Tests/run_tests.sh --hardware   # also through the real box
```

`Tests/remote_test.py` (needs the app running; `pip install websockets
playwright` into a venv) checks the phone protocol: roles, permissions,
clamping, broadcasting, meters, saving.  With `--ui` it also drives the page
in headless Chrome at Pixel, iPhone and small-iPhone sizes, with touch: drags
faders and EQ/compressor points and checks that the mixer heard them.  It
changes the live board, so it saves a snapshot, silences every master while
it runs, and restores everything afterwards.  If a run dies partway, the next
run restores the snapshot first.

The hardware test needs each output N cabled to input N.  It injects a tone on
out 1, has the mixer route in 1 only to Aux 3 (out 3), and uses the app's own
recorder to compare in 3 with in 1.  That checks gain, EQ, compression, send
level, mute, recording and dropouts end to end, with no feedback path.
Knobs were at 12 o'clock when it was written; it measures relative levels, so
the exact gain doesn't matter.

## Soak testing

With the same loopback cabling (`brew` numpy into a venv for the analysis):

```
clang -O2 Tools/soak.c -framework CoreAudio -framework CoreFoundation -o soak
./soak 1818 48000 16 3600 0.08 /tmp/soak.raw      # one hour, 8 channels
python3 Tools/analyze_soak.py /tmp/soak.raw 48000
log show --start '<start time>' --predicate \
  'eventMessage CONTAINS "AudioBox 1818 VSL" AND eventMessage CONTAINS "error"'
```

`soak` reports CoreAudio overloads, timeline discontinuities (with
timestamps) and callback timing.  `analyze_soak.py` fits each channel's sine
and flags any 64-sample window that deviates, so a dropout can't hide.  At
0.08 amplitude the inputs sit around −12 dBFS with knobs at noon.  A 1-hour
48 kHz recording is about 1.4 GB.  `roundtrip.c` measures latency and
`device_props.c` prints what CoreAudio reports for a device.

## Not done yet

- Overnight soak at 48 kHz / 16 frames.
- Phone control hasn't been tried on real phones or at a gig, only in headless
  Chrome.
- App Store submission (see above).
- The compressor editor's live dot uses the pre-EQ input level.
