// Real-time mixing engine for a class-compliant interface of up to 8 ins and
// 8 outs (an AudioBox 1818VSL, a MOTU M4 with its 4 and 4, or the Mac's own
// headphone jack with no ins and 2 outs), plus a ninth
// input, a keyboard's own USB audio mixed to mono, and five more that aren't
// jacks at all: what Jammer plays (jammer_link.h).
//
// Everything that runs on the CoreAudio IO thread lives in C so it never
// allocates, locks, or touches the Swift runtime.  The UI thread hands
// settings over with lock-free writes; the IO thread picks them up at the
// start of each buffer.

#pragma once
#include <stdbool.h>
#include <stdint.h>

#define MX_JACKS 8      // inputs from the interface itself
// Channel 9 is a USB keyboard's audio, from its own device on its own clock,
// mixed to mono (mx_engine_poll_keyboard).  Silent while it isn't there.
#define MX_KEYBOARD 8
// Channels 10 to 14 are Jammer's: the keyboard, percussion, mandolin, bass and
// synths, in that order.  Silent while it isn't linked.
#define MX_VIRTUAL 9
#define MX_VIRTUALS 5
#define MX_CHANNELS 14  // every input strip: the jacks, the keyboard, Jammer
// As a device's uid: the MOTU M4, whichever port it's in.
#define MX_UID_M4 "@M4"
// And the Mac's headphone jack, which is a device of its own, there only while
// something's plugged into it.  It has no inputs.
#define MX_UID_HEADPHONES "@headphones"
// What macOS calls it.  By that rather than by its name, "External
// Headphones", since other things are called headphones.  Tests/output_test.c
// is built with the speakers' instead.
#ifndef MX_HEADPHONES_DEVICE
#define MX_HEADPHONES_DEVICE "BuiltInHeadphoneOutputDevice"
#endif
#define MX_MIXES 8     // mix m drives out m+1, except in a linked pair (below)
#define MX_OUTPUTS 8
#define MX_PAIRS 4     // outs 2p+1 and 2p+2 can be linked into one stereo mix
#define MX_SCOPE_FRAMES 4096   // recent samples kept per source for spectra
#define MX_MAX_DELAY_MS 250    // per-output delay, for lining up with distant speakers

typedef struct {
    bool hpf_on;
    float hpf_hz;
    bool eq_on;
    float low_db, low_hz;
    float mid_db, mid_hz, mid_q;
    float high_db, high_hz;
    bool comp_on;
    float comp_threshold_db, comp_ratio, comp_makeup_db;
    float comp_attack_ms, comp_release_ms;
} mx_channel_settings;

typedef struct {
    char name[128];
    char uid[256];
    int inputs, outputs;
} mx_device_info;

typedef struct {
    bool running;            // IO proc installed and started
    bool alive;              // device still present
    double sample_rate;
    uint32_t buffer_frames;
    uint32_t latency_frames; // estimated analog round-trip through the mixer
    uint64_t callbacks;      // increments every IO cycle; stalls show up here
    int32_t jammer_lag_frames;  // how far behind Jammer's writes the link is read
    uint32_t dropouts;       // overloads + timeline discontinuities
    bool recording;
    uint64_t recorded_frames;
    uint32_t record_overflows;
    bool record_failed;      // the files were full and no more could be made;
                             // what's in them is fine, but it needs stopping
    bool jammer_linked;      // the virtual channels come from Jammer
    bool jammer_alive;       // and Jammer is playing into them
    bool keyboard;           // channel 9's keyboard is plugged in and open
    uint32_t keyboard_underruns;   // times its audio ran dry: a gap
    float keyboard_ppm;      // how much faster its clock is read than nominal
} mx_stats;

typedef struct mx_engine mx_engine;

mx_engine *mx_engine_create(void);
void mx_engine_destroy(mx_engine *e);

// Devices with at least MX_JACKS inputs and 8 outputs, the M4, and the Mac's
// headphone jack.  Returns the count.
int mx_list_devices(mx_device_info *out, int max);

// device_uid may be NULL or "" to pick an AudioBox 1818VSL, else the first
// 8x8 device, MX_UID_M4 for the M4, or MX_UID_HEADPHONES for the Mac's
// headphone jack.  Returns 0 on success, an OSStatus, or a negative mx error.
int mx_engine_start(mx_engine *e, const char *device_uid, double sample_rate,
                    uint32_t buffer_frames);
void mx_engine_stop(mx_engine *e);
void mx_engine_get_stats(mx_engine *e, mx_stats *stats);

void mx_engine_set_channel(mx_engine *e, int ch, const mx_channel_settings *s);
void mx_engine_set_send(mx_engine *e, int mix, int ch, float gain);
void mx_engine_set_master(mx_engine *e, int mix, float gain);
void mx_engine_set_mute(mx_engine *e, int ch, bool muted);
// A mix's own high-pass, EQ, compressor and mute, applied to its sum before
// the master gain.
void mx_engine_set_mix_processing(mx_engine *e, int mix, const mx_channel_settings *s);
void mx_engine_set_mix_mute(mx_engine *e, int mix, bool muted);
// Delays a mix's output, after its master.  Changes crossfade over ~5 ms.
void mx_engine_set_mix_delay(mx_engine *e, int mix, float ms);
// Plays Jammer's stems into the virtual channels (see jammer_link.h).
// Everything downstream, recording included, sees Jammer there.  The jacks
// stay as they are.  False if the shared memory couldn't be opened.
bool mx_engine_set_jammer_link(mx_engine *e, bool on);

