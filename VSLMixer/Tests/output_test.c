// Runs the mixer on a real device that has outs and no ins, as the headphone
// jack is in mode G: that it opens, keeps going, and sees no dropouts.  Built
// with the Mac's speakers standing in for the jack, which is only there while
// something's plugged into it, and plays them silence.  Run by
// run_tests.sh --output.
#include "../Engine/engine.h"

#include <CoreAudio/CoreAudio.h>
#include <math.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

static _Atomic int frames_out;
static _Atomic bool heard;

static void hook(void *ctx, float *out, int stride, int frames) {
    atomic_fetch_add(&frames_out, frames);
    for (int i = 0; i < frames; i++)
        for (int c = 0; c < 2; c++)
            if (out[i * stride + c] != 0) atomic_store(&heard, true);
}

// The speakers' own rate, so nothing else playing is disturbed.
static double current_rate(void) {
    CFStringRef uid = CFSTR(MX_HEADPHONES_DEVICE);
    AudioObjectID dev = kAudioObjectUnknown;
    AudioObjectPropertyAddress a = {kAudioHardwarePropertyTranslateUIDToDevice,
                                    kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = sizeof dev;
    AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, sizeof uid, &uid, &sz, &dev);
    Float64 rate = 0;
    a.mSelector = kAudioDevicePropertyNominalSampleRate;
    sz = sizeof rate;
    AudioObjectGetPropertyData(dev, &a, 0, NULL, &sz, &rate);
    return rate;
}

int main(void) {
    mx_engine *e = mx_engine_create();
    mx_engine_set_post_hook(e, hook, NULL);
    double rate = current_rate();
    int err = mx_engine_start(e, MX_UID_HEADPHONES, rate, 32);
    if (err) {
        printf("FAIL  couldn't start: %d\n", err);
        return 1;
    }
    usleep(500000);   // starting up can overrun
    mx_stats before, after;
    mx_engine_get_stats(e, &before);
    int from = atomic_load(&frames_out);
    sleep(3);
    int got = atomic_load(&frames_out) - from;
    mx_engine_get_stats(e, &after);
    mx_engine_stop(e);
    mx_engine_destroy(e);

    bool ok = fabs(got - 3 * rate) < 0.05 * rate;
    printf("%s ran at %.0f of %.0f frames a second, %u at a time, %.1f ms out\n",
           ok ? "  ok  " : "FAIL  ", got / 3.0, rate, after.buffer_frames,
           1000 * after.latency_frames / rate);
    bool steady = after.dropouts == before.dropouts;
    printf("%s %u dropouts\n", steady ? "  ok  " : "FAIL  ", after.dropouts - before.dropouts);
    bool silent = !atomic_load(&heard);
    printf("%s nothing came out with nothing going in\n", silent ? "  ok  " : "FAIL  ");
    return ok && steady && silent ? 0 : 1;
}
