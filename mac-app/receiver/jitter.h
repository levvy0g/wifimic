// Lock-free single-producer / single-consumer jitter buffer for mono Float32 audio.
// Producer: network thread (decoded Opus). Consumer: CoreAudio render thread.
// Never blocks, never allocates after jb_new. Underruns decay to silence, overfill is trimmed
// with a short crossfade, so the output has no clicks.
#pragma once
#include <stdint.h>

typedef struct jb jb_t;

typedef struct {
    uint32_t fill_frames;   // frames buffered right now
    uint32_t underruns;     // times the buffer ran dry while the phone was live
    uint32_t drops;         // latency trims + producer overflows
    uint64_t played;        // frames delivered to the output
} jb_stats_t;

jb_t *jb_new(double rate, double target_ms, double max_ms);
void  jb_free(jb_t *jb);
void  jb_push(jb_t *jb, const float *mono, int frames);                   // producer
void  jb_pull(jb_t *jb, float *out, int frames, int channels);            // consumer, interleaved out
void  jb_set_gain(jb_t *jb, float gain);                                  // any thread
void  jb_set_live(jb_t *jb, int live);                                    // any thread
void  jb_get_stats(jb_t *jb, jb_stats_t *st);                             // any thread

// Output sinks driving jb_pull.
int  sink_coreaudio_start(jb_t *jb, const char *device_uid, char *err, int errlen);  // 0 on success
void sink_coreaudio_stop(void);
int  sink_null_start(jb_t *jb, double rate);  // real-time pacing thread, no device (tests)
void sink_null_stop(void);
