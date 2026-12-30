// Jammer (~/code/jammer) playing into inputs 1 to 5.
//
// When its audio output is the AudioBox, Jammer opens it on the box's clock
// but writes silence to the jacks, and puts its five stems -- bass, synths,
// mandolin, drums and keys, each mono -- into this ring in shared memory
// instead.  The engine reads the ring a little behind Jammer's writes and
// uses it in place of inputs 1 to 5, so each stem gets the same EQ,
// compression and sends as anything plugged in there: an out of its own for
// a sound person, and as much of each as a monitor mix wants.  Jammer reads
// the box's real inputs 1 and 2 itself; jacks 3 and 5 go unheard.
//
// Jack 4 is added to the drums rather than replaced by them: it's where
// the electronic kit's own sound comes in, so input 4 is all the drums
// there are, on one fader, and that kit plays on if Jammer stops.
//
// The same layout is in jammer's vsllink.h; change both together, and bump
// JL_MAGIC.

#pragma once
#include <stdatomic.h>
#include <stdint.h>

// The sandbox only allows shared memory named under an application group
// (see project.yml), and shm_open names are at most 31 characters.
// "link2": shared memory can only be sized once, and "link" was, for two
// channels, by whichever app ran first since the Mac started.
#define JL_NAME "C58DMTY76R.jefftk.audio/link2"
#define JL_MAGIC 0x4a4d4c32u   // "JML2"
#define JL_CHANNELS 5          // the stems, in Jammer's order
#define JL_DRUMS 3             // the one of them jack 4 is added to
#define JL_FRAMES 4096u        // power of two

typedef struct {
    _Atomic uint32_t magic;
    _Atomic uint32_t block;        // frames in Jammer's latest write
    _Atomic uint64_t write_pos;    // frames written, ever
    _Atomic uint64_t heartbeat;    // mach_absolute_time() of the latest write
    float audio[JL_FRAMES][JL_CHANNELS];
} jammer_link;