// What the board is, for Jammer to show and to ask about before replacing it.
#define MX_BOARD_TOUCHED 1     // it's neither blank nor a mode as loaded
#define MX_BOARD_RECORDING 2
// Tells Jammer the mode the mixer is in (0 for none) and the board's flags.
// Call it every so often from the UI thread, since Jammer takes a mixer that
// hasn't lately for one that isn't running.  Returns the mode Jammer has asked
// for since the last call, or 0.
int mx_engine_exchange_mode(mx_engine *e, int mode, unsigned flags);
// What each of Jammer's channels is made of: its sources, each with a trim
// that Jammer applies and remembers (see jammer_link.h).  All for the UI
// thread.
#define MX_JAMMER_SOURCES 32
#define MX_JAMMER_NAME 24
#define MX_JAMMER_DETAIL 40
#define MX_JAMMER_TRIM_OFF_DB -120.f   // a trim this low is off
// How many sources Jammer has said there are, or 0.  `seq` changes when any
// name or detail does.
int mx_engine_jammer_sources(mx_engine *e, uint32_t *seq);
// Source i's name (MX_JAMMER_NAME bytes) and detail (MX_JAMMER_DETAIL: the
// voice it's on, say, or ""); the source that's the group it's in, or -1; and
// the channel (from 0) it's part of, or -1 if it isn't to be shown.
int mx_engine_jammer_source(mx_engine *e, int i, char *name, char *detail, int *parent);
// Every source's trim in dB, and its peak (linear, before the trim) since the
// previous call.  Both MX_JAMMER_SOURCES long.
void mx_engine_jammer_levels(mx_engine *e, float *trim_db, float *peak);
void mx_engine_set_jammer_trim(mx_engine *e, int i, float db);

// Channel 9 from the input device whose name contains `name` -- a
// keyboard's USB audio -- its first two channels mixed to mono.  Call it
// every so often from the UI thread: it opens the device when it appears and
// lets it go when it's unplugged, the mixer stops, or the rate changes.  NULL
// or "" lets it go.  The keyboard runs on its own clock, and often at
// another rate, so it's converted to the mixer's rate and then read a touch
// faster or slower to follow its clock (see kb_read).
void mx_engine_poll_keyboard(mx_engine *e, const char *name);
// Links outs 2p+1 and 2p+2 into one stereo mix: mix 2p, left on the first
// and right on the second, and mix 2p+1 goes nowhere.  Unlinked, each out
// has its own mono mix.  Pair 0 (Main) starts linked, the others not.  The
// pair fades out and back in around a change (~40 ms), so it doesn't pop.
void mx_engine_set_linked(mx_engine *e, int pair, bool on);
// Where an input sits in a stereo mix, -1 (left) to 1 (right).  Center is
// unity on both sides, and a hard pan is +3 dB on one (constant power), so
// panning doesn't change loudness.  Ignored while the mix is mono.
void mx_engine_set_pan(mx_engine *e, int mix, int ch, float pan);
// The most a mix may send to its jacks, in dBFS (at most 0, the default).
// Last in the chain, after the delay.  A peak limiter with instant attack
// and no lookahead: nothing gets past the ceiling, and it adds no latency.
void mx_engine_set_mix_limit(mx_engine *e, int mix, float ceiling_db);

typedef struct {
    float in_peak[MX_CHANNELS];   // linear, before any processing
    float gr_db[MX_CHANNELS];     // current compressor gain reduction
    float mix_in_peak[MX_MIXES];  // linear, the sum before the mix's processing
    float mix_gr_db[MX_MIXES];
    float mix_peak[MX_MIXES];     // linear, what goes to the jacks (both, if stereo)
    float limit_gr_db[MX_MIXES];  // most limiter gain reduction since the last read
    float out_peak[MX_OUTPUTS];   // linear, per jack
} mx_meters;

// Peaks since the previous call, and current gain reduction.
void mx_engine_read_meters(mx_engine *e, mx_meters *m);

// The latest MX_SCOPE_FRAMES samples, oldest first, of input `source`
// (0..MX_CHANNELS-1) or of mix `source - MX_CHANNELS`, both before any
// processing.  The oldest few may be torn by a concurrent IO cycle, which a
// windowed FFT doesn't notice.
void mx_engine_read_scope(mx_engine *e, int source, float out[MX_SCOPE_FRAMES]);

// Records the inputs whose bits are set in `channels` (bit c for channel c),
// before any processing, as mono 32-bit float WAV files in directory: in1.wav
// for channel 1, and so on.  Before they reach WAV's 4 GB it goes on in new
// ones, in1.part2.wav and so on, every track at the same frame and none lost.
// A jack Jammer listens to is worth recording even though it has no strip of
// its own: it's what Jammer was fed.
int mx_engine_record_start(mx_engine *e, const char *directory, uint32_t channels);
void mx_engine_record_stop(mx_engine *e);
// How many frames go in each part, for testing; 0 for the usual.
void mx_engine_set_record_part(mx_engine *e, uint64_t frames);
// mach_absolute_time() of the recording's first frame as it came in at the
// converters, for lining up other things with it (MIDI); 0 until known.
double mx_engine_record_origin(mx_engine *e);

// Magnitude response of the high-pass + EQ section, for drawing curves.
double mx_eq_response_db(const mx_channel_settings *s, double sample_rate,
                         double freq);

// For tests: run the mixer without a device.
void mx_engine_prepare_offline(mx_engine *e, double sample_rate);
void mx_engine_process(mx_engine *e, const float *in, int in_stride,
                       float *out, int out_stride, int frames);
typedef void (*mx_post_hook)(void *ctx, float *out, int out_stride, int frames);
void mx_engine_set_post_hook(mx_engine *e, mx_post_hook hook, void *ctx);

enum {
    MX_ERR_NO_DEVICE = -1,
    MX_ERR_TOO_FEW_CHANNELS = -2,
    MX_ERR_ALREADY = -3,
    MX_ERR_FILE = -4,
};
