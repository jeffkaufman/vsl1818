// Jammer (~/code/jammer) playing into the virtual channels.
//
// When its audio output is an interface the rig runs on -- the AudioBox or
// the MOTU M4 -- Jammer opens it, which keeps it on the box's clock, but
// writes silence to the jacks, and puts its five stems -- bass, synths,
// mandolin, drums and keys, each mono -- into this ring in shared memory
// instead.  The engine reads the ring a little behind Jammer's writes, into
// channels of their own (MX_VIRTUAL), so each stem gets the same EQ,
// compression and sends as anything plugged in.  Jammer reads the box's real
// inputs itself.
//
// An electronic kit's own sound comes in on a jack, and is added to the
// drums' channel (mx_engine_set_drums_jack), so that's all the drums there
// are, on one fader, and the kit plays on if Jammer stops.
//
// Which jack is what, and what goes where, is a mode (Model.swift's RigMode).
// They're chosen in Jammer's menu: it asks for one by putting its number in
// want_mode and then adding one to want_seq.  The mixer loads it, and says
// which mode it's in, whoever changed it, in mode, and that it's running, in
// mixer_beat.  Jammer follows that, so the mixer always has the last word.
//
// Jammer also says what each stem is made of -- its sources (jammer's
// mixsources.h) -- with a trim in dB for each.  The mixer shows a fader for
// each and writes the trim when one is moved; Jammer plays it so on its next
// block, and is what remembers them: it writes its own when it starts
// playing here.  Nothing about them is kept in a session or a scene.  A
// source can be a group: nothing plays as it, others have it as their parent,
// and its trim is over all of them.
//
// The same layout is in jammer's vsllink.h; change both together, and bump
// JL_MAGIC.

#pragma once
#include <stdatomic.h>
#include <stdint.h>

// The sandbox only allows shared memory named under an application group
// (see project.yml), and shm_open names are at most 31 characters.
// "link5": shared memory can only be sized once, by whichever app ran first
// since the Mac started, and earlier versions had smaller ones.
#define JL_NAME "C58DMTY76R.jefftk.audio/link5"
#define JL_MAGIC 0x4a4d4c35u   // "JML5"
#define JL_CHANNELS 5          // the stems, in Jammer's order
#define JL_FRAMES 4096u        // power of two
#define JL_SOURCES 32          // room for Jammer's sources
#define JL_SOURCE_NAME 24
#define JL_SOURCE_DETAIL 40

typedef struct {
    _Atomic uint32_t magic;
    _Atomic uint32_t block;        // frames in Jammer's latest write
    _Atomic uint64_t write_pos;    // frames written, ever
    _Atomic uint64_t heartbeat;    // mach_absolute_time() of the latest write
    _Atomic uint32_t want_seq;     // Jammer: goes up by one with each request
    _Atomic uint32_t want_mode;    // Jammer: 1 to 5, A to E
    _Atomic uint32_t mode;         // the mixer: the mode it's in, or 0
    _Atomic uint32_t board_flags;  // the mixer: MX_BOARD_*
    _Atomic uint64_t mixer_beat;   // the mixer: mach_absolute_time(), twice a second
    _Atomic uint32_t n_sources;    // Jammer: how many sources, or 0 until it has said
    _Atomic uint32_t sources_seq;  // Jammer: goes up when a name or a detail changes
    _Atomic float trim_db[JL_SOURCES];       // either: 0 is as it comes, -100 or under is off
    _Atomic float source_peak[JL_SOURCES];   // Jammer: the loudest sample before its trim
                                             // since the mixer took it (and put back 0)
    uint8_t source_stem[JL_SOURCES];         // Jammer: the stem it's on, or 255 if it
                                             // isn't to be shown
    uint8_t source_parent[JL_SOURCES];       // Jammer: the source that's the group it's
                                             // in, or 255 for none
    char source_name[JL_SOURCES][JL_SOURCE_NAME];      // Jammer
    char source_detail[JL_SOURCES][JL_SOURCE_DETAIL];  // Jammer: the voice it's playing, say
    float audio[JL_FRAMES][JL_CHANNELS];
} jammer_link;
