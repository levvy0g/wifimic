#include "jitter.h"
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define CAP   65536u            // frames (1.36 s at 48 kHz), power of two
#define MASK  (CAP - 1)
#define FADE  64                // frames for fades / crossfades (~1.3 ms)

struct jb {
    float buf[CAP];
    _Atomic uint64_t w, r;      // free-running frame counters; w owned by producer, r by consumer
    _Atomic uint32_t gain_bits;
    _Atomic int live;
    _Atomic uint32_t underruns, drops, fill;
    _Atomic uint64_t played;
    uint32_t target, max, slack, rate;
    // consumer-only state
    int primed;
    float last, gain_now;
    uint64_t high_frames;       // consecutive frames spent above target+slack
    float down[FADE], up[FADE];
};

static inline uint32_t f2u(float f) { uint32_t u; memcpy(&u, &f, 4); return u; }
static inline float u2f(uint32_t u) { float f; memcpy(&f, &u, 4); return f; }

jb_t *jb_new(double rate, double target_ms, double max_ms) {
    jb_t *jb = calloc(1, sizeof *jb);
    if (!jb) return NULL;
    jb->rate = (uint32_t)rate;
    jb->target = (uint32_t)(rate * target_ms / 1000.0);
    jb->max = (uint32_t)(rate * max_ms / 1000.0);
    jb->slack = (uint32_t)(rate * 0.030);
    if (jb->max < jb->target + jb->slack) jb->max = jb->target + jb->slack;
    for (int i = 0; i < FADE; i++) { jb->down[i] = 1.0f - (float)i / (FADE - 1); jb->up[i] = 1.0f - jb->down[i]; }
    jb->gain_now = 1.0f;
    atomic_store(&jb->gain_bits, f2u(1.0f));
    return jb;
}

void jb_free(jb_t *jb) { free(jb); }
void jb_set_gain(jb_t *jb, float g) { atomic_store(&jb->gain_bits, f2u(g)); }
void jb_set_live(jb_t *jb, int live) { atomic_store(&jb->live, live); }

void jb_get_stats(jb_t *jb, jb_stats_t *st) {
    st->fill_frames = atomic_load(&jb->fill);
    st->underruns = atomic_load(&jb->underruns);
    st->drops = atomic_load(&jb->drops);
    st->played = atomic_load(&jb->played);
}

void jb_push(jb_t *jb, const float *x, int n) {
    uint64_t w = atomic_load_explicit(&jb->w, memory_order_relaxed);
    uint64_t r = atomic_load_explicit(&jb->r, memory_order_acquire);
    uint64_t space = CAP - (w - r);
    if ((uint64_t)n > space) { n = (int)space; atomic_fetch_add(&jb->drops, 1); }
    for (int i = 0; i < n; i++) jb->buf[(w + i) & MASK] = x[i];
    atomic_store_explicit(&jb->w, w + (uint64_t)n, memory_order_release);
}

// Consumer side ---------------------------------------------------------------------------
static void emit(jb_t *jb, float *out, int at, float s, int channels, float gstep) {
    jb->gain_now += gstep;
    float v = s * jb->gain_now;
    for (int c = 0; c < channels; c++) out[at * channels + c] = v;
}

void jb_pull(jb_t *jb, float *out, int frames, int channels) {
    uint64_t r = atomic_load_explicit(&jb->r, memory_order_relaxed);
    const uint64_t w = atomic_load_explicit(&jb->w, memory_order_acquire);
    uint64_t n = w - r;
    const float gstep = (u2f(atomic_load(&jb->gain_bits)) - jb->gain_now) / (float)(frames > 0 ? frames : 1);
    int pos = 0, fade_in = 0;

    if (!jb->primed) {
        if (n >= jb->target) { jb->primed = 1; fade_in = 1; }
        else {
            for (int f = 0; f < frames; f++) {  // decay from the last sample, then silence
                float s = f < FADE ? jb->last * jb->down[f] : 0.0f;
                emit(jb, out, f, s, channels, gstep);
            }
            jb->last = 0.0f;
            atomic_store(&jb->fill, (uint32_t)n);
            return;
        }
    }

    // Latency control: hard cap at max, soft pull-back after ~1 s above target + slack.
    jb->high_frames = n > jb->target + jb->slack ? jb->high_frames + (uint64_t)frames : 0;
    if ((n > jb->max || jb->high_frames > jb->rate) && n - jb->target >= FADE && frames >= FADE) {
        const uint64_t skip = n - jb->target;
        for (int i = 0; i < FADE; i++) {
            float s = jb->buf[(r + i) & MASK] * jb->down[i] + jb->buf[(r + skip + i) & MASK] * jb->up[i];
            emit(jb, out, i, s, channels, gstep);
        }
        r += skip + FADE; n -= skip + FADE; pos = FADE;
        jb->high_frames = 0;
        atomic_fetch_add(&jb->drops, 1);
    }

    for (; pos < frames && n > 0; pos++, r++, n--) {
        float s = jb->buf[r & MASK];
        if (fade_in && pos < FADE) s *= jb->up[pos];
        emit(jb, out, pos, s, channels, gstep);
        jb->last = s;
    }
    if (pos < frames) {  // ran dry mid-callback: decay instead of a hard step
        jb->primed = 0;
        if (atomic_load(&jb->live)) atomic_fetch_add(&jb->underruns, 1);
        for (int i = 0; pos < frames; pos++, i++) {
            float s = i < FADE ? jb->last * jb->down[i] : 0.0f;
            emit(jb, out, pos, s, channels, gstep);
        }
        jb->last = 0.0f;
    }
    atomic_store_explicit(&jb->r, r, memory_order_release);
    atomic_store(&jb->fill, (uint32_t)n);
    atomic_fetch_add(&jb->played, (uint64_t)frames);
}
