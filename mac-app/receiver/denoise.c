#include "denoise.h"
#include <rnnoise.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#define DN_OUTCAP 1024

struct dn {
    DenoiseState *st;
    float in[DN_FRAME];
    int   infill;
    float out[DN_OUTCAP];      // cleaned samples, DN_LATENCY behind the input
    int   ohead, ocount;
    float mix;                 // 0 = original, 1 = cleaned; ramps toward target
    atomic_int target;
    atomic_int vad_milli;
};

dn_t *dn_new(void) {
    dn_t *d = calloc(1, sizeof *d);
    if (!d) return NULL;
    d->st = rnnoise_create(NULL);
    if (!d->st) { free(d); return NULL; }
    d->ocount = DN_FRAME;      // one frame of silence: from here on every input sample yields one output sample
    return d;
}

void dn_free(dn_t *d) {
    if (!d) return;
    rnnoise_destroy(d->st);
    free(d);
}

void dn_set_enabled(dn_t *d, int on) { atomic_store(&d->target, on ? 1 : 0); }
int  dn_enabled(dn_t *d) { return atomic_load(&d->target); }
float dn_vad(dn_t *d) { return atomic_load(&d->vad_milli) / 1000.0f; }

static void run_frame(dn_t *d) {
    float scaled[DN_FRAME], wet[DN_FRAME];
    for (int j = 0; j < DN_FRAME; j++) scaled[j] = d->in[j] * 32768.0f;  // RNNoise works in 16-bit units
    float vad = rnnoise_process_frame(d->st, wet, scaled);
    atomic_store(&d->vad_milli, (int)(vad * 1000.0f));

    for (int j = 0; j < DN_FRAME; j++) {
        d->out[(d->ohead + d->ocount) % DN_OUTCAP] = wet[j] / 32768.0f;
        d->ocount++;
    }
}

void dn_process(dn_t *d, const float *in, int n, float *out) {
    // Sample by sample: each input is read before out[i] is written, so out may alias in.
    // The cleaned queue holds between 1 and DN_FRAME samples at every pop.
    const float target = (float)atomic_load(&d->target), step = 1.0f / DN_FADE;
    for (int i = 0; i < n; i++) {
        const float dry = in[i];
        d->in[d->infill++] = dry;
        if (d->infill == DN_FRAME) { run_frame(d); d->infill = 0; }
        const float wet = d->out[d->ohead];
        d->ohead = (d->ohead + 1) % DN_OUTCAP;
        d->ocount--;
        if (d->mix < target) { d->mix += step; if (d->mix > target) d->mix = target; }
        else if (d->mix > target) { d->mix -= step; if (d->mix < target) d->mix = target; }
        out[i] = d->mix == 0.0f ? dry : d->mix == 1.0f ? wet : d->mix * wet + (1.0f - d->mix) * dry;
    }
}
